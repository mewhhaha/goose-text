# goose-text

Fonts, text shaping and Unicode data for Goose programs, with no C library
underneath. goose-surf, Pen and Scriptw each carry their own version of these
parts today. This library is meant to replace them with one tested copy.

It builds with **goosew → direct memory64 Wasm → wtime-aot → Linux x86-64
ELF**. No consumer uses it yet.

| Module | What it does |
|---|---|
| `text.unicode` | Unicode 17 properties: category, script, widths, joining, mirroring, case |
| `text.utf` | UTF-8 and UTF-16 reading and writing, with replacement of bad input |
| `text.convert` | NFC, NFD, NFKC, NFKD and full case mapping |
| `text.breaks` | Grapheme, word, sentence and line boundaries |
| `text.bidi` | The bidirectional algorithm and visual order |
| `text.sfnt` | TrueType and OpenType files and collections: characters, metrics, names |
| `text.vary` | Variable fonts: axes and every kind of variation the other modules need |
| `text.outline`, `text.cff` | Glyph outlines from `glyf`, CFF and CFF2, and advances |
| `text.layout`, `text.shape` | GSUB, GPOS and kerning, and the shaper that drives them |

[src/example.goose](src/example.goose) shapes a mixed English and Arabic line
from start to finish. [SPEC.md](SPEC.md) states what is supported and what is
not.

## How it is checked

* **Unicode:** every line of the official Unicode 17 test files for
  normalization, segmentation, line breaking and bidi passes, and every
  property is compared for all 1,114,112 code points.
* **Fonts and shaping:** characters, advances, outlines and shaped text are
  compared with HarfBuzz 15 on 26 pinned fonts. The text is about 111,000 real
  and randomly assembled strings in 16 scripts, plus symbols, with lines from
  HarfBuzz's own benchmark texts among them.
* **Damaged fonts:** 8,000 randomly corrupted fonts, and ten written to
  break one limit each, must neither crash nor hang.

Both the `-O0` and `-O2` builds run the full set.

## Speed

Shaping takes about **half the time it takes HarfBuzz 15**, with the same
glyphs in the same places. These are nanoseconds for each character of
HarfBuzz's own benchmark texts, shaped line by line on one core of a shared
2.1 GHz cloud machine. HarfBuzz is built with Clang 18 at `-O3`.

| Font and text | HarfBuzz | goose-text | times as fast |
|---|---:|---:|---:|
| Roboto, English | 57 | 34 | 1.7 |
| DejaVu Sans, English | 52 | 30 | 1.8 |
| Inter variable, English | 149 | 57 | 2.6 |
| EB Garamond, English | 90 | 50 | 1.8 |
| Source Serif variable, JavaScript | 70 | 35 | 2.0 |
| Noto Sans Arabic, Persian | 212 | 103 | 2.0 |
| Amiri, Persian | 690 | 338 | 2.0 |
| Noto Nastaliq Urdu, Persian | 1,007 | 758 | 1.3 |
| Gulzar, Persian | 11,475 | 1,739 | 6.6 |
| Noto Sans CJK, Japanese | 177 | 57 | 3.1 |

`tests/bench.py` measures these and more, and times differ by up to a fifth
from run to run. Looking up a glyph takes as long as in HarfBuzz, and drawing
an outline does too or is faster. The exception is variable TrueType fonts
away from their default design, whose outlines take about 1.5 times as long.

A plan learns what the font does with each glyph the first time it sees it, so
keep one for each font, design position and script. Making one takes 20 to 300
microseconds.

## Build and test

```sh
./build.sh                      # GOOSE_OPT=-O0 for the fast profile
python3 -m venv .venv
.venv/bin/pip install --require-hashes -r tests/requirements.txt
.venv/bin/python tests/test_unicode.py
.venv/bin/python tests/test_font.py
.venv/bin/python tests/test_damage.py
.venv/bin/python tests/bench.py         # needs clang++ or g++, for HarfBuzz
```

The build downloads pinned compilers, and the tests download about 110 MB of
pinned Unicode data, fonts and HarfBuzz's source, all into `build/`.
