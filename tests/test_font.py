"""Compare metrics, outlines and shaping with HarfBuzz on pinned fonts."""
import importlib.metadata
import random
import unicodedata

import uharfbuzz as hb

import fetch
from probe import Checks, build, parallel, run, scripts_by_name, words

HARFBUZZ = "0.57.0"     # uharfbuzz release, which carries HarfBuzz 15.0.0
if importlib.metadata.version("uharfbuzz") != HARFBUZZ:
    raise SystemExit(f"install uharfbuzz=={HARFBUZZ}")

PROGRAM = build("font_probe")
fetch.fonts()
checks = Checks()


def tag(text):
    return int.from_bytes(text.ljust(4).encode(), "big")


class Font:
    def __init__(self, package, name, index=0, **design):
        self.path = fetch.font(package, name)
        self.index = index
        self.title = name+(f"#{index}" if index else "")+("".join(f" {k}={v}" for k, v in design.items()))
        self.design = design
        self.face = hb.Face(hb.Blob.from_file_path(str(self.path)), index)
        self.font = hb.Font(self.face)
        if design:
            self.font.set_variations(design)

    def ask(self, requests):
        settings = [x for k, v in self.design.items() for x in (tag(k), int(v*65536))]
        body = self.path.read_bytes()
        prefix = words([self.index, len(body)])+body+bytes(-len(body) % 4)
        return run(PROGRAM, [(0, 0, settings)]+requests, prefix)[1:]


def signed(v):
    return v-(1 << 32) if v >> 31 else v


FONTS = [
    ("inter", "InterVariable.ttf", {}),
    ("inter", "InterVariable.ttf", {"wght": 637.5, "opsz": 21}),
    ("cantarell", "Cantarell-VF.otf", {}),
    ("cantarell", "Cantarell-VF.otf", {"wght": 712}),
    ("dejavu", "DejaVuSans.ttf", {}),
    ("garamond", "EBGaramond12-Regular.otf", {}),
    ("amiri", "Amiri-Regular.ttf", {}),
    ("ezra", "SILEOT.ttf", {}),
    ("garuda", "Garuda.otf", {}),
    ("liberation", "LiberationSans-Regular.ttf", {}),
    ("noto", "NotoNastaliqUrdu-Regular.ttf", {}),
]


def cjk(name="NotoSansCJK-Regular.ttc", index=1):
    return Font("cjk", name, index)


def glyphs_of(font, limit):
    count = font.face.glyph_count
    return list(range(count)) if count <= limit else sorted(random.Random(1).sample(range(count), limit))


def characters(font):
    f = font()
    points = sorted(f.face.unicodes)
    points += [p+1 for p in points]+[0x10FFFF, 0]
    reply, = f.ask([(1, 0, points)])
    checks.equal(f"characters, {f.title}", [(hex(p), f.font.get_nominal_glyph(p) or 0, g) for p, g in zip(points, reply)])
    pairs = [(p, s) for s in f.face.variation_selectors for p in f.face.variation_unicodes(s)] \
        if hasattr(f.face, "variation_selectors") else []
    if pairs:
        reply, = f.ask([(5, 0, [x for p in pairs for x in p])])
        checks.equal(f"variation sequences, {f.title}",
                     [(p, f.font.get_variation_glyph(*p) or 0, g) for p, g in zip(pairs, reply)])


def metrics(font):
    f = font()
    glyphs = glyphs_of(f, 20000)
    reply, line = f.ask([(2, 0, glyphs), (4, 0, [])])
    checks.equal(f"advances, {f.title}", [(g, f.font.get_glyph_h_advance(g), signed(a)) for g, a in zip(glyphs, reply)])
    extents = f.font.get_font_extents("ltr")
    checks.equal(f"line metrics, {f.title}",
                 [("line", [extents.ascender, -extents.descender, extents.line_gap, f.face.upem],
                   [signed(v) for v in line[:3]]+[line[8]])])


def simplify(path):
    """Drop last sides that closing implies, and contours of one point."""
    out, start = [], 0
    for s in path:
        if s[0] == 0:
            start = len(out)
        if s[0] == 4:
            while out[-1][0] == 1 and out[-1][1:] == out[start][1:]:
                out.pop()
            if len(out) == start+1:
                out.pop()
                continue
        out.append(s)
    path[:] = out


def outlines(font):
    f = font()
    glyphs = glyphs_of(f, 3000)
    reply, = f.ask([(3, 0, glyphs)])
    ends, body = reply[:len(glyphs)], [signed(v) for v in reply[len(glyphs):]]
    segments = [body[i:i+7] for i in range(0, len(body), 7)]
    drawn = []
    draw = hb.DrawFuncs()
    draw.set_move_to_func(lambda x, y, d: drawn.append((0, x, y)))
    draw.set_line_to_func(lambda x, y, d: drawn.append((1, x, y)))
    draw.set_quadratic_to_func(lambda a, b, x, y, d: drawn.append((2, a, b, x, y)))
    draw.set_cubic_to_func(lambda a, b, c, e, x, y, d: drawn.append((3, a, b, c, e, x, y)))
    draw.set_close_path_func(lambda d: drawn.append((4,)))
    points = {0: (5, 6), 1: (5, 6), 2: (1, 2, 5, 6), 3: (1, 2, 3, 4, 5, 6), 4: ()}
    cases, at = [], 0
    for g, end in zip(glyphs, ends):
        drawn.clear()
        f.font.draw_glyph(g, draw, None)
        simplify(drawn)
        actual = [(s[0], *(s[i]/64 for i in points[s[0]])) for s in segments[at:signed(end)]] if signed(end) >= 0 else None
        at = max(at, signed(end))
        simplify(actual or [])
        same = actual is not None and len(actual) == len(drawn) and all(
            a[0] == d[0] and all(abs(x-y) <= 0.04 for x, y in zip(a[1:], d[1:])) for a, d in zip(actual, drawn))
        cases.append((f"glyph {g}", list(drawn), list(drawn) if same else actual))
    checks.equal(f"outlines, {f.title}", cases)


# Text in the scripts the shaper is complete for. Each line is also cut,
# joined and scattered with marks below.
TEXTS = {
    "Latn": ["Hello, world! AVAST Toffee office affluent fjord", "To 1/2 or 13/24, 3x5 -> => !=", "Ça va? naïve façade Å Å ậ ậ",
             "q̣̇ x̂̃ e\u0301\u0323 e\u0323\u0301 a\u034f\u0301", "soft\u00adhyphen zero\u200bwidth no\u200cjoin f\u200df f\u200cf",
             "Straße ĳ ǆ ŉ ﬁ ﬂ", "a\u2003b\u2009c\u202fd\u3000e\u2007f\u2008g\u2011h", "ᵃ ʰ ː ˈ"],
    "Cyrl": ["Привет, мир! ёлка й й Ґ ї", "Ѫ ҃а҃ б҇"],
    "Grek": ["Γειά σου Κόσμε ΐ ΰ ᾳ ὦ", "ά έ ᾧ ᾧ"],
    "Arab": ["السلام عليكم ورحمة الله وبركاته", "لا إله إلا الله محمد رسول الله", "بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ",
             "پاکستان میں اردو بولی جاتی ہے", "می‌خواهم ب‍ ‍ب ه‍", "١٢٣ (نص) [abc] «ق»", "كُلُّ نَفْسٍ ذَائِقَةُ", "يُؤْمِنُونَ أُو۟لَٰٓئِكَ ٱلصَّلَوٰةَ"],
    "Hebr": ["שלום עולם", "בְּרֵאשִׁית בָּרָא אֱלֹהִים אֵת הַשָּׁמַיִם", "יְרוּשָׁלִַם וַיֹּאמֶר", "שׁ שׂ וֹ וּ כֿ (א) ״צה״ל״", "הָאָֽרֶץ׃ לָמָ֥ה"],
    "Thai": ["สวัสดีชาวโลก", "น้ำ ทำ ก่ำ กำ้ ปู่ ผู้ใหญ่", "ภาษาไทยเป็นภาษาที่", "ที่นี่ ฎุ ฐุ ญู"],
    "Laoo": ["ສະບາຍດີ ນ້ຳ ຄຳ", "ພາສາລາວ ເປັນ"],
    "Syrc": ["ܫܠܡܐ ܥܠܡܐ", "ܐܒܘܢ ܕܒܫܡܝܐ ܢܬܩܕܫ ܫܡܟ", "ܕܐ ܪܐ ܒܐ ܐܐ ܬܐ"],
    "Nkoo": ["ߒߞߏ ߞߊ߲ߜߍ", "ߛߓߍߛߎ߲"],
    "Mong": ["ᠮᠣᠩᠭᠣᠯ ᠪᠢᠴᠢᠭ", "ᠠ᠋ᠨ ᠬ᠎ᠠ"],
    "Hang": ["안녕하세요 세계", "한국어 각 까", "한 가ᇫ 까ᇰ 각", "ᄒᆞᆫ글 ᄀᆞ"],
    "Hani": ["你好，世界！「漢字」", "葛󠄀 葛󠄁 逢︀ 社︀"],
    "Kana": ["こんにちは世界カタカナ", "が が パ パ ーー"],
    "Armn": ["Բարեւ աշխարհ և ﬓ"],
    "Geor": ["გამარჯობა მსოფლიო"],
    "Ethi": ["ሰላም ዓለም"],
    "Zyyy": ["12:30 + 4 = ½ ⁄ 1⁄2 23⁄456", "👩‍👩‍👧 🇸🇪🇫🇮 👍🏽 ☺️"],
}
RTL = {"Arab", "Hebr", "Syrc", "Nkoo", "Adlm", "Thaa", "Mand"}
SHAPED = [
    (("inter", "InterVariable.ttf", 0, {}), "Latn Cyrl Grek Zyyy", ["ss01", "frac", "-calt", "-kern", "zero", "tnum"]),
    (("inter", "InterVariable.ttf", 0, {"wght": 812, "opsz": 30}), "Latn Cyrl", []),
    (("cantarell", "Cantarell-VF.otf", 0, {"wght": 300}), "Latn Cyrl", []),
    (("dejavu", "DejaVuSans.ttf", 0, {}), "Latn Cyrl Grek Arab Hebr Nkoo Laoo Armn Geor Zyyy", ["-liga", "dlig"]),
    (("garamond", "EBGaramond12-Regular.otf", 0, {}), "Latn Cyrl Grek", ["smcp", "swsh=2", "onum", "hist", "dlig"]),
    (("liberation", "LiberationSans-Regular.ttf", 0, {}), "Latn Cyrl Grek Hebr", ["-kern"]),
    (("amiri", "Amiri-Regular.ttf", 0, {}), "Arab Latn", ["ss01", "-rlig"]),
    (("noto", "NotoSansArabic-Regular.ttf", 0, {}), "Arab", []),
    (("noto", "NotoNaskhArabic-Regular.ttf", 0, {}), "Arab", []),
    (("noto", "NotoNastaliqUrdu-Regular.ttf", 0, {}), "Arab", []),
    (("noto", "NotoSans-Regular.ttf", 0, {}), "Latn Cyrl Grek", []),
    (("ezra", "SILEOT.ttf", 0, {}), "Hebr", []),
    (("freefont", "FreeMono.ttf", 0, {}), "Latn Cyrl Grek Hebr Arab Armn Geor Ethi Zyyy", ["dlig"]),
    (("noto", "NotoSansSymbols-Regular.ttf", 0, {}), "Latn Zyyy", []),      # no GPOS
    (("noto", "NotoSansHebrew-Regular.ttf", 0, {}), "Hebr", []),
    (("garuda", "Garuda.otf", 0, {}), "Thai Latn", []),
    (("noto", "NotoSansThai-Regular.ttf", 0, {}), "Thai", []),
    (("noto", "NotoSansLao-Regular.ttf", 0, {}), "Laoo", []),
    (("noto", "NotoSansSyriac-Regular.ttf", 0, {}), "Syrc", []),
    (("noto", "NotoSansNKo-Regular.ttf", 0, {}), "Nkoo", []),
    (("noto", "NotoSansMongolian-Regular.ttf", 0, {}), "Mong", []),
    (("noto", "NotoSansArmenian-Regular.ttf", 0, {}), "Armn", []),
    (("noto", "NotoSansGeorgian-Regular.ttf", 0, {}), "Geor", []),
    (("noto", "NotoSansEthiopic-Regular.ttf", 0, {}), "Ethi", []),
    (("cjk", "NotoSansCJK-Regular.ttc", 1, {}), "Hang Hani Kana Latn", ["halt", "-kern"]),
]


def scatter(lines, seed, count):
    """Random strings made from the characters and pieces of real ones."""
    rng = random.Random(seed)
    letters = [c for line in lines for c in line]
    marks = [c for c in letters if unicodedata.combining(c)] or ["\u0301"]
    for _ in range(count):
        out = []
        for _ in range(rng.randint(1, 10)):
            pick = rng.random()
            if pick < 0.4:
                line = rng.choice(lines)
                at = rng.randrange(len(line))
                out += line[at:at+rng.randint(1, 5)]
            elif pick < 0.85:
                out.append(rng.choice(letters))
            else:
                out += rng.choices(marks, k=rng.randint(1, 3))
        yield "".join(out)


def shaping(spec, scripts, features):
    package, name, index, design = spec
    f = Font(package, name, index, **design)
    numbers = scripts_by_name()
    for script in scripts.split():
        lines = TEXTS[script]+[w for line in TEXTS[script] for w in line.split()]
        texts = [(t, "") for t in lines+list(scatter(TEXTS[script], script, 1500))]
        texts += [(t, x) for x in features for t in lines+list(scatter(TEXTS[script], script+x, 100))]
        languages = {"Latn": ["", "TRK ", "ROM "], "Arab": ["", "URD "], "Cyrl": ["", "SRB "]}.get(script, [""])
        requests, wanted = [], []
        # Neighbors with the same settings share a plan, and so what it has
        # learned. The first few of each kind get a new one.
        runs = [(i % len(languages) if i > 20 else 0, x, i, t) for i, (t, x) in enumerate(texts)]
        runs = [(languages[k], x, t) for k, x, _, t in runs[:20]+sorted(runs[20:])]
        texts = [(t, x) for _, x, t in runs]
        for language, x, t in runs:
            values, options = [], {}
            if x:
                key, _, value = x.lstrip("-").partition("=")
                value = 0 if x[0] == "-" else int(value or 1)
                values, options = [tag(key), value], {key: value}
            requests.append((6, numbers[script], [int(script in RTL), tag(language) if language else 0, len(values)//2, *values, *map(ord, t)]))
            buffer = hb.Buffer()
            buffer.add_codepoints([ord(c) for c in t])
            buffer.script = script
            buffer.direction = "rtl" if script in RTL else "ltr"
            if language:
                buffer.language = "x-hbot"+language.strip().lower()
            hb.shape(f.font, buffer, options)
            wanted.append([(i.codepoint, i.cluster, p.x_advance, p.x_offset, p.y_offset)
                           for i, p in zip(buffer.glyph_infos, buffer.glyph_positions)])
        # HarfBuzz marks a stray mark in these scripts with a dotted circle, and
        # SPEC.md lists that as missing here.
        circle = f.font.get_nominal_glyph(0x25CC) if script in {"Nkoo", "Mong"} else None
        cases = []
        for (t, x), want, reply in zip(texts, wanted, f.ask(requests)):
            got = [tuple(map(signed, reply[i:i+5])) for i in range(0, len(reply), 5)]
            if circle and "\u25cc" not in t and any(g[0] == circle for g in want):
                continue
            cases.append((f"{ascii(t)} {x}", want, got))
        checks.equal(f"shaping {script}, {f.title}", cases)


PERF = fetch.harfbuzz()/"perf"
READ = [        # HarfBuzz's own benchmark texts, for what no short line has
    (("inter", "InterVariable.ttf", 0, {"wght": 700}), "en-words"),
    (("inter", "InterVariable.ttf", 0, {}), "en-thelittleprince"),
    (("harfbuzz", "Roboto-Regular.ttf", 0, {}), "react-dom"),
    (("harfbuzz", "Amiri-Regular.ttf", 0, {}), "fa-thelittleprince"),
    (("harfbuzz", "NotoNastaliqUrdu-Regular.ttf", 0, {}), "fa-words"),
    (("harfbuzz", "Gulzar-Regular.ttf", 0, {}), "fa-thelittleprince"),
    (("harfbuzz", "Gulzar-Regular.ttf", 0, {}), "fa-words"),
    (("cjk", "NotoSansCJK-Regular.ttc", 0, {}), "ja-runs"),
]


def reading(spec, name):
    package, file, index, design = spec
    f = Font(package, file, index, **design)
    numbers = scripts_by_name()
    lines = list(dict.fromkeys((PERF/f"texts/{name}.txt").read_text(encoding="utf-8").split("\n")))
    if len(lines) > 1500:
        lines = random.Random(name).sample(lines, 1500)
    requests, wanted = [], []
    for t in lines:
        buffer = hb.Buffer()
        buffer.add_codepoints([ord(c) for c in t])
        buffer.guess_segment_properties()
        script = buffer.script or "Zzzz"
        requests.append((6, numbers[script], [int(buffer.direction == "rtl"), 0, 0, *map(ord, t)]))
        hb.shape(f.font, buffer)
        wanted.append([(i.codepoint, i.cluster, p.x_advance, p.x_offset, p.y_offset)
                       for i, p in zip(buffer.glyph_infos or [], buffer.glyph_positions or [])])
    cases = [(ascii(t), want, [tuple(map(signed, reply[i:i+5])) for i in range(0, len(reply), 5)])
             for t, want, reply in zip(lines, wanted, f.ask(requests))]
    checks.equal(f"reading {name}, {f.title}", cases)


def pinned():
    for package, name, design in FONTS:
        yield lambda p=package, n=name, d=design: Font(p, n, **d)
    yield cjk


parts = [lambda s=s: reading(*s) for s in READ]+[lambda s=s: shaping(*s) for s in SHAPED]
for make in pinned():
    parts += [lambda m=make: (characters(m), metrics(m)), lambda m=make: outlines(m)]
parallel(checks, *parts)
