"""Generate src/text/unicode.bin and src/text/unicode_tables.goose.

Usage: python3 tools/generate_unicode.py UCD_DIR [--check]

UCD_DIR is the Unicode Character Database for VERSION, laid out as on
unicode.org (tests/fetch.py unpacks a pinned copy). With --check nothing is
written and the exit status says whether the checked-in files are current.
"""
from pathlib import Path
import struct
import sys

VERSION = "17.0.0"
COUNT = 0x110000
SHIFT = 7
OUT = Path(__file__).resolve().parent.parent/"src/text"

GC = "Lu Ll Lt Lm Lo Mn Mc Me Nd Nl No Pc Pd Ps Pe Pi Pf Po Sm Sc Sk So Zs Zl Zp Cc Cf Cs Co Cn".split()
BIDI = "L R AL AN EN ES ET CS NSM BN B S WS ON LRE RLE LRO RLO PDF LRI RLI FSI PDI".split()
GRAPHEME = "Other CR LF Control Extend ZWJ Regional_Indicator Prepend SpacingMark L V T LV LVT".split()
WORD = ("Other CR LF Newline Extend ZWJ Format Regional_Indicator Katakana Hebrew_Letter ALetter "
        "Single_Quote Double_Quote MidNumLet MidLetter MidNum Numeric ExtendNumLet WSegSpace").split()
SENTENCE = "Other CR LF Sep Extend Format Sp Lower Upper OLetter Numeric ATerm SContinue STerm Close".split()
LINE = ("XX AI AK AL AP AS B2 BA BB BK CB CJ CL CM CP CR EB EM EX GL H2 H3 HH HL HY ID IN IS JL JT JV "
        "LF NL NS NU OP PO PR QU RI SA SG SP SY VF VI WJ ZW ZWJ").split()
WIDTH = "N A H W F Na".split()
JOINING = "U L R D C T".split()
VERTICAL = "R U Tr Tu".split()
CONJUNCT = "None Linker Consonant Extend".split()
FLAGS = ("MIRRORED IGNORABLE PICTOGRAPHIC EMOJI EMOJI_PRESENTATION WHITE_SPACE HAS_CANONICAL HAS_COMPATIBLE "
         "COMPOSES HAS_CASE CASED CASE_IGNORABLE BRACKET_OPEN BRACKET_CLOSE HAS_EXTENSIONS").split()


class Ucd:
    def __init__(self, root):
        self.root = Path(root)
        readme = (self.root/"ReadMe.txt").read_text()
        if VERSION not in readme:
            raise SystemExit(f"{root} is not Unicode {VERSION}")
        self.aliases = {}
        for line in self.lines("PropertyValueAliases.txt"):
            f = self.fields(line)
            names = [f[2], f[1]] if f[0] == "ccc" else f[1:]
            for name in names:
                self.aliases[f[0], name] = f[1]

    def lines(self, name):
        return (self.root/name).read_text(encoding="utf-8").splitlines()

    @staticmethod
    def fields(line):
        return [f.strip() for f in line.split("#")[0].split(";")]

    def ranges(self, name):
        """(first, last, other fields), with the @missing defaults first."""
        missing, listed = [], []
        for line in self.lines(name):
            into = listed
            if line.startswith("# @missing:"):
                line, into = line[11:], missing
            f = self.fields(line)
            if len(f) < 2:
                continue
            first, _, last = f[0].partition("..")
            into.append((int(first, 16), int(last or first, 16), f[1:]))
        return missing+listed

    def values(self, name, prop, names):
        """One index into names for every code point."""
        out = [0]*COUNT
        index = {n: i for i, n in enumerate(names)}
        for first, last, f in self.ranges(name):
            value = f[0]
            if value not in index:
                value = self.aliases[prop, value]
            out[first:last+1] = [index[value]]*(last+1-first)
        return out

    def members(self, name, prop):
        out = bytearray(COUNT)
        for first, last, f in self.ranges(name):
            if f == [prop]:
                out[first:last+1] = b"\1"*(last+1-first)
        return out


def decompositions(ucd):
    """Canonical one-step pairs, full compatibility strings, compositions."""
    canonical, compatible = {}, {}
    for line in ucd.lines("UnicodeData.txt"):
        f = line.split(";")
        if not f[5]:
            continue
        parts = f[5].split()
        kind = compatible if parts[0][0] == "<" else canonical
        kind[int(f[0], 16)] = [int(p, 16) for p in parts if p[0] != "<"]

    def expand(cp):
        parts = compatible.get(cp) or canonical.get(cp)
        return [x for p in parts for x in expand(p)] if parts else [cp]

    full = {}
    for cp in sorted(set(canonical) | set(compatible)):
        value = expand(cp)
        plain = [cp]
        while plain[0] in canonical:
            plain[:1] = canonical[plain[0]]
        if value != plain:
            full[cp] = value
    excluded = ucd.members("DerivedNormalizationProps.txt", "Full_Composition_Exclusion")
    compose = sorted((d[0], d[1], cp) for cp, d in canonical.items() if len(d) == 2 and not excluded[cp])
    assert all(d[-1] not in canonical for d in canonical.values() if len(d) == 2)
    return canonical, full, compose


def case_maps(ucd):
    """cp -> [lower, upper, title, fold], each a full mapping."""
    maps = {}
    for line in ucd.lines("UnicodeData.txt"):
        f = line.split(";")
        cp = int(f[0], 16)
        upper, lower, title = (int(x, 16) if x else None for x in f[12:15])
        if upper or lower or title:
            up = [upper or cp]
            maps[cp] = [[lower or cp], up, [title] if title else up, [cp]]
    for line in ucd.lines("SpecialCasing.txt"):
        f = ucd.fields(line)
        if len(f) < 4 or (len(f) > 4 and f[4]):
            continue        # language and context rules are the caller's
        cp = int(f[0], 16)
        row = maps.setdefault(cp, [[cp], [cp], [cp], [cp]])
        for slot, text in zip((0, 2, 1), f[1:4]):
            row[slot] = [int(x, 16) for x in text.split()]
    for line in ucd.lines("CaseFolding.txt"):
        f = ucd.fields(line)
        if len(f) >= 3 and f[1] in "CF":
            cp = int(f[0], 16)
            maps.setdefault(cp, [[cp], [cp], [cp], [cp]])[3] = [int(x, 16) for x in f[2].split()]
    return {cp: row for cp, row in maps.items() if any(r != [cp] for r in row)}


def build(ucd):
    scripts = sorted({v for (p, _), v in ucd.aliases.items() if p == "sc"})
    for first in ("Zzzz", "Zyyy", "Zinh"):
        scripts.remove(first)
    scripts = ["Zzzz", "Zyyy", "Zinh"]+scripts
    canonical, full, compose = decompositions(ucd)
    cases = case_maps(ucd)
    seconds = {b for _, b, _ in compose}
    derived = "DerivedCoreProperties.txt"
    emoji = "emoji/emoji-data.txt"

    extensions = [()]
    extension = [0]*COUNT
    for first, last, f in ucd.ranges("ScriptExtensions.txt"):
        if f[0] == "<script>":
            continue
        row = tuple(sorted(scripts.index(ucd.aliases["sc", s]) for s in f[0].split()))
        if row not in extensions:
            extensions.append(row)
        extension[first:last+1] = [extensions.index(row)]*(last+1-first)
    assert len(extensions) < 256

    conjunct = [0]*COUNT
    for first, last, f in ucd.ranges(derived):
        if f[0] == "InCB":
            conjunct[first:last+1] = [CONJUNCT.index(f[1])]*(last+1-first)
    combining = [0]*COUNT
    for first, last, f in ucd.ranges("extracted/DerivedCombiningClass.txt"):
        if f[0].isdigit():
            combining[first:last+1] = [int(f[0])]*(last+1-first)
    brackets = {int(a, 16): (int(b, 16), kind) for a, b, kind in
                (ucd.fields(line) for line in ucd.lines("BidiBrackets.txt") if line[:1] not in ("#", ""))}
    mirrors = {int(a, 16): int(b, 16) for a, b in
               (ucd.fields(line) for line in ucd.lines("BidiMirroring.txt") if line[:1] not in ("#", ""))}
    # Every bracket is its pair's mirror image, so one table serves both.
    assert all(mirrors[a] == b for a, (b, _) in brackets.items())

    has = {
        "MIRRORED": ucd.members("extracted/DerivedBinaryProperties.txt", "Bidi_Mirrored"),
        "IGNORABLE": ucd.members(derived, "Default_Ignorable_Code_Point"),
        "PICTOGRAPHIC": ucd.members(emoji, "Extended_Pictographic"),
        "EMOJI": ucd.members(emoji, "Emoji"),
        "EMOJI_PRESENTATION": ucd.members(emoji, "Emoji_Presentation"),
        "WHITE_SPACE": ucd.members("PropList.txt", "White_Space"),
        "HAS_CANONICAL": canonical, "HAS_COMPATIBLE": full, "COMPOSES": seconds, "HAS_CASE": cases,
        "CASED": ucd.members(derived, "Cased"),
        "CASE_IGNORABLE": ucd.members(derived, "Case_Ignorable"),
        "BRACKET_OPEN": {a for a, (_, k) in brackets.items() if k == "o"},
        "BRACKET_CLOSE": {a for a, (_, k) in brackets.items() if k == "c"},
        "HAS_EXTENSIONS": {cp for cp in range(COUNT) if extension[cp]},
    }
    flags = [0]*COUNT
    for bit, name in enumerate(FLAGS):
        member = has[name]
        cps = (i for i, v in enumerate(member) if v) if isinstance(member, bytearray) else member
        for cp in cps:
            flags[cp] |= 1 << bit

    columns = [
        ucd.values("extracted/DerivedGeneralCategory.txt", "gc", GC),
        ucd.values("Scripts.txt", "sc", scripts),
        combining,
        ucd.values("extracted/DerivedBidiClass.txt", "bc", BIDI),
        ucd.values("auxiliary/GraphemeBreakProperty.txt", "GCB", GRAPHEME),
        ucd.values("auxiliary/WordBreakProperty.txt", "WB", WORD),
        ucd.values("auxiliary/SentenceBreakProperty.txt", "SB", SENTENCE),
        ucd.values("extracted/DerivedLineBreak.txt", "lb", LINE),
        ucd.values("extracted/DerivedEastAsianWidth.txt", "ea", WIDTH),
        ucd.values("extracted/DerivedJoiningType.txt", "jt", JOINING),
        ucd.values("VerticalOrientation.txt", "vo", VERTICAL),
        conjunct, extension, flags,
    ]
    records, ids = {}, []
    for row in zip(*columns):
        gc, sc, ccc, bc, gcb, wb, sb, lb, ea, jt, vo, incb, ext, flag = row
        packed = struct.pack("<12BH2x", gc, sc, ccc, bc, gcb, wb, sb, lb,
                             ea | jt << 4, vo | incb << 4, ext, 0, flag)
        ids.append(records.setdefault(packed, len(records)))
    blocks, index = {}, []
    size = 1 << SHIFT
    for start in range(0, COUNT, size):
        block = struct.pack(f"<{size}H", *ids[start:start+size])
        index.append(blocks.setdefault(block, len(blocks)))

    pool = []

    def place(values):
        for i in range(len(pool)-len(values)+1):
            if pool[i:i+len(values)] == values:
                return i << 8 | len(values)
        pool.extend(values)
        return len(pool)-len(values) << 8 | len(values)

    def triple(cp):
        d = canonical[cp]
        return [cp, d[0], d[1] if len(d) == 2 else 0]

    long_first = sorted(full, key=lambda cp: -len(full[cp]))
    spans = {cp: place(full[cp]) for cp in long_first}
    sections = {
        "INDEX": struct.pack(f"<{len(index)}H", *index),
        "BLOCKS": b"".join(blocks),
        "RECORDS": b"".join(records),
        "CANONICAL": words(x for cp in sorted(canonical) for x in triple(cp)),
        "COMPATIBLE": words(x for cp in sorted(full) for x in (cp, spans[cp])),
        "COMPOSE": words(x for row in compose for x in row),
        "MIRROR": words(x for cp in sorted(mirrors) for x in (cp, mirrors[cp])),
        "CASE": words(x for cp in sorted(cases) for x in [cp]+[place(r) for r in cases[cp]]),
        "POOL": words(pool),
        "TAGS": "".join(scripts).encode(),
        "EXTENSIONS": b"".join(struct.pack("32s", bytes([len(r), *r])) for r in extensions),
    }
    assert max(map(len, extensions)) < 32
    data = bytearray()
    consts = []
    for name, payload in sections.items():
        data.extend(bytes(-len(data) % 4))
        consts.append((name, len(data)))
        data.extend(payload)
    sizes = [("CANONICAL_COUNT", len(canonical)), ("COMPATIBLE_COUNT", len(full)), ("COMPOSE_COUNT", len(compose)),
             ("MIRROR_COUNT", len(mirrors)), ("CASE_COUNT", len(cases)), ("SCRIPT_COUNT", len(scripts))]
    return bytes(data), source(consts, sizes, scripts)


def words(values):
    values = list(values)
    return struct.pack(f"<{len(values)}I", *values)


def source(offsets, sizes, scripts):
    out = [f"// Generated by tools/generate_unicode.py from Unicode {VERSION}. Do not edit.",
           "// Copyright Unicode, Inc. See THIRD_PARTY.md and licenses/unicode.",
           "namespace ucd;", "",
           f'const VERSION: const u8[:] = "{VERSION}";',
           'const DATA: const u8[:] = embed_file("unicode.bin");', "",
           "// Sections of DATA."]
    out += [f"const AT_{n}: i64 = {v};" for n, v in offsets]
    out += [f"const {n}: i64 = {v};" for n, v in sizes]
    groups = [("General_Category", "GC", GC), ("Bidi_Class", "BC", BIDI), ("Grapheme_Cluster_Break", "GB", GRAPHEME),
              ("Word_Break", "WB", WORD), ("Sentence_Break", "SB", SENTENCE), ("Line_Break", "LB", LINE),
              ("East_Asian_Width", "EA", WIDTH), ("Joining_Type", "JT", JOINING),
              ("Vertical_Orientation", "VO", VERTICAL), ("Indic_Conjunct_Break", "CB", CONJUNCT)]
    for title, prefix, names in groups:
        out += ["", f"// {title}"]+[f"const {prefix}_{n.upper()}: i64 = {i};" for i, n in enumerate(names)]
    out += ["", "// Record flags"]+[f"const {n}: i64 = {1 << i};" for i, n in enumerate(FLAGS)]
    out += ["", "// Script, by ISO 15924 code"]+[f"const SC_{n.upper()}: i64 = {i};" for i, n in enumerate(scripts)]
    return "\n".join(out)+"\n"


def main():
    args = [a for a in sys.argv[1:] if a != "--check"]
    if len(args) != 1:
        raise SystemExit(__doc__)
    data, text = build(Ucd(args[0]))
    files = {OUT/"unicode.bin": data, OUT/"unicode_tables.goose": text.encode()}
    if "--check" in sys.argv:
        stale = [p.name for p, b in files.items() if not p.is_file() or p.read_bytes() != b]
        if stale:
            raise SystemExit(f"stale: {', '.join(stale)}")
        return
    for path, body in files.items():
        path.write_bytes(body)
    print(f"{len(data)} bytes")


if __name__ == "__main__":
    main()
