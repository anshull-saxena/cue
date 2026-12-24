#!/usr/bin/env python3
"""Draws the two charts of BENCHMARKS.md. The numbers are the ones in its tables: python3 Scripts/benchmark-charts.py"""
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
# Seconds after the first word, the middle of three runs
SPEECH = 11.7
DONE = [("Opens Chrome", 4.17), ("Opens Google", 9.76), ("Opens YouTube", 10.32), ("Opens Twitter", 10.32),
        ("Opens Instagram", 11.84), ("Opens GitHub", 12.25), ("Opens Notes", 12.76)]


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
    def x(s): return left + s / 14 * wide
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
    body += [text(x(s), bottom + 20, f"{s} s", c["soft"], 12, 400, "middle") for s in (0, 4, 8, 12)]
    page("while-you-talk", theme, bottom + 28, "Four of seven things are done before an 11.7 second sentence ends, and the last one 1.1 seconds after it.", body)


for name, colors in THEMES.items():
    sizes(name, colors)
    timeline(name, colors)
