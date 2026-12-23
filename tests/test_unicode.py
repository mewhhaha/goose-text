"""Check src/text against every case in the official Unicode test files."""
import bz2
import importlib.util
import random
import sys

import fetch
import probe

UCD = fetch.unicode_data()
GRAPHEMES, WORDS, SENTENCES, LINES, BIDI, BIDI_CLASSES, NORMALIZE, CASE, UTF8, UTF16, PROPERTIES = range(11)
program = probe.build("unicode_probe")
checks = probe.Checks()

spec = importlib.util.spec_from_file_location("generate", probe.ROOT/"tools/generate_unicode.py")
generate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generate)


def lines(name):
    path = UCD/name
    text = bz2.decompress(path.read_bytes()).decode() if path.suffix == ".bz2" else path.read_text(encoding="utf-8")
    return [line for line in (raw.split("#")[0].strip() for raw in text.splitlines()) if line]


def cps(text):
    return [int(x, 16) for x in text.split()]


def breaks():
    for op, name in enumerate(("Grapheme", "Word", "Sentence", "Line")):
        cases = []
        for line in lines(f"auxiliary/{name}BreakTest.txt"):
            tokens = line.split()
            cases.append((line, [int(t == "÷") for t in tokens[::2]], [int(t, 16) for t in tokens[1::2]]))
        replies = probe.run(program, [(op, 0, text) for _, _, text in cases])
        checks.equal(f"{name}BreakTest", [(line, want, [int(b > 0) for b in got])
                                          for (line, want, _), got in zip(cases, replies)])


def bidi():
    cases = []
    for line in lines("BidiCharacterTest.txt"):
        text, base, level, levels, order = line.split(";")
        cases.append((line, int(level), levels.split(), [int(x) for x in order.split()], cps(text),
                      -1 if base == "2" else int(base)))
    replies = probe.run(program, [(BIDI, c[5], c[4]) for c in cases])
    checks.equal("BidiCharacterTest", [compare(*c[:4], got) for c, got in zip(cases, replies)])

    cases, levels, order = [], [], []
    for line in (UCD/"BidiTest.txt").read_text().splitlines():
        if line.startswith("@Levels:"):
            levels = line[8:].split()
        elif line.startswith("@Reorder:"):
            order = [int(x) for x in line[9:].split()]
        elif line and line[0] not in "@#":
            kinds, bits = line.split(";")
            for bit, base in ((1, -1), (2, 0), (4, 1)):
                if int(bits, 16) & bit:
                    cases.append((f"{line} base {base}", None, levels, order,
                                  [generate.BIDI.index(k) for k in kinds.split()], base))
    replies = probe.run(program, [(BIDI_CLASSES, c[5], c[4]) for c in cases])
    checks.equal("BidiTest", [compare(*c[:4], got) for c, got in zip(cases, replies)])


def compare(line, level, levels, order, got):
    n = len(levels)
    mine = ["x" if want == "x" else str(v) for want, v in zip(levels, got[1:n+1])]
    kept = [i for i in got[n+1:] if levels[i] != "x"]
    return line, (level, levels, order), (None if level is None else got[0], mine, kept)


def normalization():
    cases, part = [], None
    listed = set()
    for line in lines("NormalizationTest.txt.bz2"):
        if line[0] == "@":
            part = line
            continue
        c = [cps(f) for f in line.split(";")[:5]]
        if part.startswith("@Part1"):
            listed.add(c[0][0])
        nfd, nfc, nfkd, nfkc = c[2], c[1], c[4], c[3]
        for i, text in enumerate(c):
            for form, want in enumerate((nfd, nfc, nfkd, nfkc) if i < 3 else (nfkd, nfkc, nfkd, nfkc)):
                cases.append((f"{line} column {i+1} form {form}", want, (NORMALIZE, form, text)))
    replies = probe.run(program, [c[2] for c in cases])
    checks.equal("NormalizationTest", [(c[0], c[1], got) for c, got in zip(cases, replies)])
    # NUL keeps marks apart, so that nothing here can move or combine.
    rest = [x for cp in range(1, 0x110000) if cp not in listed and not 0xD800 <= cp < 0xE000 for x in (0, cp)]
    replies = probe.run(program, [(NORMALIZE, form, rest) for form in range(4)])
    checks.equal("characters that never change", [
        (len(reply), rest, reply) for reply in replies])
    marks = [0x61]+[random.Random(1).choice([0x301, 0x323, 0x345, 0x334]) for _ in range(5000)]
    order = {0x334: 1, 0x323: 220, 0x301: 230, 0x345: 240}
    checks.equal("long mark run", [("marks", [0x61]+sorted(marks[1:], key=order.get),
                                    probe.run(program, [(NORMALIZE, 0, marks)])[0])])


def properties():
    """Look every character up and compare with the source files directly."""
    data = generate.Ucd(UCD)
    got = probe.run(program, [(PROPERTIES, 0, list(range(0x110000)))])[0]
    scripts = [data.aliases["sc", n] for n in ("Zzzz", "Zyyy", "Zinh")]
    scripts += sorted({v for (p, _), v in data.aliases.items() if p == "sc"}-set(scripts))
    for column, title, args in (
            (0, "General_Category", ("extracted/DerivedGeneralCategory.txt", "gc", generate.GC)),
            (1, "Script", ("Scripts.txt", "sc", scripts)),
            (3, "Bidi_Class", ("extracted/DerivedBidiClass.txt", "bc", generate.BIDI)),
            (4, "Grapheme_Cluster_Break", ("auxiliary/GraphemeBreakProperty.txt", "GCB", generate.GRAPHEME)),
            (5, "Word_Break", ("auxiliary/WordBreakProperty.txt", "WB", generate.WORD)),
            (6, "Sentence_Break", ("auxiliary/SentenceBreakProperty.txt", "SB", generate.SENTENCE)),
            (7, "Line_Break", ("LineBreak.txt", "lb", generate.LINE)),
            (8, "East_Asian_Width", ("EastAsianWidth.txt", "ea", generate.WIDTH)),
            (9, "Joining_Type", ("extracted/DerivedJoiningType.txt", "jt", generate.JOINING)),
            (10, "Vertical_Orientation", ("VerticalOrientation.txt", "vo", generate.VERTICAL))):
        want = data.values(*args)
        have = got[column::14]
        if title in ("Line_Break", "East_Asian_Width"):
            # These two files describe the defaults of unassigned blocks in prose.
            want = [w or h for w, h in zip(want, have)]
        checks.equal(title, [(hex(cp), w, h) for cp, (w, h) in enumerate(zip(want, have))])
    combining = [0]*0x110000
    for line in (UCD/"UnicodeData.txt").read_text().splitlines():
        f = line.split(";")
        combining[int(f[0], 16)] = int(f[3])
    checks.equal("Canonical_Combining_Class", [(hex(cp), w, h) for cp, (w, h) in enumerate(zip(combining, got[2::14]))])
    mirrored = {int(a, 16): int(b, 16) for a, b in (line.split(";") for line in lines("BidiMirroring.txt"))}
    checks.equal("BidiMirroring", [(hex(cp), mirrored.get(cp, cp), h) for cp, h in enumerate(got[13::14])])


def case():
    # CPython follows the same tables, but may have an older Unicode version.
    text = "ΑΣ ΑΣΑ Σ ΟΔΥΣΣΕΎΣ. ǅ ŉ ﬃ straße ὈΔΥΣΣΕΎΣ'Σ İ"
    want = [text.lower(), text.upper(), None, text.casefold()]
    cases = [(f"kind {k}", [ord(c) for c in w], (CASE, k, [ord(c) for c in text])) for k, w in enumerate(want) if w]
    for ch in map(chr, range(0x10000)):
        if ch.isalpha() and not 0xD800 <= ord(ch) < 0xE000:
            for kind, w in enumerate((ch.lower(), ch.upper(), ch.title(), ch.casefold())):
                if w != ch:
                    cases.append((f"{ch!r} kind {kind}", [ord(c) for c in w], (CASE, kind, [ord(ch)])))
    replies = probe.run(program, [c[2] for c in cases])
    checks.equal("case mapping", [(c[0], c[1], got) for c, got in zip(cases, replies)])


def encodings():
    rng = random.Random(7)
    samples = [bytes([a, b]) for a in range(256) for b in range(256)]
    edge = [0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC2, 0xE0, 0xED, 0xEF, 0xF0, 0xF4, 0xF5]
    samples += [bytes(rng.choices(edge, k=rng.randrange(1, 9))) for _ in range(20000)]
    want = []
    for s in samples:
        text = s.decode("utf-8", "replace")
        want.append(([ord(c) for c in text], list(text.encode())))
    got = probe.run(program, [(UTF8, 0, list(s)) for s in samples])
    checks.equal("UTF-8", [(s.hex(), w, (g[:len(w[0])], g[2*len(w[0]):])) for s, w, g in zip(samples, want, got)])
    units = [[rng.choice([0x41, 0xD7FF, 0xD800, 0xDBFF, 0xDC00, 0xDFFF, 0xE000, 0xFFFF]) for _ in range(6)]
             for _ in range(5000)]
    cases = []
    for u, g in zip(units, probe.run(program, [(UTF16, 0, u) for u in units])):
        text = b"".join(x.to_bytes(2, "little") for x in u).decode("utf-16-le", "replace")
        w = [ord(c) for c in text]
        cases.append((u, w, g[:len(w)]))
    checks.equal("UTF-16", cases)


def tables():
    sys.argv[1:] = [str(UCD), "--check"]
    generate.main()
    print("ok   checked-in tables are current")


if __name__ == "__main__":
    probe.parallel(checks, tables, breaks, bidi, normalization, properties, case, encodings)
