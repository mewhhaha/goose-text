"""Pinned test inputs, downloaded once into build/data and checked by digest."""
import hashlib
from pathlib import Path
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT/"build/data"
POOL = "https://snapshot.debian.org/archive/debian/20261220T000000Z/pool/main/"
DEBS = {
    "unicode": ("u/unicode-data/unicode-data_17.0.0-2_all.deb",
        "6286fdf4e6d4bf1f46a2865f54df44feda9395ab66f50b12cc384d921a9af865"),
    "inter": ("f/fonts-inter/fonts-inter-variable_4.1+ds1-4_all.deb",
        "294d2f31de9e06319b2cc4996d7918321aa7add4111aa947cf44bc0ad9c2c076"),
    "dejavu": ("f/fonts-dejavu/fonts-dejavu-core_2.37-9_all.deb",
        "b86ec13576ccf766f7066e783cf06ebd7af955d22276ccceac41b7ffefdcf8eb"),
    "cantarell": ("f/fonts-cantarell/fonts-cantarell_0.311-3_all.deb",
        "5a36233eeee8aa2ebfb61baf615d805b89c120f40e2fbf350e9c8ae14d8367fc"),
    "garamond": ("f/fonts-ebgaramond/fonts-ebgaramond_0.016+git20230418-2_all.deb",
        "6d2f5abe9b397ddd0009dd007389fd335bd5254d6361d5eeb435f5b8e653d34f"),
    "amiri": ("f/fonts-hosny-amiri/fonts-hosny-amiri_1.003-8_all.deb",
        "dd70b52ba3143377dddfd0d5e892464b16c1a582fc3f8fb187efdb7f4b33adc4"),
    "ezra": ("f/fonts-sil-ezra/fonts-sil-ezra_2.51-10_all.deb",
        "652399473ca5676376be98c3f280d4b69232353f16bb1c48575e40ccc103b89d"),
    "garuda": ("f/fonts-tlwg/fonts-tlwg-garuda-otf_0.7.4-2_all.deb",
        "48284fb90023f67300a94be8d0be92d02a0aed74d01941ad796ea7cbb9f0b5e5"),
    "liberation": ("f/fonts-liberation/fonts-liberation_2.1.5-3_all.deb",
        "3d5c47480067b9615f6bf9b0eda6eefcab9d837af609827015445e8e759b5b8c"),
    "noto": ("f/fonts-noto/fonts-noto-core_20201225-6_all.deb",
        "377bbf625c0db815703ada0a4efc79e20af87104488c0368f529e2d05919b9ff"),
    "cjk": ("f/fonts-noto-cjk/fonts-noto-cjk_20240730+repack1-1_all.deb",
        "f5dc28a754e17327d99f0a612134d92c8dd6187314ae967cb77f25df60860139"),
}


def deb(name):
    """The directory a pinned Debian package unpacks to."""
    path, digest = DEBS[name]
    url = POOL+path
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


def font(package, name):
    """A font file of a pinned package."""
    found = sorted((deb(package)/"usr/share/fonts").rglob(name))
    if len(found) != 1:
        raise SystemExit(f"{package} has {len(found)} files named {name}")
    return found[0]


def fonts():
    """Download every package, before parallel parts of a test need them."""
    for name in DEBS:
        deb(name)
