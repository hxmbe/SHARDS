"""Build the SHARDS release zip (Nexus / Vortex layout: files sit at the game-folder root).

    python make_release.py [version]

Takes the bundled engine from dist\\ and the game-side scripts from the SHARDS-source repo.
"""
import shutil, sys, zipfile
from pathlib import Path

VERSION = sys.argv[1] if len(sys.argv) > 1 else "1.1.0"
ROOT = Path(__file__).resolve().parents[1]
GAME = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Cyberpunk 2077")
DIST_PLUGIN = ROOT / "dist" / "red4ext" / "plugins" / "SHARDS"
OUT = ROOT / "release"
STAGE = OUT / "stage"
CET = Path("bin/x64/plugins/cyber_engine_tweaks/mods")

shutil.rmtree(STAGE, ignore_errors=True)
STAGE.mkdir(parents=True)

# 1) engine + runtime + ffmpeg (RED4ext plugin)
plugin = STAGE / "red4ext" / "plugins" / "SHARDS"
shutil.copytree(DIST_PLUGIN, plugin, ignore=shutil.ignore_patterns("*.log", "*.bak", "*.before-*"))
for src in (ROOT / "engine_src").glob("*.py"):           # newest engine source, always
    shutil.copy2(src, plugin / "engine" / src.name)
# Trim build-only junk from the bundled Python: test suites, C/Fortran sources, headers, import libs,
# type stubs and compressed test data. Smaller zip, and nothing an antivirus/Nexus scanner trips on
# (nested archives, .bat files).
JUNK_DIRS = {"tests", "test", "include", "_examples", "f2py", "_pyinstaller"}
JUNK_EXT = {".gz", ".bat", ".cmd", ".h", ".c", ".f", ".f90", ".pyf", ".pxd", ".pyx", ".pyi", ".lib", ".npy", ".pkl"}
rt = plugin / "runtime"
for d in sorted((x for x in rt.rglob("*") if x.is_dir() and x.name in JUNK_DIRS), key=lambda x: -len(x.parts)):
    if "site-packages" in d.parts or d.parent in (rt, rt / "Lib"):
        shutil.rmtree(d, ignore_errors=True)
for f in list(rt.rglob("*")):
    if f.is_file() and f.suffix.lower() in JUNK_EXT:
        f.unlink()
import compileall
compileall.compile_dir(str(plugin / "engine"), quiet=1, force=True)

# 1b) license texts of everything bundled (red4ext\plugins\SHARDS\licenses)
import importlib.metadata as md
lic = plugin / "licenses"
lic.mkdir(exist_ok=True)
for pkg in ("yt-dlp", "numpy", "pillow", "requests", "urllib3", "certifi", "charset-normalizer", "idna", "brotli"):
    d = md.distribution(pkg)
    for f in d.files or []:
        if "licen" in str(f).lower() or str(f).upper().endswith("NOTICE"):
            dst = lic / f"{pkg}-{d.version}" / Path(str(f)).name
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(d.locate_file(f), dst)
shutil.copy2(Path(sys.base_prefix) / "LICENSE.txt", lic / "python-LICENSE.txt")
shutil.copy2(Path(r"C:\Program Files\Git\mingw64\share\licenses\gcc-libs\COPYING3"), lic / "ffmpeg-GPLv3.txt")

# 2) game-side scripts
# From the SHARDS-source repo, so a release can be built while the game is open (or not modded yet).
GAME = ROOT.parent / "SHARDS-source" / "game"
files = {
    GAME / "r6/scripts/SHARDS/Shards.reds": STAGE / "r6/scripts/SHARDS/Shards.reds",
    GAME / CET / "shards/init.lua": STAGE / CET / "shards/init.lua",
    GAME / CET / "radioExt/radios/SHARDS/metadata.json": STAGE / CET / "radioExt/radios/SHARDS/metadata.json",
}
for a, b in files.items():
    b.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(a, b)

# 3) docs
docs = ROOT / "release_docs"
for name in ("SHARDS - README.txt", "SHARDS - THIRD PARTY NOTICES.txt", "LICENSE.txt", "NOTICE.txt"):
    shutil.copy2(docs / name, STAGE / name)

zpath = OUT / f"SHARDS-{VERSION}.zip"
zpath.unlink(missing_ok=True)
n = 0
with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for f in sorted(STAGE.rglob("*")):
        if f.is_file():
            z.write(f, f.relative_to(STAGE).as_posix())
            n += 1
print(f"{zpath}  {n} files  {zpath.stat().st_size / 1e6:.1f} MB")
