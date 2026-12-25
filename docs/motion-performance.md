# Motion, effects and performance

Battleships animates everything: the sea lives, shells fly, ships sink, the HUD counts. All of it
is driven by one *motion policy* that reads the phone's settings and state, so the game stays
smooth, accessible and cool to the touch. This page is for testers and for anyone tuning it.

## The three tiers

Every effect asks the policy which tier it is in before it moves.

| Tier | When | What you see |
| --- | --- | --- |
| **Full** | The default on a phone that is awake, cool and not in Low Power Mode | Everything: living water, shell flights, particles, screen shake, flashes, shaders, parallax |
| **Reduced** | Low Power Mode, a warm phone (thermal state *serious*), Effects = Reduced, or 45 seconds idle on your turn | Half the ambient frame rate, no shake or flashes, shorter sequences, sea and shaders still drawn |
| **Still** | Reduce Motion, VoiceOver, Effects = Minimal, a critically hot phone, or the app in the background | Nothing moves on its own; state changes crossfade; openings and finales collapse to a short fade with every control available at once |

Besides the tier, the policy carries a few switches:

- **Flashes** draw only when the Flashes setting is on *and* iOS's Dim Flashing Lights is off.
- **Screen shake** draws only when its setting is on and Reduce Motion is off.
- **Shaders** (the Metal water, ripples, rain, chromatic split) stop only when the phone is
  critically hot; in the still tier they draw a frozen frame.
- **Frame rate** is capped at 60 in the full tier and 30 below it, and never above the screen's
  own rate. A ProMotion display's 120 Hz is never used for effects.

## The settings

**Profile → Effects** has the controls a player can reach:

- **Effects**: Full, Reduced or Minimal. Reduced is for an older phone or a long session;
  Minimal is the still tier on demand.
- **Screen Shake** and **Flashes**: off for anyone they bother. Flashes also follow iOS's
  *Accessibility → Motion → Dim Flashing Lights*.
- **Haptic Strength**: Off, Light, Medium or Strong. Core Haptics plays a composed score when the
  phone has it; older phones get the UIKit generators.
- **Ambient Sound**: the sea under the lobby and the battle, while Sound Effects are on.

The preview at the top of the screen is a patch of the real battle water, so a change shows at
once.

iOS settings the app follows without being asked: Reduce Motion, VoiceOver, Dim Flashing Lights,
Low Power Mode, and the thermal state.

## Reading the performance overlay

Development and TestFlight builds have a frame-time overlay for testers. Open **Profile** and tap
the **Version** row five times; tap five times again to hide it. (An App Store build has no hidden
gesture.)

The overlay shows three lines, refreshed once a second:

```
8.4 ms avg · 19 ms worst
dropped 0/s · 6 timelines
full tier · nominal · 60 Hz screen
```

- **avg / worst**: the average and the longest frame in the last second. 16.7 ms is a full frame
  at 60 Hz; an average near that with a worst of 30 or more means the screen is stuttering.
- **dropped**: frames that took over one and a half times the display's interval. A few during a
  sinking or a finale are expected; a steady count while nothing is happening is a bug.
- **timelines**: how many clocks are ticking right now (water, particles, cue sheets, loops).
  At rest the budget is 3 to 5 on an iPhone battle screen (up to 7 while a shell lands), 3 in the
  lobby, 2 on the game-over card and 1 on a sheet. More than that usually means something kept
  animating off screen.
- **tier · thermal · screen**: the policy's tier, the phone's thermal state (nominal, fair,
  serious, critical) and the display's refresh rate.

### What to report

If the game feels slow, note the three lines, which screen you were on and what had just
happened (a sinking, a finale, a rematch). The thermal state matters: on a hot phone the app
drops a tier on purpose, and that is working as designed. Dropped frames on a cool phone in the
full tier are what we want to hear about, with the phone model and iOS version.

## How it stays cheap

- **One clock per surface.** A screen's effects share a timeline rather than each view running its
  own `TimelineView`. The battle's water, particles and shell flights tick from the board's
  effects layer; the lobby's sea from one loop.
- **Pause when covered.** A sheet stills the screen beneath it; the app's going to the background
  freezes every clock; a battle that sits idle for 45 seconds drops to the reduced tier until the
  player touches it again.
- **Particles are plain data.** Bursts are generated deterministically from a seed and drawn in a
  single `Canvas`, so a hit costs one draw call, not a view per spark.
- **Shaders warm up at launch.** Every Metal shader is drawn once, off screen, when the app
  starts, so the first hit of a game never stalls on pipeline compilation.
- **Screenshots and tests pin the clocks.** The screenshot tests freeze every clock at a known
  phase and fix the sky palette to daylight, so CI's images compare run to run.

## Measuring on a device

Before a release, run Instruments' Core Animation and Energy templates on an older phone (an A13
iPhone such as the SE 2 or iPhone 11) and on a ProMotion phone, through a full game against the
computer, a five-minute wait on the opponent's turn and a finale. The targets: no sustained dropped
frames at rest, at most one dropped frame per landing on the A13, the energy gauge at Low during the
wait, and a thermal state never above fair in a twenty-minute session. Record the numbers here.

| Date | Phone | iOS | At rest | At a landing | Idle energy | Thermal | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| | | | | | | | |

## Verifying motion in CI

The iOS job records the simulator while the tests run and uploads `motion-video` beside the
`screenshots` artifact. The filmstrip tests play each sequence between a magenta title card and a
green end card, so the video can be cut into strips per sequence. The tests snapshot nothing while a
sequence plays: a snapshot of the window takes the main thread for up to a second on the simulator,
which would stall the very motion being recorded. Instead `filmstrips/timeline.txt` in the
`screenshots` artifact gives, for every strip, the Unix time of its title card, its action and its
end, and every stall of the main thread a watchdog saw while it played, relative to the action:

```
battle-hit 2.6s card=1793291060.82 start=1793291061.53 state=0 scenes=1
  battle-hit action=1793291063.78 end=1793291066.39 state=0 stalls=+0.02s:0.14s
```

The video's clock runs with the wall clock, but it does not start where
`build/recording-start.txt` says: that file is written three seconds after the recorder is
launched, and the recorder writes its first frame only when the simulator's screen next changes,
which has been most of a minute later. So the file is a lower bound, and the title cards are what
line a strip's frames up with its timeline (to within a frame). A stall over 100 ms while a shot
lands is worth a look; a stall during a strip's first frames is the screen being built. One still of
each strip's final frame is saved as `filmstrips/<strip>/final.jpg`. The acceptance criteria for
each sequence are in the design spec.

A stall of a second or more is a hang, and the watchdog says what it can about it on lines of
its own under the strip's:

```
  hang <strip> at=<start, from the action> for=<length> watchdog-gap=<seconds> stacks=<count>
    stack 1 of 2, 1.01s in, 97 frames
    | <the main thread's call stack then, innermost frame first: image, function, offset>
    stack 2 of 2, 2.01s in: the same
```

The watchdog asks the main thread for its stack a second into the hang and every second after
(three at most), and doesn't wait for the answer. A thread blocked where a signal reaches it
answers at once; one held in the kernel answers as it comes out, still inside the call that held
it, and the stack's time into the hang says which it was. `watchdog-gap` is the longest the
watchdog's own thread went between two probes meanwhile. Near 0.04 s, only the main thread stood
still and the stacks say where. Near the hang's length, the whole process stood still (a starved
or suspended simulator) and the stacks mean nothing.

The first stack CI gave, two seconds into a hang of three and a half, was inside the write of one
log line to standard error. Under `xcodebuild test` the system log is mirrored there, and standard
error is a pipe to Xcode: a write to a full pipe waits for its reader. The line was SwiftUI
refusing a frame a rounding error below zero (the targeting laser's dash from a cell on the
board's edge, since fixed). So while a strip plays, the tests send standard error to
`filmstrips/stderr.txt` instead, where a write never waits, and the timeline lists what was
written, by kind and count, with numbers blanked:

```
  log <strip> lines=<count> kinds=<count>
    x<count> <the line, without its date and process>
```

A runtime warning of SwiftUI's on that list is a bug whether or not it held anything up. A stall
of a second or more as a screen is first built is common on CI's simulator, and its stacks say in
what; none of it has been measured on a device.

### The review sheets

Nobody has to scrub the video: the job cuts it up with `iOSApp/Tools/filmstrip_sheets.py` and
uploads the result as the `review-sheets` artifact.

- `strips/<strip>.jpg`: the whole strip on one contact sheet, each frame labelled with its time
  from the strip's action. A label is red where the timeline recorded a main-thread stall, so a
  frozen frame can be told from a slow animation.
- `strips/<strip>-detail.jpg`: every frame (30 a second) of the first 1.1 s after the action,
  for the beats that are over in a few frames: a shell's flight, a hit-stop, a stamp.
- `screens/` and `screens.jpg`: the screenshots at half size, and all of them on one sheet.
- `timeline.txt`: the timeline as the tests wrote it.

The script finds the title cards in the video and takes the start time that puts the most of them
on the timeline's (it looks for them from where they would be had the recorder started up to two
and a half minutes late, and through the whole video if they are not there). Each strip is then
lined up on its own card, so a late or dropped frame elsewhere in the recording doesn't shift it; a
strip whose title card the recorder missed is lined up on the others and says so in its caption.
The recorder has also missed whole stretches (once the first thirteen strips of a run, a minute
and a half without a frame), and then the video holds something else where a strip should be. A
strip with neither its title card nor its end card where the timeline puts them is titled NOT IN
THE RECORDING in red, and the step's output names every such strip. That output, in the job log,
also says when the video began and lists every strip with its stalls, which is the quickest place
to look after a run.

To cut a recording yourself, download `motion-video` and `screenshots`, then:

```sh
pip install pillow imageio-ffmpeg
python3 iOSApp/Tools/filmstrip_sheets.py --video motion.mp4 --recording-start recording-start.txt \
  --screenshots screenshots --output review
```

On `claude/*` branches the job also prints the sheets into its log, base64 between markers,
because a Claude Code session on the web can read a job's log but not download its artifacts.
`filmstrip_sheets.py --from-log job.log --output review` turns such a log back into the files.
