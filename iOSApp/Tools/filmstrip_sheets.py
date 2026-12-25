#!/usr/bin/env python3
"""Cuts CI's recording of the simulator into one contact sheet per filmstrip.

The filmstrip tests (iOSApp/BattleshipsTests/*Filmstrips.swift) play each moment between a magenta
title card and a green end card, which both carry the strip's number as a row of black and white
cells, and write `filmstrips/timeline.txt`: when each card went up, when the action ran and when
the strip ended (Unix time), and every stall of the main thread meanwhile. This script finds the
cards in the video, reads their numbers, lines each strip up on its own title card and lays its
frames out on a sheet with their times relative to the action, so a sequence can be read at a
glance instead of scrubbing a video.

The recording does not keep time with the clock: it has left out more than a minute at a stretch,
with everything after that as much earlier in the video. So a strip is placed by its own two cards
and nothing else, and its sheet says what they show. Cards closer together in the video than they
were on the clock, or further apart: THE RECORDING SKIPS, or STANDS STILL, inside the strip. One
card only: the strip BEGINS LATE or BREAKS OFF IN THE RECORDING. Neither: it is NOT IN THE RECORDING,
and its sheet says so and shows no frames.

    review/strips/<name>.jpg          the whole strip, up to --frames frames
    review/strips/<name>-detail.jpg   every frame of the first --detail-seconds after the action
    review/screens/<name>.jpg         each screenshot at --screen-width
    review/screens.jpg                all the screenshots on one sheet
    review/timeline.txt               the timeline, as the tests wrote it

Usage (what CI runs; see .github/workflows/ci.yml):

    python3 iOSApp/Tools/filmstrip_sheets.py --video build/motion.mp4 \
        --recording-start build/recording-start.txt --screenshots build/screenshots --output build/review

Needs Pillow and an ffmpeg binary: `--ffmpeg`, the one `imageio-ffmpeg` ships, or `ffmpeg` on the PATH.

Two more modes carry the sheets through a job's log, for whoever can read the log but not download
the artifact (a Claude Code session on the web, for one):

    filmstrip_sheets.py --print-log build/review          # in CI: every file, base64, between markers
    filmstrip_sheets.py --from-log job.log --output out   # afterwards: the files again
"""

from __future__ import annotations

import argparse
import base64
import bisect
import math
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # the two log modes work without Pillow
    Image = ImageDraw = ImageFont = None  # type: ignore[assignment]

# The rate the video is sampled at. Every strip is cut from these frames.
RATE = 30
# A strip's two cards are as far apart in the video as they were on the clock, give or take the
# time a card takes to reach the screen. Closer together or further apart than this many seconds,
# and the recording skipped or stood still between them.
CARD_TOLERANCE = 0.25
# Where a card's row of cells is, as fractions of its height (`FilmstripCode` in the tests), and how
# many cells: a white one, seven for the number, one for parity, a black one.
CODE_TOP, CODE_BOTTOM, CODE_CELLS = 0.36, 0.42, 10
# For timelines from before the cards were numbered: the video cannot begin more than a few
# seconds before the recorder was started, and a strip's end card goes up once its last frame has
# been saved as a still, which takes CI's simulator up to a second.
EARLY_START = 5.0
END_CARD_EARLY = 0.5
END_CARD_LATE = 2.5


@dataclass
class Strip:
    name: str
    seconds: float
    card: float | None = None      # the title card went up (Unix time)
    start: float | None = None     # the view went up
    action: float | None = None    # the strip's action ran
    end: float | None = None       # the strip ended
    end_card: float | None = None  # the end card went up
    number: int | None = None      # the number on its two cards
    timelines_before: int | None = None  # timelines ticking with only its title card up
    timelines_end: int | None = None     # and as the strip ended
    clocks_before: str = ""              # where those were started ("Ocean:60,Scenery:217x2")
    clocks_end: str = ""
    stalls: list[tuple[float, float]] = field(default_factory=list)  # (start relative to the action, length)
    notes: str = ""

    @property
    def is_complete(self) -> bool:
        return self.action is not None and self.end is not None


def parse_timeline(text: str) -> tuple[list[Strip], list[str]]:
    """The strips in playing order, and the other lines (the stage's warm-up, a hang's stack)."""
    strips: dict[str, Strip] = {}
    order: list[Strip] = []
    other: list[str] = []
    for line in text.splitlines():
        if not line.strip():
            continue
        fields = dict(re.findall(r"(\w+)=(\S+)", line))
        words = line.split()
        name = words[0]
        if line.startswith(" ") and name in strips:
            # "  <name> action=… end=… state=… timelines=… stalls=…" once the strip has played,
            # and "  <name> endcard=…" once its end card is up.
            strip = strips[name]
            if "action" in fields:
                strip.action = _number(fields.get("action"))
                strip.end = _number(fields.get("end"))
                strip.stalls = _stalls(fields.get("stalls", "none"))
                strip.timelines_end = _count(fields.get("timelines"))
                strip.clocks_end = _clocks(fields.get("clocks"))
                if fields.get("state", "0") != "0":
                    strip.notes = f"app state {fields['state']} at the end"
            if "endcard" in fields:
                strip.end_card = _number(fields.get("endcard"))
        elif len(words) > 1 and re.fullmatch(r"[\d.]+s", words[1]) and "start" in fields:
            # "<name> <seconds>s card=… start=… state=… scenes=… code=… timelines=…": the strip's
            # first line.
            strip = Strip(name=name, seconds=float(words[1][:-1]))
            strip.start = _number(fields.get("start"))
            strip.card = _number(fields.get("card"))
            strip.timelines_before = _count(fields.get("timelines"))
            strip.clocks_before = _clocks(fields.get("clocks"))
            if strip.card is None and strip.start is not None:
                # Timelines from before the card's own time was noted: it went up 0.7 s earlier.
                strip.card = strip.start - 0.7
            code = _number(fields.get("code"))
            strip.number = int(code) if code else None
            strips[name] = strip
            order.append(strip)
        else:
            if name == "hang" and len(words) > 1 and words[1] in strips:
                # "  hang <name> at=… for=… watchdog-gap=… stacks=…": a stall of a second or more,
                # followed by the main thread's stacks during it, one "| frame" a line. The sheet
                # says so; the lines themselves are printed with the others.
                length = _number(fields.get("for", "").rstrip("s"))
                gap = _number(fields.get("gap", "").rstrip("s"))
                if length is not None:
                    frozen = gap is not None and gap >= length / 2
                    if frozen:
                        what = "the whole process stood still"
                    elif fields.get("stacks") == "0":
                        what = "it never said where"
                    else:
                        what = "its stacks are in the timeline"
                    note = f"main thread hung {length:.1f}s ({what})"
                    strip = strips[words[1]]
                    strip.notes = f"{strip.notes}; {note}" if strip.notes else note
            elif name == "log" and len(words) > 1 and words[1] in strips:
                # "  log <name> lines=… kinds=…": what went to standard error while the strip
                # played, followed by one "x<count> <line>" for each kind of line.
                count = _number(fields.get("lines"))
                if count:
                    note = f"{count:.0f} lines logged (in the timeline)"
                    strip = strips[words[1]]
                    strip.notes = f"{strip.notes}; {note}" if strip.notes else note
            other.append(line.strip())
    return order, other


def _number(text: str | None) -> float | None:
    try:
        return float(text) if text is not None else None
    except ValueError:
        return None


def _count(value: str | None) -> int | None:
    number = _number(value)
    return int(number) if number is not None else None


def _clocks(value: str | None) -> str:
    """ "Ocean:60,Scenery:217x2" as "Ocean:60, Scenery:217 x2"; nothing for none."""
    if not value or value == "none":
        return ""
    return ", ".join(re.sub(r"x(\d+)$", r" x\1", clock) for clock in value.split(","))


def _stalls(text: str) -> list[tuple[float, float]]:
    stalls = []
    for match in re.finditer(r"([+-][\d.]+)s:([\d.]+)s", text):
        stalls.append((float(match.group(1)), float(match.group(2))))
    return stalls


# --- The video ---------------------------------------------------------------------------------


def find_ffmpeg(explicit: str | None) -> str | None:
    if explicit:
        return explicit
    try:
        import imageio_ffmpeg  # type: ignore

        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        return shutil.which("ffmpeg")


def video_size(ffmpeg: str, video: Path) -> tuple[int, int] | None:
    """The video's pixel size, read from ffmpeg's description of it."""
    result = subprocess.run([ffmpeg, "-hide_banner", "-i", str(video)], capture_output=True, text=True)
    for line in result.stderr.splitlines():
        if "Video:" in line:
            match = re.search(r"\b(\d{2,5})x(\d{2,5})\b", line)
            if match:
                return int(match.group(1)), int(match.group(2))
    return None


def extract_frames(ffmpeg: str, video: Path, width: int, height: int, folder: Path) -> tuple[int, list[float]]:
    """Writes the whole video as `RATE` JPEGs a second, `width` by `height`, the first of them what
    the video shows at its time zero. Returns how many, and when each frame the recorder wrote goes
    up (seconds into the video, in order): the JPEGs are those frames, held or passed over to make
    `RATE` a second, so the times say which cells of a sheet show nothing new. They are the
    decoder's own, from the pass that writes the JPEGs. The file's index gives other times: by it,
    one recording had no frame for fourteen seconds in which its pictures show a strip play from
    its title card to its end card."""
    command = [
        ffmpeg, "-hide_banner", "-loglevel", "info", "-nostats", "-nostdin", "-i", str(video),
        "-vf", f"showinfo=checksum=0,fps={RATE}:start_time=0,scale={width}:{height}:flags=area",
        "-q:v", "3", str(folder / "%06d.jpg"),
    ]
    result = subprocess.run(command, capture_output=True, text=True, errors="replace")
    if result.returncode != 0:
        print(f"filmstrip_sheets: ffmpeg failed: {result.stderr.strip()[-400:]}", file=sys.stderr)
    times = [float(match) for match in re.findall(r"Parsed_showinfo\S* @ \S+\] n: *\d+ .*?pts_time: *(-?[\d.]+)", result.stderr)]
    return len(list(folder.glob("*.jpg"))), sorted(time for time in times if time >= 0)


def _is_card(image: Image.Image, is_colour) -> bool:
    """Whether a frame is a card: two bands clear of its title and its row of cells are both the
    card's colour."""
    width, height = image.size
    for top, bottom in ((0.12, 0.30), (0.70, 0.88)):
        band = image.crop((int(width * 0.2), int(height * top), int(width * 0.8), int(height * bottom)))
        red, green, blue = band.resize((1, 1), Image.BOX).getpixel((0, 0))[:3]
        if not is_colour(red, green, blue):
            return False
    return True


def is_title_card(image: Image.Image) -> bool:
    """Whether a frame is the magenta card a strip begins with."""
    return _is_card(image, lambda red, green, blue: red > 170 and blue > 170 and green < 100)


def is_end_card(image: Image.Image) -> bool:
    """Whether a frame is the green card a strip ends with."""
    return _is_card(image, lambda red, green, blue: green > 170 and red < 100 and blue < 100)


def read_number(image: Image.Image) -> int | None:
    """The number in a card's row of cells, or nil when the frame has no row that reads cleanly:
    the end cells must be white and black, every cell between clearly one or the other, and the
    white ones among those an odd number. The row is looked for a little above and below where the
    tests draw it, by its end cells, and read through its middle."""
    width, height = image.size

    def column(cell: int, top: int, bottom: int) -> list[float]:
        """The brightness of the middle of a cell, row by row."""
        left, right = round(width * (cell + 0.3) / CODE_CELLS), round(width * (cell + 0.7) / CODE_CELLS)
        if right <= left or bottom <= top:
            return []
        strip = image.crop((left, top, right, bottom)).resize((1, bottom - top), Image.BOX)
        return [sum(strip.getpixel((0, y))[:3]) / 3 for y in range(bottom - top)]

    span = CODE_BOTTOM - CODE_TOP
    search_top, search_bottom = round(height * (CODE_TOP - span)), round(height * (CODE_BOTTOM + span))
    whites, blacks = column(0, search_top, search_bottom), column(CODE_CELLS - 1, search_top, search_bottom)
    best: tuple[int, int] | None = None
    run_start: int | None = None
    for y, (white, black) in enumerate(list(zip(whites, blacks)) + [(0.0, 0.0)]):
        if white - black >= 120:
            run_start = y if run_start is None else run_start
        elif run_start is not None:
            if best is None or y - run_start > best[1] - best[0]:
                best = (run_start, y)
            run_start = None
    if best is None or best[1] - best[0] < max(3, height * span / 3):
        return None
    quarter = (best[1] - best[0]) // 4
    top, bottom = search_top + best[0] + quarter, search_top + best[1] - quarter
    levels = []
    for cell in range(CODE_CELLS):
        rows = column(cell, top, bottom)
        if not rows:
            return None
        levels.append(sum(rows) / len(rows))
    white, black = levels[0], levels[-1]
    if white - black < 120:
        return None
    bits = []
    for level in levels[1:-1]:
        if level >= white - (white - black) * 0.3:
            bits.append(1)
        elif level <= black + (white - black) * 0.3:
            bits.append(0)
        else:
            return None
    if sum(bits) % 2 == 0:
        return None
    number = int("".join(str(bit) for bit in bits[:-1]), 2)
    return number or None


@dataclass
class Card:
    """A title or end card as the video shows it: a run of frames."""
    is_title: bool
    first: int                 # the frame (0-based) it first shows on
    last: int
    number: int | None = None  # read from its row of cells


def find_cards(folder: Path, count: int) -> list[Card]:
    """The cards in the frames, in order. Frames of one colour belong to one card until two frames
    pass without it or the number on them changes: the recording can leave out everything between
    two cards."""
    cards: list[Card] = []
    current: Card | None = None
    for index in range(count):
        with Image.open(folder / f"{index + 1:06d}.jpg") as frame:
            frame = frame.convert("RGB")
            is_title = is_title_card(frame)
            if not is_title and not is_end_card(frame):
                continue
            number = read_number(frame)
        if (
            current is not None and current.is_title == is_title and index - current.last <= 2
            and (number is None or current.number is None or number == current.number)
        ):
            current.last = index
            current.number = current.number if current.number is not None else number
        else:
            current = Card(is_title, index, index, number)
            cards.append(current)
    return cards


# --- Where each strip is -----------------------------------------------------------------------


@dataclass
class Placement:
    """Where a strip is in the video, as its cards show it."""
    offset: float | None = None   # the Unix time of the video's time zero, for this strip; nil when it isn't there
    how: str = ""                 # how it was found, for the sheet's subtitle
    verdict: str = ""             # after the sheet's title, in capitals, when its frames are not all the strip's
    enters: float | None = None   # the offset its first card gives
    leaves: float | None = None   # the offset its last card gives


def place_by_number(strips: list[Strip], cards: list[Card], recorded: list[float], lead: float = 0.3) -> dict[str, Placement]:
    """Places each strip by the cards that carry its number: the title card says where it begins,
    and the end card whether the video holds as much time between the two as the clock did. Where
    it does not, the end cards of the strips on either side say which card to believe: a card can
    reach the recording a second late without the recording having lost or gained any time.
    `recorded` is when the recorder wrote each of its frames (`extract_frames`), and `lead` how
    long before its action a strip's sheet begins."""
    titles: dict[int, Card] = {}
    ends: dict[int, Card] = {}
    for card in cards:
        if card.number is not None:
            (titles if card.is_title else ends).setdefault(card.number, card)
    # What each card says the Unix time of the video's time zero is.
    anchors: list[tuple[float | None, float | None]] = []
    for strip in strips:
        title = titles.get(strip.number) if strip.number is not None else None
        end = ends.get(strip.number) if strip.number is not None else None
        anchors.append((
            strip.card - title.first / RATE if title is not None and strip.card is not None else None,
            strip.end_card - end.first / RATE if end is not None and strip.end_card is not None else None,
        ))

    def agrees(index: int, offset: float) -> bool:
        """Whether the end card of the strip at `index` puts the video's time zero where `offset` does."""
        other = anchors[index][1] if 0 <= index < len(anchors) else None
        return other is not None and abs(other - offset) <= CARD_TOLERANCE

    def late_title(strip: Strip, apart: float, by_end: float) -> Placement:
        """The title card reached the recording `apart` seconds after it went up, and the video
        kept time: the strip is where its end card says, less whatever the old picture covered."""
        up = strip.start - strip.card if strip.start is not None and strip.card is not None else 0.0
        hidden = max(0.0, apart - up)
        how = f"its title card reached the recording {apart:.1f} s late: lined up on its end card"
        verdict = ""
        if hidden > 1 / RATE:
            how += f", and for the first {hidden:.1f} s of the view the recording still shows what was up before"
            if strip.start is not None and strip.action is not None and strip.start + hidden > max(strip.start, strip.action - lead) + 1 / RATE:
                verdict = "BEGINS LATE IN THE RECORDING"
        return Placement(by_end, how, verdict, enters=by_end, leaves=by_end)

    placements: dict[str, Placement] = {}
    for index, strip in enumerate(strips):
        title = titles.get(strip.number) if strip.number is not None else None
        end = ends.get(strip.number) if strip.number is not None else None
        by_title, by_end = anchors[index]
        if title is not None and end is not None and by_title is not None and by_end is not None:
            # How much more time passed between the cards on the clock than in the video.
            apart = by_end - by_title
            # How much of the title card the video holds, and how much less that is than the time
            # the card was up.
            held = (title.last - title.first + 1) / RATE
            short = (strip.start - strip.card) - held if strip.start is not None else 0.0
            if abs(apart) <= CARD_TOLERANCE:
                placement = Placement(by_title, f"found by its own cards, which agree to {abs(apart):.2f} s")
            elif apart > 0 and agrees(index - 1, by_end):
                # From the end card before to this one the video kept time, so it is the title card
                # that is out: it reached the recording late.
                placement = late_title(strip, apart, by_end)
            elif apart > 0 and short > 2 / RATE and abs(apart - short) <= CARD_TOLERANCE and not agrees(index - 1, by_title):
                # The time missing between the cards is missing from the title card itself, so
                # everything after that card is where the end card says.
                placement = Placement(
                    by_end,
                    f"its title card is {short:.1f} s short in the recording (it came up late, or the recording "
                    "skipped inside it): lined up on its end card",
                )
            elif apart > 0 and held <= 0.1 and not agrees(index - 1, by_title):
                # All but nothing of the title card, and no card before to say the video kept time
                # up to it: whether the card was late or the recording skipped from it, what
                # follows is where the end card says.
                placement = late_title(strip, apart, by_end)
            elif apart > 0:
                placement = Placement(
                    by_title,
                    f"the recording skips {apart:.1f} s inside this strip: lined up on its title card, "
                    f"so what follows the skip happened {apart:.1f} s later than its label says",
                    f"THE RECORDING SKIPS {apart:.1f} s",
                )
            elif agrees(index + 1, by_title) and not agrees(index + 1, by_end):
                # The strip after is where the title card says: the video kept time, and the end
                # card reached it late.
                placement = Placement(by_title, f"found by its title card; its end card reached the recording {-apart:.1f} s late")
            elif longest_gap(recorded, title.first / RATE, end.first / RATE) >= -apart - CARD_TOLERANCE:
                placement = Placement(
                    by_title,
                    f"the recording stands still for {-apart:.1f} s longer than the clock ran inside this strip: lined up on "
                    f"its title card, so what follows happened {-apart:.1f} s earlier than its label says",
                    f"THE RECORDING STANDS STILL FOR {-apart:.1f} s",
                )
            else:
                placement = Placement(by_title, f"found by its title card; its end card came up {-apart:.1f} s late")
        elif by_title is not None and strip.end_card is None:
            placement = Placement(by_title, "found by its title card (the timeline has no time for its end card)")
        elif by_title is not None:
            placement = Placement(
                by_title,
                "found by its title card, but its end card is not in the recording: the recording breaks off "
                "before that card, and what follows the break is not this strip",
                "BREAKS OFF IN THE RECORDING",
            )
        elif by_end is not None:
            placement = Placement(
                by_end,
                "its title card is not in the recording: lined up on its end card, and what comes before "
                "the recording picks the strip up is not this strip",
                "BEGINS LATE IN THE RECORDING",
            )
        else:
            placement = Placement(None, "neither of its cards is in the recording", "NOT IN THE RECORDING")
        if placement.enters is None and placement.leaves is None:
            if placement.verdict:
                # Each card for its own side of whatever the recording did between them.
                placement.enters = by_title if by_title is not None else by_end
                placement.leaves = by_end if by_end is not None else by_title
            else:
                placement.enters = placement.leaves = placement.offset
        placements[strip.name] = placement
    # A strip past the last number a card can carry goes by the strip before it, or the one after.
    for index, strip in enumerate(strips):
        if strip.number is not None:
            continue
        before = next((placements[other.name] for other in reversed(strips[:index]) if placements[other.name].offset is not None and other.number is not None), None)
        after = next((placements[other.name] for other in strips[index + 1:] if placements[other.name].offset is not None and other.number is not None), None)
        if before is not None:
            placements[strip.name] = Placement(before.leaves, "its cards carry no number: lined up on the strip before it")
        elif after is not None:
            placements[strip.name] = Placement(after.enters, "its cards carry no number: lined up on the strip after it")
    return placements


def longest_gap(recorded: list[float], begin: float, end: float) -> float:
    """The longest the recorder went without writing a frame between two times in the video."""
    first = max(0, bisect.bisect_right(recorded, begin) - 1)
    last = min(len(recorded), bisect.bisect_left(recorded, end) + 1)
    inside = recorded[first:last]
    return max((after - before for before, after in zip(inside, inside[1:])), default=0.0)


def align(strips: list[Strip], onsets: list[float], earliest: float | None) -> tuple[float | None, dict[str, float], int]:
    """For a timeline without numbered cards: lines the video up with it by when the cards appear.

    `onsets` are video times (seconds) at which a title card appears; every strip knows the Unix
    time its card went up. Where the recording kept time, one offset (the Unix time of the video's
    time zero, no earlier than `earliest` when that is known) puts every card on its onset: the
    offset the most cards agree on wins. Returns it, each found card's own offset, and how many
    cards agreed. Fewer than three agreeing (or than all of them, when there are fewer cards) is no
    alignment at all.
    """
    cards = [(strip.name, strip.card) for strip in strips if strip.card is not None]
    if not cards or not onsets:
        return None, {}, 0
    best: tuple[int, float] | None = None
    for _, card in cards:
        for onset in onsets:
            offset = card - onset
            if earliest is not None and offset < earliest:
                continue
            agreeing = []
            for _, other in cards:
                nearest = min(onsets, key=lambda candidate: abs((other - candidate) - offset))
                if abs((other - nearest) - offset) < 0.25:
                    agreeing.append(other - nearest)
            if best is None or len(agreeing) > best[0]:
                best = (len(agreeing), sorted(agreeing)[len(agreeing) // 2])
    if best is None or best[0] < min(3, len(cards)):
        return None, {}, best[0] if best else 0
    shared = best[1]
    own: dict[str, float] = {}
    for name, card in cards:
        nearest = min(onsets, key=lambda onset: abs((card - onset) - shared))
        if abs((card - nearest) - shared) < 0.4:
            own[name] = card - nearest
    return shared, own, best[0]


def place_by_order(strips: list[Strip], cards: list[Card], earliest: float | None) -> dict[str, Placement] | None:
    """For a timeline without numbered cards: places each strip by the offset most title cards
    agree on. A strip whose own card is not where that puts it, nor its end card, is taken for
    missing: the recording skipped it, and holds something else at that time. Nil when the cards
    agree on nothing."""
    onsets = [card.first / RATE for card in cards if card.is_title]
    end_onsets = [card.first / RATE for card in cards if not card.is_title]
    shared, own, agreeing = align(strips, onsets, earliest)
    if shared is None:
        print(
            f"filmstrip_sheets: found {len(onsets)} title cards, {agreeing} in step with the timeline's "
            f"{len(strips)}: that is no alignment; no strips cut",
            file=sys.stderr,
        )
        return None
    print(f"filmstrip_sheets: {agreeing} of the {len(onsets)} title cards are in step with the timeline's {len(strips)} strips")
    placements: dict[str, Placement] = {}
    for strip in strips:
        assert strip.end is not None
        if strip.name in own:
            placement = Placement(own[strip.name], "lined up on its own card")
        elif any(-END_CARD_EARLY <= onset - (strip.end - shared) <= END_CARD_LATE for onset in end_onsets):
            placement = Placement(shared, "its title card was not found: lined up on the others")
        else:
            placement = Placement(
                None, "neither its title card nor its end card is where the other strips' cards put them", "NOT IN THE RECORDING"
            )
        placement.enters = placement.leaves = placement.offset
        placements[strip.name] = placement
    return placements


def recording_breaks(strips: list[Strip], placements: dict[str, Placement]) -> list[str]:
    """Where the recording and the clock part company between one strip and the next it holds."""
    breaks: list[str] = []
    previous: Strip | None = None
    absent = 0
    for strip in strips:
        placement = placements[strip.name]
        if placement.offset is None or placement.enters is None:
            absent += 1
            continue
        if previous is not None:
            left = placements[previous.name].leaves
            if left is not None and abs(placement.enters - left) > CARD_TOLERANCE:
                jump = placement.enters - left
                between = f", where {absent} {'strip is' if absent == 1 else 'strips are'} missing" if absent else ""
                breaks.append(
                    f"the recording {'skips' if jump > 0 else 'stands still for'} {abs(jump):.1f} s "
                    f"between {previous.name} and {strip.name}{between}"
                )
        previous = strip
        absent = 0
    return breaks


# --- The sheets --------------------------------------------------------------------------------


def load_font(size: int) -> ImageFont.ImageFont:
    try:
        return ImageFont.load_default(size=size)
    except TypeError:  # Pillow before 10.1 has only the small bitmap font
        return ImageFont.load_default()


INK = (236, 240, 245)
DIM = (150, 160, 172)
ALARM = (255, 110, 96)
PAPER = (16, 20, 28)


def compose_sheet(
    title: str,
    subtitle: str,
    cells: list[tuple[Image.Image, str, bool]],
    columns: int,
    quality: int,
    path: Path,
    alarming: bool = False,
) -> None:
    """Lays `cells` (image, label, whether to flag it) out in rows under a title and saves a JPEG.
    An `alarming` sheet has its title in the flag's colour: its frames are not all to be trusted.
    One with no cells is the title and the subtitle alone."""
    label_font = load_font(13)
    title_font = load_font(18)
    gap, label_height, header = 6, 18, 50
    if cells:
        cell_width = max(image.width for image, _, _ in cells)
        cell_height = max(image.height for image, _, _ in cells)
        columns = max(1, min(columns, len(cells)))
        rows = math.ceil(len(cells) / columns)
        size = (gap + columns * (cell_width + gap), header + rows * (cell_height + label_height + gap) + gap)
    else:
        cell_width = cell_height = 0
        size = (900, header + gap)
    sheet = Image.new("RGB", size, PAPER)
    draw = ImageDraw.Draw(sheet)
    draw.text((gap, 6), title, font=title_font, fill=ALARM if alarming else INK)
    draw.text((gap, 29), subtitle, font=label_font, fill=DIM)
    for index, (image, label, flagged) in enumerate(cells):
        x = gap + (index % columns) * (cell_width + gap)
        y = header + (index // columns) * (cell_height + label_height + gap)
        sheet.paste(image, (x, y))
        draw.text((x + 2, y + cell_height + 1), label, font=label_font, fill=ALARM if flagged else DIM)
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path, "JPEG", quality=quality, optimize=True)


def stall_note(strip: Strip) -> str:
    if not strip.stalls:
        return "no main-thread stalls"
    worst = max(length for _, length in strip.stalls)
    listed = ", ".join(f"{start:+.2f}s for {length:.2f}s" for start, length in strip.stalls[:6])
    more = "" if len(strip.stalls) <= 6 else f" and {len(strip.stalls) - 6} more"
    return f"main thread stalled {listed}{more} (worst {worst:.2f}s)"


def in_stall(strip: Strip, relative: float) -> bool:
    return any(start <= relative < start + length for start, length in strip.stalls)


def stalled_share(strip: Strip) -> float | None:
    """How much of the time from the strip's action to its end the main thread spent stalled."""
    if strip.action is None or strip.end is None or strip.end <= strip.action:
        return None
    length = strip.end - strip.action
    stalled = sum(max(0.0, min(start + stall, length) - max(start, 0.0)) for start, stall in strip.stalls)
    return stalled / length


def timelines_note(strip: Strip) -> str:
    """How many timelines were ticking as the strip ended, and before it began if any were: the
    performance overlay's count, which has a budget for each screen."""
    parts = []
    if strip.timelines_end is not None:
        which = f" ({strip.clocks_end})" if strip.clocks_end else ""
        parts.append(f"{strip.timelines_end} timeline{'' if strip.timelines_end == 1 else 's'} ticking at the end{which}")
    if strip.timelines_before:
        which = f" ({strip.clocks_before})" if strip.clocks_before else ""
        parts.append(f"{strip.timelines_before} ticking before it began{which}")
    return ", ".join(parts)


def busy_note(strips: list[Strip]) -> str | None:
    """How busy the main thread was over the whole run, for the log: on a simulator that keeps up,
    a strip's stalls are the few its own screen causes."""
    shares = sorted(share for share in (stalled_share(strip) for strip in strips) if share is not None)
    if not shares:
        return None
    middle = shares[len(shares) // 2]
    return (
        f"the main thread was stalled for {middle:.0%} of the middle strip's time from its action to its end "
        f"({shares[0]:.0%} of the least stalled, {shares[-1]:.0%} of the most)"
    )


def save_cards(cards: list[Card], folder: Path, path: Path, quality: int) -> None:
    """One sheet of every card the video holds, in the video's order: what the recording caught of
    the run at a glance, and the first thing to look at when a number does not read."""
    cells: list[tuple[Image.Image, str, bool]] = []
    for card in cards:
        frame_path = folder / f"{(card.first + card.last) // 2 + 1:06d}.jpg"
        if not frame_path.exists():
            continue
        with Image.open(frame_path) as frame:
            small = frame.convert("RGB").resize((108, max(1, round(frame.height * 108 / frame.width))), Image.BOX)
        number = "?" if card.number is None else str(card.number)
        seconds = (card.last - card.first + 1) / RATE
        cells.append((small, f"{card.first / RATE:.1f}s {'T' if card.is_title else 'E'}{number} {seconds:.1f}s", card.number is None))
    if cells:
        compose_sheet(
            "Cards",
            "every title (T) and end (E) card in the video, in its order: when the video shows it, the number read from it "
            "(red: none) and how long it stays",
            cells, 12, quality, path,
        )


def recorder_note(recorded: list[float], seconds: float) -> str:
    """What the recorder wrote, for the log: how many frames, and each second or more without one."""
    if len(recorded) < 2:
        return "the recorder's own frame times could not be read"
    gaps = [(before, after - before) for before, after in zip(recorded, recorded[1:]) if after - before >= 1.0]
    note = f"the recorder wrote {len(recorded)} frames in {seconds:.1f} s"
    if not gaps:
        return note + ", never a second apart"
    listed = ", ".join(f"at {start:.1f} s for {length:.1f} s" for start, length in gaps[:12])
    more = "" if len(gaps) <= 12 else f" and {len(gaps) - 12} more"
    return f"{note}; it wrote none for a second or more {len(gaps)} time{'' if len(gaps) == 1 else 's'}: {listed}{more}"


def cut_strips(args: argparse.Namespace, strips: list[Strip], output: Path) -> int:
    """Cuts every complete strip out of the video; returns how many sheets of frames were written."""
    video = Path(args.video)
    ffmpeg = find_ffmpeg(args.ffmpeg)
    if ffmpeg is None:
        print("filmstrip_sheets: no ffmpeg found (pass --ffmpeg or install imageio-ffmpeg); no strips cut", file=sys.stderr)
        return 0
    size = video_size(ffmpeg, video)
    if size is None:
        print(f"filmstrip_sheets: {video} has no video stream ffmpeg can read; no strips cut", file=sys.stderr)
        return 0
    complete = [strip for strip in strips if strip.is_complete and strip.card is not None]
    if not complete:
        print("filmstrip_sheets: the timeline has no finished strips; no strips cut", file=sys.stderr)
        return 0

    width = args.frame_width
    height = max(2, round(width * size[1] / size[0] / 2) * 2)
    written = 0
    with tempfile.TemporaryDirectory(prefix="filmstrips-") as scratch:
        folder = Path(scratch)
        count, recorded = extract_frames(ffmpeg, video, width, height, folder)
        if count == 0:
            print("filmstrip_sheets: ffmpeg wrote no frames; no strips cut", file=sys.stderr)
            return 0
        cards = find_cards(folder, count)
        numbered = sum(1 for card in cards if card.number is not None)
        print(
            f"filmstrip_sheets: {video.name} {size[0]}x{size[1]}, {count / RATE:.1f} s: "
            f"{sum(1 for card in cards if card.is_title)} title cards and {sum(1 for card in cards if not card.is_title)} end cards, "
            f"{numbered} of them with a number that reads, for the timeline's {len(complete)} strips"
        )
        print(f"filmstrip_sheets: {recorder_note(recorded, count / RATE)}")
        save_cards(cards, folder, output / "cards.jpg", args.quality)
        if numbered and any(strip.number is not None for strip in complete):
            placements = place_by_number(complete, cards, recorded, args.lead)
        else:
            recording_start: float | None = None
            if args.recording_start and Path(args.recording_start).exists():
                recording_start = _number(Path(args.recording_start).read_text().strip())
            earliest = recording_start - EARLY_START if recording_start is not None else None
            by_order = place_by_order(complete, cards, earliest)
            if by_order is None:
                return 0
            placements = by_order

        def frame_at(unix: float, offset: float) -> tuple[Image.Image, int] | None:
            """What the video shows at `unix`, and which of the recorder's frames that is."""
            seconds = unix - offset
            index = round(seconds * RATE)
            path = folder / f"{index + 1:06d}.jpg"
            if index < 0 or not path.exists():
                return None
            with Image.open(path) as frame:
                return frame.convert("RGB"), bisect.bisect_right(recorded, index / RATE + 0.5 / RATE)

        def cells_between(strip: Strip, offset: float, first: float, last: float, step: int) -> list[tuple[Image.Image, str, bool]]:
            """The video's frames from `first` to `last` (Unix time), every `step` of them, labelled
            with their time from the action; the label ends in "=" where the recorder wrote no
            frame since the cell before."""
            assert strip.action is not None
            cells: list[tuple[Image.Image, str, bool]] = []
            shown_before: int | None = None
            for tick in range(0, int((last - first) * RATE) + 1, step):
                unix = first + tick / RATE
                found = frame_at(unix, offset)
                if found is None:
                    continue
                frame, shown = found
                relative = unix - strip.action
                held = bool(recorded) and shown == shown_before
                cells.append((frame, f"{relative:+.2f}{' =' if held else ''}", in_stall(strip, relative)))
                shown_before = shown
            return cells

        missing: list[str] = []
        partly: list[str] = []
        for strip in complete:
            assert strip.action is not None and strip.end is not None
            placement = placements[strip.name]
            title = f"{strip.name}: {placement.verdict}" if placement.verdict else strip.name
            sheet = output / "strips" / f"{strip.name}.jpg"
            detail_sheet = output / "strips" / f"{strip.name}-detail.jpg"
            if placement.offset is None:
                # No frames: whatever the video holds where the clock would put this strip is
                # something else.
                missing.append(strip.name)
                compose_sheet(title, f"{strip.seconds:g} s; {placement.how}", [], args.columns, args.quality, sheet, alarming=True)
                detail_sheet.unlink(missing_ok=True)
                print(f"  {strip.name}: {placement.verdict}; {placement.how}")
                continue
            if placement.verdict:
                partly.append(f"{strip.name} ({placement.verdict})")
            # From just before the action (or from the view's first frame) to just after the end.
            first = max(strip.start if strip.start is not None else strip.action, strip.action - args.lead)
            last = strip.end + 0.1
            step = max(2, math.ceil(RATE * (last - first) / args.frames))
            cells = cells_between(strip, placement.offset, first, last, step)
            legend = "; = nothing new recorded since the cell before" if any(label.endswith("=") for _, label, _ in cells) else ""
            subtitle = (
                f"{strip.seconds:g} s, every {step / RATE * 1000:.0f} ms, times from the action{legend}; "
                f"{stall_note(strip)}; {placement.how}"
            )
            if timelines_note(strip):
                subtitle += f"; {timelines_note(strip)}"
            if strip.notes:
                subtitle += f"; {strip.notes}"
            if cells:
                compose_sheet(title, subtitle, cells, args.columns, args.quality, sheet, alarming=bool(placement.verdict))
                written += 1

            detail = cells_between(strip, placement.offset, strip.action - 0.1, min(strip.end, strip.action + args.detail_seconds), 1)
            legend = "; = nothing new recorded since the cell before" if any(label.endswith("=") for _, label, _ in detail) else ""
            if detail:
                compose_sheet(
                    f"{title}: the first {args.detail_seconds:g} s, every frame",
                    f"{RATE} frames a second, times from the action{legend}; {stall_note(strip)}",
                    detail, args.columns + 2, args.quality, detail_sheet,
                    alarming=bool(placement.verdict),
                )
            print(f"  {strip.name}: {len(cells)} frames, {stall_note(strip)}; {placement.how}")
        for line in recording_breaks(complete, placements):
            print(f"filmstrip_sheets: {line}", file=sys.stderr)
        if partly:
            print(
                f"filmstrip_sheets: {len(partly)} of {len(complete)} strips {'was' if len(partly) == 1 else 'were'} not recorded "
                f"as played (the sheet says how): {', '.join(partly)}",
                file=sys.stderr,
            )
        if missing:
            print(
                f"filmstrip_sheets: {len(missing)} of {len(complete)} strips {'is' if len(missing) == 1 else 'are'} NOT IN THE "
                f"RECORDING (the sheet says so): {', '.join(missing)}",
                file=sys.stderr,
            )
    return written


def shrink_screens(args: argparse.Namespace, output: Path) -> int:
    """Saves each screenshot at `--screen-width` and all of them on one sheet; returns how many."""
    source = Path(args.screenshots)
    screens = sorted(source.glob("*.png"))
    cells: list[tuple[Image.Image, str, bool]] = []
    for path in screens:
        with Image.open(path) as image:
            image = image.convert("RGB")
            scale = args.screen_width / image.width
            small = image.resize((args.screen_width, max(1, round(image.height * scale))), Image.LANCZOS)
            (output / "screens").mkdir(parents=True, exist_ok=True)
            small.save(output / "screens" / f"{path.stem}.jpg", "JPEG", quality=82, optimize=True)
            thumb_width = 240
            thumb = image.resize((thumb_width, max(1, round(image.height * thumb_width / image.width))), Image.LANCZOS)
            # Landscape captures (the iPad battle) are as wide as a phone screen is tall; cap their cell.
            cells.append((thumb, path.stem, False))
    if cells:
        tallest = max(image.height for image, _, _ in cells if image.height > image.width) if any(
            image.height > image.width for image, _, _ in cells
        ) else max(image.height for image, _, _ in cells)
        framed = []
        for image, label, flag in cells:
            cell = Image.new("RGB", (240, tallest), PAPER)
            cell.paste(image, (0, 0))
            framed.append((cell, label[:30], flag))
        compose_sheet("Screens", f"{len(framed)} screenshots", framed, 7, args.quality + 8, output / "screens.jpg")
    return len(cells)


# --- Through a job's log -----------------------------------------------------------------------

LOG_BEGIN = "-----BEGIN REVIEW FILE "
LOG_END = "-----END REVIEW FILE-----"


def print_log(folder: Path) -> int:
    """Prints every file under `folder` as base64 between markers; returns how many."""
    count = 0
    for path in sorted(folder.rglob("*")):
        if not path.is_file():
            continue
        print(f"{LOG_BEGIN}{path.relative_to(folder).as_posix()}-----")
        sys.stdout.write(base64.encodebytes(path.read_bytes()).decode("ascii"))
        print(LOG_END)
        count += 1
    sys.stdout.flush()
    return count


def from_log(log: Path, output: Path) -> int:
    """Writes the files `print_log` printed into a job's log under `output`; returns how many."""
    stamp = re.compile(r"^\ufeff?\d{4}-\d{2}-\d{2}T[\d:.]+Z ")
    name: str | None = None
    lines: list[str] = []
    count = 0
    with log.open(encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            line = stamp.sub("", raw.rstrip("\r\n"))
            if line.startswith(LOG_BEGIN) and line.endswith("-----"):
                name = line[len(LOG_BEGIN):-5]
                lines = []
            elif line == LOG_END and name is not None:
                target = (output / name).resolve()
                if output.resolve() in target.parents:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(base64.b64decode("".join(lines)))
                    count += 1
                name = None
            elif name is not None:
                lines.append(line.strip())
    return count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--video", default="build/motion.mp4", help="CI's recording of the simulator")
    parser.add_argument("--recording-start", default="build/recording-start.txt", help="when the recording began (Unix time)")
    parser.add_argument("--screenshots", default="build/screenshots", help="the screenshot test's output folder")
    parser.add_argument("--timeline", default=None, help="defaults to <screenshots>/filmstrips/timeline.txt")
    parser.add_argument("--output", default="build/review", help="where the sheets go")
    parser.add_argument("--ffmpeg", default=None, help="the ffmpeg binary to use")
    parser.add_argument("--frames", type=int, default=32, help="frames on a strip's sheet, at most")
    parser.add_argument("--columns", type=int, default=8, help="frames in a row")
    parser.add_argument("--frame-width", type=int, default=180, help="width of a frame on a sheet, in pixels")
    parser.add_argument("--lead", type=float, default=0.3, help="seconds shown before the action")
    parser.add_argument("--detail-seconds", type=float, default=1.1, help="how much of a strip its detail sheet covers")
    parser.add_argument("--screen-width", type=int, default=603, help="width of a shrunken screenshot, in pixels")
    parser.add_argument("--quality", type=int, default=72, help="JPEG quality of the sheets")
    parser.add_argument("--print-log", metavar="FOLDER", default=None, help="print FOLDER's files as base64 between markers and stop")
    parser.add_argument("--from-log", metavar="LOG", default=None, help="write the files printed into a job's LOG under --output and stop")
    args = parser.parse_args()

    if args.print_log:
        print_log(Path(args.print_log))
        return 0
    if args.from_log:
        count = from_log(Path(args.from_log), Path(args.output))
        print(f"filmstrip_sheets: {count} files written to {args.output}")
        return 0

    if Image is None:
        print("filmstrip_sheets: Pillow is not installed (pip install pillow); no sheets made", file=sys.stderr)
        return 1
    output = Path(args.output)
    output.mkdir(parents=True, exist_ok=True)
    timeline_path = Path(args.timeline) if args.timeline else Path(args.screenshots) / "filmstrips" / "timeline.txt"

    screens = shrink_screens(args, output) if Path(args.screenshots).is_dir() else 0
    print(f"filmstrip_sheets: {screens} screenshots shrunk")

    if not timeline_path.exists():
        print(f"filmstrip_sheets: no timeline at {timeline_path}; no strips cut", file=sys.stderr)
        return 0
    text = timeline_path.read_text()
    (output / "timeline.txt").write_text(text)
    strips, other = parse_timeline(text)
    for line in other:
        print(f"filmstrip_sheets: timeline: {line}")
    unfinished = [strip.name for strip in strips if not strip.is_complete]
    if unfinished:
        print(f"filmstrip_sheets: never finished: {', '.join(unfinished)}", file=sys.stderr)
    busy = busy_note(strips)
    if busy:
        print(f"filmstrip_sheets: {busy}")
    counted = [strip for strip in strips if strip.timelines_end is not None]
    if counted:
        print("filmstrip_sheets: timelines ticking as each strip ended:")
        for strip in counted:
            which = f": {strip.clocks_end}" if strip.clocks_end else ""
            print(f"  {strip.name} {strip.timelines_end}{which}")
    off_screen = [
        f"{strip.name} ({strip.timelines_before}{': ' + strip.clocks_before if strip.clocks_before else ''})"
        for strip in strips if strip.timelines_before
    ]
    if off_screen:
        print(
            f"filmstrip_sheets: timelines were ticking before {len(off_screen)} of {len(strips)} strips began, so something "
            f"animates off screen: {', '.join(off_screen)}",
            file=sys.stderr,
        )
    if not Path(args.video).exists():
        print(f"filmstrip_sheets: no video at {args.video}; no strips cut", file=sys.stderr)
        return 0
    written = cut_strips(args, strips, output)
    print(f"filmstrip_sheets: {written} of {len(strips)} strips cut into {output / 'strips'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
