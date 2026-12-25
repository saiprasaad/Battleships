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
  The table below has what each screen runs at rest. More than that, or a count that does not
  come back down, usually means something kept animating off screen.
- **tier · thermal · screen**: the policy's tier, the phone's thermal state (nominal, fair,
  serious, critical) and the display's refresh rate.

### How many timelines each screen runs

Counted on an iPhone in the full tier, with the screen at rest:

| Screen | Timelines | Which |
| --- | --- | --- |
| Welcome, lobby | 5 | The sea, the horizon and its waves, the radar, the button's halo |
| Deployment | 3 | The sea, the board's water, the ships' bob |
| Battle, your turn | 2 | The sea and the board's water |
| Battle, their turn | 4 | Those, the sonar sweep and the status dot's pulse |
| Game over | 2 | The sea, and the rays or the rain |
| Profile | 2 | The sea and the sonar ping |
| Leaderboard, a challenge | 1 | The sea |
| Under a sheet or the welcome screen | 0 | What is covered holds still until it is uncovered |

A ship on fire adds two for as long as it burns, its flames and its smoke, and a third when
ships burn on both boards. A shell in flight, a sinking, an opening or the game-over ceremony
(its cue sheet, the fireworks, the ship going down) adds one to three while it plays: seven is
usual as a ship sinks, and eight was counted in the second the game-over card came up over a
finale. The filmstrips' timeline (below) names each clock by the file and line that started it,
which is how these were counted.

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

The iOS job builds the app, then records the simulator while the tests run and uploads
`motion-video` beside the `screenshots` artifact. The filmstrip tests play each sequence between a
magenta title card and a green end card, so the video can be cut into strips per sequence. The
tests snapshot nothing while a sequence plays: a snapshot of the window takes the main thread for
up to a second on the simulator, which would stall the very motion being recorded. Instead
`filmstrips/timeline.txt` in the `screenshots` artifact gives, for every strip, the Unix time of
its title card, its action, its end and its end card, and every stall of the main thread a
watchdog saw while it played, relative to the action:

```
battle-hit 2.6s card=1793291060.82 start=1793291061.53 state=0 scenes=1 code=19 timelines=0 clocks=none
  battle-hit action=1793291063.78 end=1793291066.39 state=0 timelines=4 clocks=Ocean:82,WaterView:67x2,Targeting:39 stalls=+0.02s:0.14s
  battle-hit endcard=1793291066.71
```

`timelines` is the performance overlay's count (above): how many clocks are ticking, first with
only the title card up, then as the strip ends, and `clocks` is where each of them was started,
by file and line. The first count should be 0; anything else is animating off screen, and takes
the main thread's time from every strip after it. The second is the screen's own, to hold against
its budget.

The tests run inside the app, so the app shows an empty window while it hosts them
(`BattleshipsApp`). Its own first screen is the welcome screen, whose ocean, radar and horizon ran
under every strip until then: the main thread was stalled for about four fifths of every strip,
the plainest included (78% and 81% of the middle strip in two runs). Without it the figure was
26%, the lobby's seven seconds and the strip of plain animations played without one stall, and
the stalls that are left belong to the screen being shown, the battles most of all. The sheet
tool prints the figure for each run.

Every strip plays in one window that stays up from the first to the last. A window put up for
each strip reached the display late: the card before it stayed on screen for up to a second and a
half more, and six of twenty-seven title cards never showed at all. In one window every title
card shows, most for their full time: in the first run to keep time throughout, all 54 cards
were within a tenth of a second of the clock. A card can still reach the recording up to a second
late after a heavy screen has been taken down, which the sheet tool tells from the recording
losing time. And a screen on which nothing moves can show late, because the recorder writes a
frame only when the picture changes: one run's pickers appeared with their first animation,
1.8 s after they were put up with the main thread free throughout, and the next run's at once.

The video cannot be trusted to keep time with the clock, so nothing in it is found by when it
happened. When the machine is at its busiest the recorder leaves a stretch out, frames and time
both, and everything after it sits that much earlier in the video: more than a minute in one
piece in each of two runs whose recorder ran through the build as well, and 28 seconds, with two
whole strips in them, in a run that recorded only the tests. So each strip's two cards carry its
number (`code=` above), drawn as a row of black and white cells that a script reads back
(`FilmstripCode` in the tests), and a strip is placed by its own cards alone. Each card's time is
taken once the card has been handed to the display. Where both of a strip's cards are in the
video on time, they agree with the clock to a few hundredths of a second.

A strip's action waits out a hang. The simulator's first use of a symbol, a bar or a shader can
hold a screen's first frame for longer than the strip gives it to settle (18 seconds once, for
the tab bar's symbols), and the action would land the moment the hang let go, on a screen still
arriving. After a stall of half a second or more, the screen's time to settle starts again.

A stall over 100 ms while a shot lands is worth a look; a stall during a strip's first frames is
the screen being built. One still of each strip's final frame is saved as
`filmstrips/<strip>/final.jpg`. The acceptance criteria for each sequence are in the design spec.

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
what. With the log out of the way they have named three things, none of them the app's code: the
first look-up of an SF Symbol in the system's catalogue (CoreUI reading a page of it, for a bar
item's image), Metal compiling a pipeline the first time an effect is drawn, and a frame waiting
for the simulator's GPU to schedule it. None of it has been measured on a device.

### The review sheets

Nobody has to scrub the video: the job cuts it up with `iOSApp/Tools/filmstrip_sheets.py` and
uploads the result as the `review-sheets` artifact.

- `strips/<strip>.jpg`: the whole strip on one contact sheet, each frame labelled with its time
  from the strip's action. A label is red where the timeline recorded a main-thread stall, so a
  frozen frame can be told from a slow animation. It ends in `=` where the recorder wrote no new
  frame since the cell before: nothing on the screen changed in that time, or the recording did
  not catch it.
- `strips/<strip>-detail.jpg`: every frame (30 a second) of the first 1.1 s after the action,
  for the beats that are over in a few frames: a shell's flight, a hit-stop, a stamp.
- `cards.jpg`: every title and end card the video holds, in the video's order, with the number
  read from it, when it shows and for how long: what the recording caught of the run at a glance.
- `screens/` and `screens.jpg`: the screenshots at half size, and all of them on one sheet.
- `timeline.txt`: the timeline as the tests wrote it.

The script finds every card in the video, reads its number, and lines each strip up on its own
title card. The end card then says whether the video holds as much time between the two as the
clock did, and the sheet's title says so in red when it does not:

- `THE RECORDING SKIPS 0.8 s`: the cards are that much closer together in the video. What follows
  the skip happened later than its label says, and a jump in the animation there is the
  recording's.
- `THE RECORDING STANDS STILL FOR 1.0 s`: they are further apart, over a stretch with no frames.
- `BEGINS LATE` or `BREAKS OFF IN THE RECORDING`: only the end card, or only the title card, is
  there. Part of the sheet is of something else.
- `NOT IN THE RECORDING`: neither card is there. The sheet says so and shows no frames.

A card can also reach the recording late without the recording having lost any time. The end
cards of the strips on either side then agree with each other, so the strip is lined up on the
card they agree with, and the late one is only mentioned. A late title card makes a sheet `BEGIN
LATE` only where the strip's first frames were still hidden behind what was up before, as can
happen to a strip that shows a screen's entrance.

The step's output, in the job log, lists every strip with its stalls and how it was found, every
place where the recording skipped between two strips, and every second or more the recorder went
without writing a frame: the quickest place to look after a run. A timeline from before the cards
were numbered is lined up the old way, by the start time that puts the most title cards on the
timeline's.

To cut a recording yourself, download `motion-video` and `screenshots`, then:

```sh
pip install pillow imageio-ffmpeg
python3 iOSApp/Tools/filmstrip_sheets.py --video motion.mp4 --recording-start recording-start.txt \
  --screenshots screenshots --output review
```

On `claude/*` branches the job also prints the sheets into its log, base64 between markers,
because a Claude Code session on the web can read a job's log but not download its artifacts.
`filmstrip_sheets.py --from-log job.log --output review` turns such a log back into the files.
