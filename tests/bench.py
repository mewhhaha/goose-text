"""Time goose-text against HarfBuzz 15 on HarfBuzz's own texts and more.

    .venv/bin/python tests/bench.py [milliseconds] [names...]

HarfBuzz is built from its source with $CXX (clang++ or g++) at -O3. Both read
the same UTF-8, one line at a time, and keep what they learn of a font.
"""
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

import fetch
from probe import ROOT, build

PERF = fetch.harfbuzz()/"perf"
SERIF = fetch.harfbuzz()/"test/subset/data/fonts/SourceSerifVariable-Roman.ttf"
PRINCE, WORDS, FARSI = "en-thelittleprince", "en-words", "fa-thelittleprince"
INTER = fetch.font("inter", "InterVariable.ttf")
CASES = [       # what, font, text, weight
    ("Roboto, English", PERF/"fonts/Roboto-Regular.ttf", PRINCE, 0),
    ("Roboto, English words", PERF/"fonts/Roboto-Regular.ttf", WORDS, 0),
    ("DejaVu Sans, English", fetch.font("dejavu", "DejaVuSans.ttf"), PRINCE, 0),
    ("Liberation Sans, English words", fetch.font("liberation", "LiberationSans-Regular.ttf"), WORDS, 0),
    ("EB Garamond, English", fetch.font("garamond", "EBGaramond12-Regular.otf"), PRINCE, 0),
    ("Inter variable, English", INTER, PRINCE, 0),
    ("Inter variable at 700, English", INTER, PRINCE, 700),
    ("Source Serif variable, JavaScript", SERIF, "react-dom", 0),
    ("Source Serif variable at 700, JavaScript", SERIF, "react-dom", 700),
    ("Noto Sans Arabic, Persian", fetch.font("noto", "NotoSansArabic-Regular.ttf"), FARSI, 0),
    ("Amiri, Persian", PERF/"fonts/Amiri-Regular.ttf", FARSI, 0),
    ("Noto Nastaliq Urdu, Persian", PERF/"fonts/NotoNastaliqUrdu-Regular.ttf", FARSI, 0),
    ("Noto Nastaliq Urdu, Persian words", PERF/"fonts/NotoNastaliqUrdu-Regular.ttf", "fa-words", 0),
    ("Gulzar, Persian", PERF/"fonts/Gulzar-Regular.ttf", FARSI, 0),
    ("Gulzar, Persian words", PERF/"fonts/Gulzar-Regular.ttf", "fa-words", 0),
    ("Noto Sans CJK, Japanese", fetch.font("cjk", "NotoSansCJK-Regular.ttc"), "ja-runs", 0),
]


def reference():
    program = ROOT/"build/bench_harfbuzz"
    source = ROOT/"tests/bench_harfbuzz.cc"
    if not program.exists() or program.stat().st_mtime < source.stat().st_mtime:
        compiler = os.environ.get("CXX") or shutil.which("clang++") or "g++"
        harfbuzz = fetch.harfbuzz()/"src"
        subprocess.run([compiler, "-O3", "-DNDEBUG", "-fno-exceptions", "-fno-rtti", "-pthread", "-I", harfbuzz,
                        source, harfbuzz/"harfbuzz.cc", "-o", program], check=True)
    return program


def padded(body):
    return struct.pack("<I", len(body))+body+bytes(-len(body) % 4)


def time(font, text, weight, limit):
    """The replies of HarfBuzz and goose-text, each the best of two turns."""
    data = padded(font.read_bytes())+padded(text.read_bytes() if text else b"")+struct.pack("<II", limit, weight*65536)
    command = [HARFBUZZ, font, text or "-", str(limit)]+([f"wght={weight}"] if weight else [])
    turns = [[], []]
    for _ in range(2):
        for replies, args, given in (turns[0], command, None), (turns[1], [GOOSE], data):
            done = subprocess.run(args, input=given, stdout=subprocess.PIPE, check=True)
            replies.append([int(x) for x in done.stdout.split()])
    return turns


GOOSE, HARFBUZZ = build("bench"), reference()
limit = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 40
names = [a.lower() for a in sys.argv[1:] if not a.isdigit()]
chosen = [c for c in CASES if not names or any(n in c[0].lower() for n in names)]
different, ratios = False, []

print("| Shaping, ns for each character | HarfBuzz | goose-text | times as fast |\n|---|---:|---:|---:|")
for what, font, text, weight in chosen:
    theirs, ours = time(font, PERF/f"texts/{text}.txt", weight, limit)
    a, b = (min(r[4] for r in replies)/replies[0][0] for replies in (theirs, ours))
    same = theirs[0][:3] == ours[0][:3]
    different |= not same
    ratios.append(a/b)
    print(f"| {what} | {a:,.0f} | {b:,.0f} | {a/b:.1f} |{'' if same else ' DIFFERENT GLYPHS'}", flush=True)
print(f"\nIn the geometric mean {math.exp(sum(map(math.log, ratios))/len(ratios)):.1f} times as fast.\n")

print("| Fonts, ns each: HarfBuzz / goose-text | character to glyph | advance | outline |\n|---|---:|---:|---:|")
seen = set()
for what, font, _, weight in chosen:
    if (font, weight) in seen:
        continue
    seen.add((font, weight))
    theirs, ours = time(font, None, weight, limit//2)
    cells = [f"{min(r[i] for r in theirs)/10:,.0f} / {min(r[i] for r in ours)/10:,.0f}" for i in range(3)]
    print(f"| {what.split(',')[0]} | {' | '.join(cells)} |", flush=True)
raise SystemExit(different)
