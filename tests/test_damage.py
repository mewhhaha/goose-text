"""Damaged fonts must fail cleanly: no trap, no runaway loop."""
import random
import subprocess

import fetch
from probe import Checks, build, parallel, scripts_by_name, words

PROGRAM = build("font_probe")
fetch.fonts()
FONTS = [("cantarell", "Cantarell-VF.otf"), ("garuda", "Garuda.otf"), ("ezra", "SILEOT.ttf"), ("noto", "NotoSansNKo-Regular.ttf"),
         ("noto", "NotoSansSyriac-Regular.ttf"), ("noto", "NotoNastaliqUrdu-Regular.ttf"), ("garamond", "EBGaramond08-Regular.otf"),
         ("noto", "NotoSansThai-Regular.ttf")]
ROUNDS = 1000
SECONDS = 10
SCRIPTS = scripts_by_name()
checks = Checks()


def ask(op, arg, values):
    return words([op, arg, len(values)])+words(values)


def text(script, rtl, chars):
    return ask(6, SCRIPTS[script], [rtl, 0, 0, *map(ord, chars)])


def requests(glyphs):
    return b"".join([
        ask(0, 0, [int.from_bytes(b"wght", "big"), 650*65536]), ask(1, 0, list(range(0x20, 0x700, 7))),
        ask(2, 0, list(range(glyphs))), ask(3, 0, list(range(0, glyphs, 3))), ask(4, 0, []),
        text("Latn", 0, "office affluent To A\u0301\u0323 1/2"), text("Arab", 1, "\u0627\u0644\u0633\u0644\u0627\u0645\u064e \u0644\u0627 \u0645\u062d\u0645\u062f"),
        text("Hebr", 1, "\u05d1\u05b0\u05bc\u05e8\u05b5\u05d0\u05e9\u05b4\u05c1\u05d9\u05ea"), text("Thai", 0, "\u0e19\u0e49\u0e33 \u0e1b\u0e39\u0e48"),
    ])


def directory(body):
    """The tag, offset and size of each table."""
    count = int.from_bytes(body[4:6], "big")
    return [(body[i:i+4], int.from_bytes(body[i+8:i+12], "big"), int.from_bytes(body[i+12:i+16], "big")) for i in range(12, 12+16*count, 16)]


def status_of(font, asks):
    data = words([0, len(font)])+font+bytes(-len(font) % 4)+asks
    try:
        return subprocess.run([PROGRAM], input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=SECONDS).returncode
    except subprocess.TimeoutExpired:
        return "timeout"


def damage(package, name):
    body = fetch.font(package, name).read_bytes()
    tables = directory(body)
    glyphs = next(int.from_bytes(body[at+4:at+6], "big") for tag, at, _ in tables if tag == b"maxp")
    asks = requests(min(glyphs, 1200))
    rng = random.Random(name)
    cases, opened = [], 0
    for turn in range(ROUNDS):
        broken = bytearray(body)
        tag, at, size = rng.choice(tables)
        for _ in range(rng.choice([1, 4, 30])):
            place = at+min(size-1, int(size*rng.random()**rng.choice([1, 4]))) if size else 0
            broken[place] = rng.choice([0, 1, 0x7F, 0x80, 0xFF, rng.randrange(256)])
        if turn % 10 == 0:
            del broken[rng.randrange(len(broken)):]
        status = status_of(broken, asks)
        opened += status == 0
        cases.append((f"round {turn}, table {tag.decode()}", True, status in (0, 3) or status))
    checks.equal(f"damaged {name}, {opened} still opened", cases)


# Fonts written to break one limit each, which random damage does not find.

def u16(*values):
    return b"".join(v.to_bytes(2, "big") for v in values)


def with_table(body, tag, data):
    """The font with one table replaced or added."""
    tables = {t: body[at:at+size] for t, at, size in directory(body)}
    tables[tag] = data
    at = 12+16*len(tables)
    head, rest = body[:4]+u16(len(tables), 0, 0, 0), b""
    for t, d in sorted(tables.items()):
        head += t+bytes(4)+(at+len(rest)).to_bytes(4, "big")+len(d).to_bytes(4, "big")
        rest += d+bytes(-len(d) % 4)
    return head+rest


def cff(top):
    def index(item):
        return u16(1)+b"\x04"+(1).to_bytes(4, "big")+(1+len(item)).to_bytes(4, "big")+item
    start = b"\x01\x00\x04\x01"+index(b"x")
    size = len(start)+len(index(top+bytes(6)))
    chars = b"\x1d"+(size+4).to_bytes(4, "big")+b"\x11"
    return start+index(top+chars)+u16(0, 0)+index(b"\x0e")


def gsub(kind, subtable, lookups, copies=1, feature=b"ccmp"):
    """The same lookup many times over, as a feature of every script."""
    scripts = u16(1)+b"DFLT"+u16(8, 4, 0, 0, 0xFFFF, 1, 0)
    features = u16(1)+feature+u16(8, 0, lookups, *range(lookups))
    table = u16(kind, 0, copies, *[6+2*copies]*copies)+subtable
    start = 2+2*lookups
    return u16(1, 0, 10, 10+len(scripts), 10+len(scripts)+len(features))+scripts+features+u16(lookups, *[start]*lookups)+table


def hostile():
    plain = fetch.font("noto", "NotoSansThai-Regular.ttf").read_bytes()
    charstrings = fetch.font("garuda", "Garuda.otf").read_bytes()
    letter = 1
    thai = plain
    # A character map that sends every ASCII character to one glyph.
    plain = with_table(plain, b"cmap", u16(0, 1, 3, 10, 0, 12, 13, 0, 0, 28, 0, 0, 0, 1, 0, 0x20, 0, 0x7E, 0, letter))
    huge = b"\x1e\x9b\x18\xff"                   # the real number 9E18
    small = b"\x8b"
    first = u16(1, 1, letter)
    copies = u16(1, 8+6002, 1, 8, 3000, *[letter]*3000)+first
    rules = 30000
    ligatures = u16(1, 8, 1, 14)+first+u16(rules, *[2+2*rules]*rules, letter, 2, letter+1)
    # Class rules with as many different branches as fit, none of which match.
    many = 3500
    classes = u16(2, 1, letter, letter, 1)
    chains = b"".join(u16(0, 5, 1, 1, 1, 2+k, 0, 0) for k in range(many))
    chained = u16(2, 16, 22, 22, 22, 2, 0, 32)+first+classes+u16(many, *[2+2*many+16*k for k in range(many)])+chains
    # Long class rules that only fail at their last glyph, so that a search of
    # their tree goes down every branch.
    long = [u16(1+k, *[1]*k, 1, 64-k, *[1]*(63-k), 2, 0) for k in range(63)]
    long += [u16(64-k, *[1]*(63-k), 2, 1+c, *[1]*c, k, *[1]*k, 0) for c in range(1, 12) for k in range(0, 64, 3)]
    places = [2+2*len(long)+sum(map(len, long[:k])) for k in range(len(long))]
    deep = u16(2, 16, 22, 22, 22, 2, 0, 32)+first+classes+u16(len(long), *places)+b"".join(long)
    # Rules that run their own lookup again at each of their glyphs.
    again = u16(3, 8, 8, *[6+2*8+4*8]*8, *[x for k in range(8) for x in (k, 0)])+first
    # A pair that is never found, in as many subtables as there can be.
    pair = u16(1, 12, 4, 0, 1, 18)+first+u16(1, letter+1, 5)
    everything = [*range(0x20, 0x7F), *range(0xA0, 0x250), *range(0xE00, 0xE5C)]
    alternate = u16(1, 6, 0)+u16(2, 1, 0, 0xFFFF, 0)     # every glyph stays as it is
    outline = ask(3, 0, [0])
    fonts = [
        ("CFF private dictionary at 9E18", with_table(charstrings, b"CFF ", cff(huge+huge+b"\x12")), outline),
        ("CFF private size 9E18", with_table(charstrings, b"CFF ", cff(huge+small+b"\x12")), outline),
        ("CFF charstrings at 9E18", with_table(charstrings, b"CFF ", cff(huge+b"\x11")), outline),
        ("glyphs that multiply", with_table(plain, b"GSUB", gsub(2, copies, 2)), text("Latn", 0, "A")),
        ("glyphs that multiply in many lookups", with_table(plain, b"GSUB", gsub(2, copies, 500)), text("Latn", 0, "A"*50)),
        ("ligatures that never match", with_table(plain, b"GSUB", gsub(4, ligatures, 400)), text("Latn", 0, "A"*3000)),
        ("class rules that never match", with_table(plain, b"GSUB", gsub(6, chained, 400)), text("Latn", 0, "A"*3000)),
        ("long class rules that fail at the end", with_table(plain, b"GSUB", gsub(6, deep, 400)), text("Latn", 0, "A"*3000)),
        ("rules that run themselves", with_table(plain, b"GSUB", gsub(5, again, 400)), text("Latn", 0, "A"*3000)),
        ("pairs in many subtables", with_table(plain, b"GPOS", gsub(2, pair, 300, 5000, b"kern")), text("Latn", 0, "A"*3000)),
        ("more to learn of each glyph than fits", with_table(thai, b"GSUB", gsub(1, alternate, 8000)),
         text("Latn", 0, "".join(map(chr, everything))*20)*3),
    ]
    checks.equal("hostile fonts", [(what, 0, status_of(font, asks)) for what, font, asks in fonts])


parallel(checks, hostile, *(lambda f=f: damage(*f) for f in FONTS))
