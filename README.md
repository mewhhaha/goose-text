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
  compared with HarfBuzz 15 on 23 pinned fonts. The text is about 86,000 real
  and randomly assembled strings in 16 scripts, plus symbols.
* **Damaged fonts:** 8,000 randomly corrupted fonts, and six written to
  break one limit each, must neither crash nor hang.

Both the `-O0` and `-O2` builds run the full set.

## Speed

Shaping is about **two to eight times slower than HarfBuzz**. These are
nanoseconds per character for one 200,000-character run, measured once on a
shared 4-CPU cloud machine, so read them as rough:

| Font | goose-text `-O2` | HarfBuzz |
|---|---:|---:|
| DejaVu Sans, English | 304 | 48 |
| Inter variable, English | 912 | 117 |
| Noto Sans Arabic | 460 | 223 |
| Amiri, Arabic | 1,459 | 362 |

## Build and test

```sh
./build.sh                      # GOOSE_OPT=-O0 for the fast profile
python3 -m venv .venv
.venv/bin/pip install --require-hashes -r tests/requirements.txt
.venv/bin/python tests/test_unicode.py
.venv/bin/python tests/test_font.py
.venv/bin/python tests/test_damage.py
```

The build downloads pinned compilers, and the tests download about 80 MB of
pinned Unicode data and fonts from Debian, all into `build/`.
