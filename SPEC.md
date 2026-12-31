# Specification

## Text

Text is an array of code points (`u32`). `text.utf` converts from UTF-8 and
UTF-16 and reports where each character starts, and those offsets can be the
clusters given to the shaper. Bad input becomes U+FFFD, one for each maximal
ill-formed part as the Unicode standard recommends.

All data is **Unicode 17.0.0**. `tools/generate_unicode.py` builds the tables
from the official files, and the tests check that the checked-in copy is
current. Line breaking follows UAX 14 without tailoring. Thai, Lao, Khmer and
Myanmar need a dictionary to break between words, which this library does not
have.

## Fonts

A `sfnt::Face` borrows the font file's bytes. Every read is bounds-checked and
yields zero outside the table, so a damaged font gives wrong glyphs rather
than a trap. Work is limited too: component depth, charstring steps, the
lookups and rules a run may try, and its glyphs, to 64 for each character or
16,384 if that is more. What a plan learns of a font is limited to about a
million entries of each kind, after which it starts over with the next run.

| Area | Supported |
|---|---|
| Containers | TrueType, OpenType and collections. Not WOFF or WOFF2 |
| `cmap` | Formats 0, 4, 6, 10, 12, 13 and 14 (variation sequences) |
| Outlines | `glyf` with composites, CFF, CFF2. No hinting, bitmaps or color |
| Variations | `fvar`, `avar`, `gvar`, `HVAR`, `MVAR`, CFF2 blends, layout variations |

## Shaping

`shaper::prepare` makes a plan for one font, design position, script, language
and direction, and `shaper::shape` applies it to a run. The caller splits text
into runs. Results are in font units, from left to right.

HarfBuzz is the reference, with its default settings and cluster level. A
difference in glyphs, clusters, advances or offsets is a bug unless it is
listed here.

**Complete:** Latin, Cyrillic, Greek, Armenian, Georgian, Ethiopic, Hebrew,
Arabic, Syriac, Thai, Lao, Hangul with old jamo, Chinese and Japanese, and
other scripts that need no reordering. GSUB types 1 to 8, GPOS types 1 to 9,
feature variations, the `kern` table, automatic fractions, and mark placement
by glyph extents for fonts without GPOS.

**Partial:**

* N'Ko, Mongolian and other joining scripts of HarfBuzz's universal shaping
  engine join correctly, but a mark with no letter gets no dotted circle.
* Indic scripts, Khmer, Myanmar, Tibetan and the other scripts that need
  syllables reordered are **not shaped correctly yet**.
  `shaper::is_complete` tells whether a script is one of these.

**Missing:**

* Vertical text.
* Joining Arabic through presentation forms, for fonts such as GNU Unifont
  that have no Arabic in GSUB.
* AAT tables (`morx`, `kerx`) and `kern` cross-stream or state-table formats.

## Finding fonts

Choosing and finding system fonts is not part of this library.
