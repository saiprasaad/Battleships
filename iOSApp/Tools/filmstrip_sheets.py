#!/usr/bin/env python3
"""Cuts CI's recording of the simulator into one contact sheet per filmstrip.

The filmstrip tests (iOSApp/BattleshipsTests/*Filmstrips.swift) play each moment between a magenta
title card and a green end card and write `filmstrips/timeline.txt`: when each card went up, when
the action ran and when the strip ended (Unix time), and every stall of the main thread meanwhile.
This script finds the title cards in the video, lines each strip up on its own card, and lays the
strip's frames out on a sheet with their times relative to the action, so a sequence can be read at
a glance instead of scrubbing a video. The recorder has been seen to miss a minute and a half of
strips outright; a strip with neither of its cards in the video is marked NOT IN THE RECORDING
rather than shown as whatever the video holds at that time:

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
# `recording-start.txt` only bounds where the video begins. The recorder is launched, three seconds
# pass and the (whole-second) time is written down, so the video cannot begin more than a few
# seconds before that time. But the recorder writes its first frame only when the simulator's
# screen next changes, which CI has shown to be most of a minute later. So the video is searched
# for title cards from where they would be had it begun `LATE_START` seconds late, and from its
# very beginning if they are not found there.
EARLY_START = 5.0
LATE_START = 150.0
# A strip's end card goes up once its last frame has been saved as a still, which takes CI's
# simulator up to a second: it is looked for from a little before the strip's end to this long after.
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
            # "  <name> action=… end=… state=… stalls=…": the strip's second line.
            strip = strips[name]
            strip.action = _number(fields.get("action"))
            strip.end = _number(fields.get("end"))
            strip.stalls = _stalls(fields.get("stalls", "none"))
            if fields.get("state", "0") != "0":
                strip.notes = f"app state {fields['state']} at the end"
        elif len(words) > 1 and re.fullmatch(r"[\d.]+s", words[1]) and "start" in fields:
            # "<name> <seconds>s card=… start=… state=… scenes=…": the strip's first line.
            strip = Strip(name=name, seconds=float(words[1][:-1]))
            strip.start = _number(fields.get("start"))
            strip.card = _number(fields.get("card"))
            if strip.card is None and strip.start is not None:
                # Timelines from before the card's own time was noted: it went up 0.7 s earlier.
                strip.card = strip.start - 0.7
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


def extract_frames(
    ffmpeg: str, video: Path, begin: float, length: float | None, width: int, height: int, folder: Path
) -> int:
    """Writes `length` seconds of the video from `begin` (all of it when `length` is nil) as `RATE`
    JPEGs a second, `width` by `height`; returns how many."""
    command = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-ss", f"{max(0.0, begin):.3f}"]
    if length is not None:
        command += ["-t", f"{max(1.0, length):.3f}"]
    command += [
        "-i", str(video),
        "-vf", f"fps={RATE},scale={width}:{height}:flags=area",
        "-q:v", "3", str(folder / "%06d.jpg"),
    ]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        print(f"filmstrip_sheets: ffmpeg failed: {result.stderr.strip()[:400]}", file=sys.stderr)
    return len(list(folder.glob("*.jpg")))


def _is_card(image: Image.Image, is_colour) -> bool:
    """Whether a frame is a card: two bands clear of its title are both the card's colour."""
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


def card_onsets(folder: Path, count: int) -> tuple[list[int], list[int]]:
    """The frames (0-based) on which a title card appears after at least five frames without one,
    and the same for end cards."""
    titles: list[int] = []
    ends: list[int] = []
    clear_of_title = clear_of_end = 5
    for index in range(count):
        with Image.open(folder / f"{index + 1:06d}.jpg") as frame:
            frame = frame.convert("RGB")
            is_title, is_end = is_title_card(frame), is_end_card(frame)
        if is_title:
            if clear_of_title >= 5:
                titles.append(index)
            clear_of_title = 0
        else:
            clear_of_title += 1
        if is_end:
            if clear_of_end >= 5:
                ends.append(index)
            clear_of_end = 0
        else:
            clear_of_end += 1
    return titles, ends


def align(strips: list[Strip], onsets: list[float], earliest: float | None) -> tuple[float | None, dict[str, float], int]:
    """Lines the video up with the timeline.

    `onsets` are video times (seconds) at which a title card appears; every strip knows the Unix
    time its card went up. The video's clock runs with the wall clock, so one offset (the Unix time
    of the video's first frame, no earlier than `earliest` when that is known) puts every card on
    its onset: the offset the most cards agree on wins. Returns it, each found card's own offset,
    and how many cards agreed. Fewer than three agreeing (or than all of them, when there are fewer
    cards) is no alignment at all.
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
    An `alarming` sheet has its title in the flag's colour: its frames are not to be trusted."""
    if not cells:
        return
    cell_width = max(image.width for image, _, _ in cells)
    cell_height = max(image.height for image, _, _ in cells)
    label_font = load_font(13)
    title_font = load_font(18)
    gap, label_height, header = 6, 18, 50
    columns = max(1, min(columns, len(cells)))
    rows = math.ceil(len(cells) / columns)
    sheet = Image.new(
        "RGB",
        (gap + columns * (cell_width + gap), header + rows * (cell_height + label_height + gap) + gap),
        PAPER,
    )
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


def cut_strips(args: argparse.Namespace, strips: list[Strip], output: Path) -> int:
    """Cuts every complete strip out of the video; returns how many sheets were written."""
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

    recording_start: float | None = None
    if args.recording_start and Path(args.recording_start).exists():
        recording_start = _number(Path(args.recording_start).read_text().strip())
    first_card = min(strip.card for strip in complete if strip.card is not None)
    last_end = max(strip.end for strip in complete if strip.end is not None)
    # The video began no earlier than this, and the strips end no later in it than `last_end` does
    # then. Where they begin depends on how late the recorder wrote its first frame.
    earliest = recording_start - EARLY_START if recording_start is not None else None
    begin = max(0.0, first_card - earliest - LATE_START) if earliest is not None else 0.0
    length = (last_end - earliest + 2) - begin if earliest is not None else None

    width = args.frame_width
    height = max(2, round(width * size[1] / size[0] / 2) * 2)
    written = 0
    with tempfile.TemporaryDirectory(prefix="filmstrips-") as scratch:
        folder = Path(scratch)
        count = extract_frames(ffmpeg, video, begin, length, width, height, folder)
        titles, ends = card_onsets(folder, count)
        onsets = [begin + index / RATE for index in titles]
        shared, own, agreeing = align(complete, onsets, earliest)
        if shared is None and begin > 0:
            # The recorder started later still: look from the video's first frame.
            print(
                f"filmstrip_sheets: {len(onsets)} title cards from {begin:.1f}s on, {agreeing} in step with the timeline; "
                "looking from the start of the video"
            )
            for stale in folder.glob("*.jpg"):
                stale.unlink()
            length = length + begin if length is not None else None
            begin = 0.0
            count = extract_frames(ffmpeg, video, begin, length, width, height, folder)
            titles, ends = card_onsets(folder, count)
            onsets = [index / RATE for index in titles]
            shared, own, agreeing = align(complete, onsets, earliest)
        if count == 0:
            print("filmstrip_sheets: ffmpeg wrote no frames; no strips cut", file=sys.stderr)
            return 0
        if shared is None:
            print(
                f"filmstrip_sheets: found {len(onsets)} title cards, {agreeing} in step with the timeline's "
                f"{len(complete)}: that is no alignment; no strips cut",
                file=sys.stderr,
            )
            return 0
        print(
            f"filmstrip_sheets: {video.name} {size[0]}x{size[1]}, {count} frames from {begin:.1f}s, "
            f"{len(onsets)} title cards of which {agreeing} are in step with the timeline's {len(complete)}, "
            f"video began at {shared:.2f} "
            f"({'recording-start ' + format(shared - recording_start, '+.2f') + 's' if recording_start is not None else 'no recording-start'}), "
            f"strips from {first_card - shared:.1f}s through {last_end - shared:.1f}s"
        )

        def frame_at(unix: float, offset: float) -> Image.Image | None:
            index = round((unix - offset - begin) * RATE)
            path = folder / f"{index + 1:06d}.jpg"
            if index < 0 or not path.exists():
                return None
            with Image.open(path) as frame:
                return frame.convert("RGB")

        end_onsets = [begin + index / RATE for index in ends]
        missing: list[str] = []
        for strip in complete:
            assert strip.action is not None and strip.end is not None
            offset = own.get(strip.name, shared)
            is_there = True
            if strip.name in own:
                lined_up = "lined up on its own card"
            else:
                # Without its title card a strip is placed by the others'. If its end card isn't
                # where that puts it either, the recorder missed the strip and the video holds
                # something else at that time: the sheet says so rather than pass for the strip.
                expected = strip.end - shared
                is_there = any(-END_CARD_EARLY <= onset - expected <= END_CARD_LATE for onset in end_onsets)
                lined_up = (
                    "its title card was not found: lined up on the others"
                    if is_there
                    else "neither its title card nor its end card is where the timeline puts them: these frames are of something else"
                )
                if not is_there:
                    missing.append(strip.name)
            title = strip.name if is_there else f"{strip.name}: NOT IN THE RECORDING"
            # From just before the action (or from the view's first frame) to just after the end.
            first = max(strip.start if strip.start is not None else strip.action, strip.action - args.lead)
            last = strip.end + 0.1
            step = max(2, math.ceil(RATE * (last - first) / args.frames))
            cells: list[tuple[Image.Image, str, bool]] = []
            ticks = int((last - first) * RATE)
            for tick in range(0, ticks + 1, step):
                unix = first + tick / RATE
                frame = frame_at(unix, offset)
                if frame is not None:
                    relative = unix - strip.action
                    cells.append((frame, f"{relative:+.2f}", in_stall(strip, relative)))
            subtitle = f"{strip.seconds:g} s, every {step / RATE * 1000:.0f} ms, times from the action; {stall_note(strip)}; {lined_up}"
            if strip.notes:
                subtitle += f"; {strip.notes}"
            compose_sheet(
                title, subtitle, cells, args.columns, args.quality, output / "strips" / f"{strip.name}.jpg",
                alarming=not is_there,
            )
            written += 1 if cells else 0

            detail: list[tuple[Image.Image, str, bool]] = []
            detail_last = min(strip.end, strip.action + args.detail_seconds)
            ticks = int((detail_last - (strip.action - 0.1)) * RATE)
            for tick in range(0, ticks + 1):
                unix = strip.action - 0.1 + tick / RATE
                frame = frame_at(unix, offset)
                if frame is not None:
                    relative = unix - strip.action
                    detail.append((frame, f"{relative:+.2f}", in_stall(strip, relative)))
            compose_sheet(
                f"{title}: the first {args.detail_seconds:g} s, every frame",
                f"{RATE} frames a second, times from the action; {stall_note(strip)}",
                detail, args.columns + 2, args.quality, output / "strips" / f"{strip.name}-detail.jpg",
                alarming=not is_there,
            )
            print(f"  {strip.name}: {len(cells)} frames, {stall_note(strip)}; {lined_up}")
        if missing:
            print(
                f"filmstrip_sheets: {len(missing)} of {len(complete)} strips are NOT IN THE RECORDING "
                f"(their sheets are marked): {', '.join(missing)}",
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
    if not Path(args.video).exists():
        print(f"filmstrip_sheets: no video at {args.video}; no strips cut", file=sys.stderr)
        return 0
    written = cut_strips(args, strips, output)
    print(f"filmstrip_sheets: {written} of {len(strips)} strips cut into {output / 'strips'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
