# /// script
# requires-python = ">=3.10"
# dependencies = ["pillow==12.2.0"]
# ///
"""On macOS with uv and FFmpeg (libx264), run: uv run Scripts/arena-race.py

Replay the middle of three Quick runs ranked by median gap and the earlier
Skydive reference. The footer summarizes a separate same-model retest.
One OpenSky run was affected by the test setup and is excluded there.
The JSON keeps the original first-hit intervals in ms and local test dates.
"""
import json
import subprocess
from bisect import bisect_right
from collections import Counter
from datetime import date
from functools import lru_cache
from itertools import accumulate
from pathlib import Path
from statistics import median

from PIL import Image, ImageDraw, ImageFont

DOCS = Path(__file__).resolve().parents[1] / "docs"
DATA = json.loads((DOCS / "arena-race.json").read_text())
RUNS = DATA["finishers"]
N = DATA["targets"]
SIZE = DATA["size"]
HITS = [list(accumulate(run["reactions"], initial=0)) for run in RUNS]
WIDTH, HEIGHT = 840, 500
FPS, SECONDS, LEAD_MS = 50, 11, 480
BG, WHITE, MUTED, RULE = "#0b1220", "#f6f9ff", "#afbed2", "#2a394f"
LANES = [(28, "#53ebd0", "#183e42"), (436, "#b4acff", "#302e52")]

# All display text except product names and scores.
TITLE = "Speed Grid"
CLOCK = "Timing starts on the first hit"
GAP = "median gap"
HIT_COUNT = "{count}/{total} hits"
FINISH = "Finished"
RETEST = DATA["retest"]
RETEST_TITLE = f"{RETEST['model']} retest"
FREEFALL = "{hitsPerRun}/{total} at {seconds} s ({runs} runs)"
OPENSKY = "stopped at {hitsPerRun}/{total} ({validRuns} valid runs)"
DATES = sorted(date.fromisoformat(run["date"]) for run in RUNS)
NOTE = (f"1× replay of recorded hits  ·  {DATES[0]:%b %d}–{DATES[-1]:%d, %Y}  ·  "
        f"Seed {DATA['seed']}  ·  conditions differ, see docs/arena.md")


def targets():
    """Match Arena.targets: unsigned 32-bit LCG, skipping immediate repeats."""
    state, cells = DATA["seed"], []
    while len(cells) < N:
        state = (1664525 * state + 1013904223) % 2**32
        cell = (state * SIZE**2) >> 32
        if not cells or cells[-1] != cell:
            cells.append(cell)
    return cells


CELLS = targets()


@lru_cache(None)
def font(size, weight):
    name, index = {"bold": ("HelveticaNeue", 1), "medium": ("HelveticaNeue", 10),
                   "mono": ("Menlo", 0)}[weight]
    return ImageFont.truetype(f"/System/Library/Fonts/{name}.ttc", size * 2, index=index)


def label(d, x, y, text, size, color=WHITE, weight="medium", anchor="lm"):
    d.text((2*x, 2*y), text, color, font=font(size, weight), anchor=anchor)


def rect(d, x, y, w, h, r, fill, edge=None):
    d.rounded_rectangle((x*2, y*2, (x+w)*2-1, (y+h)*2-1), r*2, fill, edge, 2)


def center(left, cell):
    return left + 22 + 47*(cell % SIZE), 128 + 28*(cell // SIZE)


def backdrop():
    image = Image.new("RGB", (WIDTH*2, HEIGHT*2), BG)
    d = ImageDraw.Draw(image)
    for i, color in enumerate(("#3881ff", "#51bcfa", "#53ebd0")):
        x = 56 + 16*i
        d.polygon([(x, 78), (x+17, 40), (x+28, 40), (x+11, 78)], color)
    label(d, 69, 30, TITLE, 24, weight="bold")
    label(d, 812, 30, CLOCK, 16, MUTED, anchor="rm")
    for y in (59, 405, 456):
        rect(d, 28, y, 784, 1, 0, RULE)
    rect(d, 419.5, 79, 1, 307, 0, RULE)
    for (left, color, dim), run in zip(LANES, RUNS):
        label(d, left, 88, run["agent"], 26, color, "bold")
        if "setting" in run:
            rect(d, left+121, 76, 58, 25, 6, dim)
            label(d, left+150, 88, run["setting"], 15, color, "bold", "mm")
        label(d, left+283, 88, f'{median(run["reactions"]):,.0f} ms', 22, WHITE, "bold", "rm")
        label(d, left+376, 89, GAP, 15, MUTED, anchor="rm")
        for i in range(SIZE**2):
            x, y = center(left, i)
            rect(d, x-22, y-12, 44, 24, 5, "#19263a", "#26364c")
            rect(d, x-1, y-1, 2, 2, 1, "#465975")
    label(d, 28, 430, RETEST_TITLE, 16, MUTED)
    label(d, 231, 430, "Freefall", 16, WHITE, "bold")
    label(d, 297, 430, FREEFALL.format(**RETEST["Freefall"], total=N, seconds=DATA["seconds"]), 16, MUTED)
    label(d, 505, 430, "OpenSky", 16, WHITE, "bold")
    label(d, 582, 430, OPENSKY.format(**RETEST["OpenSky"], total=N), 16, MUTED)
    label(d, 420, 478, NOTE, 15, MUTED, anchor="mm")
    return image


def draw_lane(d, lane, times, elapsed):
    left, color, dim = lane
    count = bisect_right(times, elapsed)
    finished = count == N
    ms = max(0, min(elapsed, times[-1]))
    label(d, left, 358, HIT_COUNT.format(count=count, total=N), 20, color, "bold")
    if finished:
        label(d, left+184, 358, FINISH, 16, color, "bold", "mm")
    label(d, left+374, 358, f"{int(ms+0.5)/1000:.3f} s", 19, WHITE, "mono", "rm")
    for i in range(N):
        rect(d, left+i*38, 380, 34, 6, 3, color if i < count else RULE)

    # B4 occurs twice. Draw the new target over any older hit indicator.
    for cell, hits in Counter(CELLS[:count]).items():
        x, y = center(left, cell)
        rect(d, x-22, y-12, 44, 24, 5, dim)
        for j in range(hits):
            cx = 2*x + (2*j+1-hits)*15
            d.line([(cx-10, 2*y), (cx-3, 2*y+7), (cx+11, 2*y-7)], color, 4)
    if not finished:
        x, y = center(left, CELLS[count])
        rect(d, x-22, y-12, 44, 24, 5, "#2158ff", "#719bff")
        d.circle((2*x, 2*y), 16, outline=WHITE, width=4)
        d.circle((2*x, 2*y), 6, WHITE)
    if count and (age := elapsed-times[count-1]) < 460:
        # A click marker only. The export records no pointer trajectories.
        x, y = center(left, CELLS[count-1])
        alpha = 1 - age/460
        d.circle((2*x, 2*y), 16+35*(1-alpha), outline=color, width=round(5*alpha))
        arrow = [(0, 0), (3, 23), (9, 17), (15, 27), (20, 24), (14, 14), (23, 13)]
        points = [(2*x+2+dx*1.6, 2*y+dy*1.6) for dx, dy in arrow]
        d.polygon(points, WHITE)
        d.line(points+[points[0]], BG, 3, joint="curve")


def frame(base, elapsed):
    image = base.copy()
    draw = ImageDraw.Draw(image)
    for lane, times in zip(LANES, HITS):
        draw_lane(draw, lane, times, elapsed)
    return image


def render():
    for run, times in zip(RUNS, HITS):
        if len(times) != N or abs(times[-1]-run["ms"]) > 0.001:
            raise ValueError(f'Check the intervals for {run["agent"]}')
    base = backdrop()
    output = DOCS / "assets" / "arena-race"
    command = ["ffmpeg", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
               "-s", f"{WIDTH*2}x{HEIGHT*2}", "-r", str(FPS), "-i", "-", "-an", "-c:v",
               "libx264", "-pix_fmt", "yuv420p", "-crf", "16", "-movflags", "+faststart",
               output.with_suffix(".mp4")]
    # Share a palette to keep the stationary parts of the GIF identical.
    palette = frame(base, 100).resize((WIDTH, HEIGHT)).quantize(colors=255)
    gif = []
    with subprocess.Popen(command, stdin=subprocess.PIPE) as encoder:
        with encoder.stdin:
            for i in range(SECONDS*FPS):
                image = frame(base, i*1000/FPS - LEAD_MS)
                encoder.stdin.write(image.tobytes())
                if i % 2 == 0:
                    small = image.resize((WIDTH, HEIGHT), Image.Resampling.LANCZOS)
                    gif.append(small.quantize(palette=palette, dither=Image.Dither.NONE))
        if encoder.wait():
            raise RuntimeError("MP4 encoding failed")
    gif[0].save(output.with_suffix(".gif"), save_all=True, append_images=gif[1:],
                duration=2000//FPS, loop=0, optimize=True)


if __name__ == "__main__":
    render()
