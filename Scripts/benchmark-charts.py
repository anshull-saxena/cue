#!/usr/bin/env python3
"""Draws the three charts of BENCHMARKS.md. The numbers are the ones in its tables: python3 Scripts/benchmark-charts.py"""
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "docs"
FONT = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Helvetica, Arial, sans-serif"
THEMES = {
    "light": dict(ink="#0b0d10", soft="#59636e", line="#d5dae0", band="#eef0f4", rest="#a9b1bc", cue="#e0400c"),
    "dark": dict(ink="#f0f3f6", soft="#9aa5b1", line="#343b44", band="#1b2028", rest="#59636f", cue="#ff6a38"),
}
# Megabytes (1,000,000 bytes) of the smallest Apple Silicon download, 24 December 2026
SIZES = [("Open Voice Cursor", 2.2), ("Cue", 4.8), ("DeskDive", 5.7), ("OpenDive", 9.2), ("Dive Makeup", 35.9),
         ("Tandem", 52.6), ("Freefall", 146.7), ("Open Skydive", 151.7), ("Opensky", 187.3), ("MiniSkydive", 281.0)]
# Milliseconds from letting go of the talk key to the first action, median of 20 runs, the model starting to answer after 1,200
KEY = [("First scroll", 1203, 24), ("Scroll again", 1, 24), ("Type", 1242, 1232), ("Click", 1203, 1678)]
# Seconds after the first word, the middle of five runs
SPEECH = 11.7
DONE = [("Opens Chrome", 4.21), ("Opens Google", 9.81), ("Opens YouTube", 11.85), ("Opens Twitter", 12.69),
        ("Opens Instagram", 12.69), ("Opens GitHub", 12.82), ("Opens Notes", 15.22)]


def text(x, y, words, fill, size=14, weight=400, anchor="start"):
    return f'<text x="{x:.1f}" y="{y:.1f}" fill="{fill}" font-size="{size}" font-weight="{weight}" text-anchor="{anchor}">{words}</text>'


def page(name, theme, height, title, body):
    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 760 {height}" width="760" height="{height}" role="img" font-family="{FONT}">'
           f"<title>{title}</title>{''.join(body)}</svg>\n")
    (OUT / f"{name}-{theme}.svg").write_text(svg)


def sizes(theme, c):
    left, wide, row = 160, 520, 30
    body = [text(0, 20, "Download size, in megabytes", c["ink"], 16, 600)]
    for i, (name, size) in enumerate(SIZES):
        y, own = 42 + i * row, name == "Cue"
        width = max(3, size / 281 * wide)
        r = min(4, width / 2)
        body += [text(left - 12, y + 15, name, c["ink"], 14, 600 if own else 400, "end"),
                 f'<path d="M{left} {y + 2}h{width - r:.1f}a{r} {r} 0 0 1 {r} {r}v{18 - 2 * r}a{r} {r} 0 0 1 -{r} {r}h-{width - r:.1f}z" fill="{c["cue"] if own else c["rest"]}"/>',
                 text(left + width + 8, y + 15, f"{size:g}" if size < 100 else f"{size:.0f}", c["ink"], 14, 600 if own else 400)]
    page("size", theme, 42 + len(SIZES) * row + 4, "Download size of ten open source apps. Cue is second smallest at 4.8 MB.", body)


def timeline(theme, c):
    left, wide, row, top = 160, 560, 30, 74
    def x(s): return left + s / 17 * wide
    bottom = top + len(DONE) * row
    body = [text(0, 20, "What is done while one sentence is still being said", c["ink"], 16, 600),
            f'<rect x="{x(0)}" y="{top - 10}" width="{x(SPEECH) - x(0):.1f}" height="{bottom - top + 12}" rx="4" fill="{c["band"]}"/>',
            text(x(0) + 2, top - 20, "You are talking", c["soft"], 13), text(x(SPEECH), top - 20, "You stop, 11.7 s", c["soft"], 13, 400, "middle"),
            f'<path d="M{x(SPEECH):.1f} {top - 10}V{bottom + 2}" stroke="{c["soft"]}" stroke-width="1.5"/>']
    for i, (name, at) in enumerate(DONE):
        y, early = top + i * row + 10, at < SPEECH
        mark = f'fill="{c["cue"]}"' if early else f'fill="none" stroke="{c["cue"]}" stroke-width="2.5"'
        near = at > 9
        body += [text(left - 12, y + 5, name, c["ink"], 14, 400, "end"), f'<circle cx="{x(at):.1f}" cy="{y}" r="{6 if early else 5}" {mark}/>',
                 text(x(at) + (-14 if early and near else 14), y + 5, f"{at:.1f} s", c["ink"], 13, 400, "end" if early and near else "start")]
    body += [text(x(s), bottom + 20, f"{s} s", c["soft"], 12, 400, "middle") for s in (0, 4, 8, 12, 16)]
    page("while-you-talk", theme, bottom + 28, "Two of seven things are done before an 11.7 second sentence ends, and the last one 3.5 seconds after it.", body)


ALT = ("Time to the first action, without speech recognition. First scroll: Cue 1.20 seconds, Freefall 0.02. Scroll again: Cue under 0.01, "
       "Freefall 0.02. Type: Cue 1.24, Freefall 1.23. Click: Cue 1.20, Freefall 1.68.")


def latency(theme, c):
    left, wide, top = 160, 480, 78
    body = [text(0, 20, "From letting go of the key to the first action, in seconds", c["ink"], 16, 600),
            text(0, 42, "Same 1.2 second wait for a stand-in model. Neither includes speech recognition.", c["soft"], 13)]
    for i, (name, cue, freefall) in enumerate(KEY):
        y = top + i * 66
        body.append(text(0, y + 25, name, c["ink"], 14, 600))
        for j, (app, ms) in enumerate((("Cue", cue), ("Freefall", freefall))):
            at, width = y + j * 22, max(3, ms / 1700 * wide)
            r = min(4, width / 2)
            body += [text(left - 12, at + 14, app, c["ink"], 14, 600 if app == "Cue" else 400, "end"),
                     f'<path d="M{left} {at}h{width - r:.1f}a{r} {r} 0 0 1 {r} {r}v{18 - 2 * r}a{r} {r} 0 0 1 -{r} {r}h-{width - r:.1f}z" fill="{c["cue"] if app == "Cue" else c["rest"]}"/>',
                     text(left + width + 8, at + 14, f"{ms / 1000:.2f}" if ms >= 10 else "under 0.01", c["ink"], 14, 600 if app == "Cue" else 400)]
    page("latency", theme, top + len(KEY) * 66 - 8, ALT, body)


for name, colors in THEMES.items():
    latency(name, colors)
    sizes(name, colors)
    timeline(name, colors)
