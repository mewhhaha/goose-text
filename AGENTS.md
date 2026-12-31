# Contributing to goose-text

* Build with goosew and wtime-aot through `build.sh`. No C in the library. C
  libraries may only serve as references in the tests.
* Treat every font as hostile. Read through `sfnt::u16_at` and friends, bound
  every loop, and extend `tests/test_damage.py` for new tables.
* HarfBuzz and the Unicode test files decide what is correct. When a
  difference stays, write it in [SPEC.md](SPEC.md). Do not drop the case.
* Run the three test programs at `-O0` and `-O2` before pushing.
* Run `tests/bench.py` before and after a change to shaping or outlines. What a
  plan remembers must be about glyphs, never whole words or runs.
* After changing `tools/generate_unicode.py`, run it on the pinned Unicode
  data and commit the generated files.
* Keep upstream licenses and notices in [THIRD_PARTY.md](THIRD_PARTY.md).
* **goosew v2026.6-16 to -18** with wtime-aot v0.18.39 corrupted standard input
  past 4,096 bytes. `tests/test_unicode.py` catches that kind of fault, so run
  it before moving either pin.

This is a greenfield project: change internal APIs freely while no consumer
depends on them.
