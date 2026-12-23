"""Build and drive the probe programs."""
import multiprocessing
import multiprocessing.connection
import os
from pathlib import Path
import re
import struct
import subprocess

ROOT = Path(__file__).resolve().parent.parent
OPT = os.environ.get("GOOSE_OPT", "-O2")


def build(name):
    subprocess.run([ROOT/"build.sh", f"src/{name}.goose"], cwd=ROOT, check=True)
    return ROOT/f"build/{name}{OPT}.elf"


def scripts_by_name():
    """The numbers of ucd::SC_*, by ISO 15924 code."""
    source = (ROOT/"src/text/unicode_tables.goose").read_text()
    return {m[1].capitalize(): int(m[2]) for m in re.finditer(r"const SC_(\w+): \w+ = (\d+)", source)}


def words(values):
    return struct.pack(f"<{len(values)}I", *(v & 0xFFFFFFFF for v in values))


def run(program, requests, prefix=b""):
    """Each request is (operation, argument, values). Returns lists of words."""
    data = prefix+b"".join(words([op, arg, len(values)])+words(values) for op, arg, values in requests)
    done = subprocess.run([program], input=data, stdout=subprocess.PIPE, check=True)
    out = struct.unpack(f"<{len(done.stdout)//4}I", done.stdout)
    replies, at = [], 0
    for _ in requests:
        n = out[at]
        replies.append(list(out[at+1:at+1+n]))
        at += 1+n
    assert at == len(out)
    return replies


class Checks:
    def __init__(self):
        self.failed = False

    def equal(self, title, cases):
        """cases: (description, expected, actual)."""
        bad = [c for c in cases if c[1] != c[2]]
        print(f"{'FAIL' if bad else 'ok  '} {title}: {len(cases)-len(bad)}/{len(cases)}\n", end="", flush=True)
        for what, expected, actual in bad[:5]:
            print(f"     {what}\n       expected {expected}\n       actual   {actual}")
        self.failed |= bool(bad) or not cases

    def finish(self):
        raise SystemExit(self.failed)


def parallel(checks, *parts):
    """Run independent parts of a test in processes of their own."""
    def work(part):
        part()
        checks.finish()
    context = multiprocessing.get_context("fork")
    waiting, running, failed = list(parts), [], False
    while waiting or running:
        while waiting and len(running) < (os.cpu_count() or 1):
            running.append(context.Process(target=work, args=(waiting.pop(0),)))
            running[-1].start()
        multiprocessing.connection.wait([p.sentinel for p in running])
        for p in [p for p in running if not p.is_alive()]:
            p.join()
            failed |= p.exitcode != 0
            running.remove(p)
    raise SystemExit(failed)
