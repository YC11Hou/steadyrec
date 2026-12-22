#!/usr/bin/env python3
"""Draw docs/switching.svg from two switch_test.py results: which microphone was selected, and which one each recorder kept.

Usage: switch_chart.py RESULT_STEADYREC.json RESULT_BASELINE.json OUT.svg
"""
import json
import sys

COLORS = {"A": "#257de0", "B": "#f47230", "C": "#00b894", None: "#e4e4e4"}
LEFT, WIDTH, ROW, BAR = 214, 700, 62, 34
FONT = 'font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif"'


def merged(spans, shortest=0.1):
    """Joins neighbours of the same microphone; spans under 0.1 s are too narrow to see and join the one before."""
    got = []
    for a, b, mic in spans:
        if got and (got[-1][2] == mic or b - a < shortest):
            got[-1][1] = b
        else:
            got.append([a, b, mic])
    return got


def lane(y, title, note, spans, total, label=True):
    out = [f'<text x="24" y="{y + 15}" font-size="14" font-weight="600" fill="#191919">{title}</text>',
           f'<text x="24" y="{y + 32}" font-size="12" fill="#666666">{note}</text>']
    for a, b, mic in spans:
        x, w = LEFT + a / total * WIDTH, (b - a) / total * WIDTH
        out.append(f'<rect x="{x + 1:.1f}" y="{y}" width="{max(w - 2, 0.5):.1f}" height="{BAR}" rx="{4 if w > 12 else 0}" fill="{COLORS[mic]}"/>')
        if label and w > 26:
            text = "Lid closed" if mic is None else f"Mic {mic}" if w > 52 else mic
            out.append(f'<text x="{x + w / 2:.1f}" y="{y + 22}" font-size="13" font-weight="600" text-anchor="middle" fill="{"#ffffff" if mic else "#666666"}">{text}</text>')
    return out


def main(ours, base, target):
    ours, base = (json.load(open(p)) for p in (ours, base))
    keep = [e for e in ours["expected"] if e[2]]
    end = next((e[0] for e in ours["expected"] if e[3].startswith("Switch every")), keep[-1][1])
    cut = [p for p in ours["expected"] if p[0] < end]
    asked = merged([[a, min(b, end), m] for a, b, m, _ in cut])
    height = 62 + 2 * ROW + BAR + 22 + 20

    def heard(r):
        return merged([[a, min(b, end), m] for a, b, m in r["heard"] if a < end])
    body = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {LEFT + WIDTH + 24} {height}" {FONT} role="img" aria-label="Which microphone each recorder kept while the selected microphone changed">',
            f'<rect width="100%" height="100%" rx="10" fill="#ffffff"/>',
            f'<text x="24" y="36" font-size="17" font-weight="700" fill="#191919">You switch microphones. Does the recording follow?</text>']
    body += lane(62, "Microphone in use", "what the test selected", asked, end)
    body += lane(62 + ROW, "SteadyRec", "microphone heard in the file", heard(ours), end)
    body += lane(62 + 2 * ROW, "screencapture -v -g", "microphone heard in the file", heard(base), end)
    y = 62 + 2 * ROW + BAR + 22
    body += [f'<text x="{LEFT + s / end * WIDTH:.1f}" y="{y}" font-size="12" fill="#666666" text-anchor="middle">{s} s</text>' for s in range(0, int(end) + 1, 10)]
    open(target, "w").write("\n".join(body + ["</svg>"]) + "\n")


if __name__ == "__main__":
    main(*sys.argv[1:4])
