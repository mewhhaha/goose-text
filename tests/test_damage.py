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


def requests(glyphs):
    def ask(op, arg, values):
        return words([op, arg, len(values)])+words(values)

    def text(script, rtl, chars):
        return ask(6, SCRIPTS[script], [rtl, 0, 0, *map(ord, chars)])
    return b"".join([
        ask(0, 0, [int.from_bytes(b"wght", "big"), 650*65536]), ask(1, 0, list(range(0x20, 0x700, 7))),
        ask(2, 0, list(range(glyphs))), ask(3, 0, list(range(0, glyphs, 3))), ask(4, 0, []),
        text("Latn", 0, "office affluent To A\u0301\u0323 1/2"), text("Arab", 1, "\u0627\u0644\u0633\u0644\u0627\u0645\u064e \u0644\u0627 \u0645\u062d\u0645\u062f"),
        text("Hebr", 1, "\u05d1\u05b0\u05bc\u05e8\u05b5\u05d0\u05e9\u05b4\u05c1\u05d9\u05ea"), text("Thai", 0, "\u0e19\u0e49\u0e33 \u0e1b\u0e39\u0e48"),
    ])


def damage(package, name):
    body = fetch.font(package, name).read_bytes()
    count = int.from_bytes(body[4:6], "big")
    tables = [(body[i:i+4], int.from_bytes(body[i+8:i+12], "big"), int.from_bytes(body[i+12:i+16], "big")) for i in range(12, 12+16*count, 16)]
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
        data = words([0, len(broken)])+broken+bytes(-len(broken) % 4)+asks
        try:
            status = subprocess.run([PROGRAM], input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=SECONDS).returncode
        except subprocess.TimeoutExpired:
            status = "timeout"
        opened += status == 0
        cases.append((f"round {turn}, table {tag.decode()}", True, status in (0, 3) or status))
    checks.equal(f"damaged {name}, {opened} still opened", cases)


parallel(checks, *(lambda f=f: damage(*f) for f in FONTS))
