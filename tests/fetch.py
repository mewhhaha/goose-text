"""Pinned test inputs, downloaded once into build/data and checked by digest."""
import hashlib
from pathlib import Path
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT/"build/data"
DEBS = {
    "unicode": ("https://deb.debian.org/debian/pool/main/u/unicode-data/unicode-data_17.0.0-2_all.deb",
                "6286fdf4e6d4bf1f46a2865f54df44feda9395ab66f50b12cc384d921a9af865"),
}


def deb(name):
    """The directory a pinned Debian package unpacks to."""
    url, digest = DEBS[name]
    target = DATA/digest
    if target.is_dir():
        return target
    DATA.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=DATA) as stage:
        stage = Path(stage)
        with urllib.request.urlopen(url) as reply:
            body = reply.read()
        if hashlib.sha256(body).hexdigest() != digest:
            raise SystemExit(f"{url} does not match its pinned digest")
        (stage/"package.deb").write_bytes(body)
        subprocess.run(["dpkg-deb", "-x", "package.deb", "tree"], cwd=stage, check=True)
        (stage/"tree").rename(target)
    return target


def unicode_data():
    return deb("unicode")/"usr/share/unicode"
