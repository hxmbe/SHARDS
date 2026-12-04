"""Assemble the SHARDS RED4ext plugin folder (plugin DLL + private Python runtime + engine + ffmpeg).

    python build_shards_bundle.py <out_dir>

Produces <out_dir>/red4ext/plugins/SHARDS/ ready to copy into the game folder.
"""
import compileall
import os
import shutil
import sys
from pathlib import Path

PY = Path(sys.base_prefix)            # the Python 3.13 you run this with
USER_SITE = Path(os.environ["APPDATA"]) / "Python" / "Python313" / "site-packages"
SITE = PY / "Lib" / "site-packages"
VR = Path(__file__).resolve().parents[1]
FFMPEG = Path(shutil.which("ffmpeg") or "")

STDLIB_SKIP = {"site-packages", "test", "idlelib", "tkinter", "turtledemo", "ensurepip", "venv"}
DLL_SKIP = {"_tkinter.pyd", "tcl86t.dll", "tk86t.dll", "_test_embed.pyd"}
PACKAGES = [  # (source dir, name) - what the engine actually imports (measured)
    (SITE, "numpy"), (SITE, "numpy.libs"), (SITE, "PIL"), (SITE, "yt_dlp"), (SITE, "certifi"),
    (SITE, "brotli.py"), (SITE, "_brotli.cp313-win_amd64.pyd"),
    (USER_SITE, "requests"), (USER_SITE, "urllib3"), (USER_SITE, "charset_normalizer"), (USER_SITE, "idna"),
]


def copy(src: Path, dst: Path, skip=()):
    if src.is_dir():
        shutil.copytree(src, dst, dirs_exist_ok=True,
                        ignore=lambda d, names: [n for n in names if n in skip])
    else:
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


def main(out: Path):
    root = out / "red4ext" / "plugins" / "SHARDS"
    if root.exists():
        shutil.rmtree(root)
    rt = root / "runtime"
    rt.mkdir(parents=True)
    for n in ("python313.dll", "python3.dll", "vcruntime140.dll", "vcruntime140_1.dll"):
        shutil.copy2(PY / n, rt / n)
    (rt / "python313._pth").write_text("Lib\nLib\\site-packages\nDLLs\n", encoding="utf-8")
    copy(PY / "DLLs", rt / "DLLs", DLL_SKIP)
    lib = rt / "Lib"
    for item in (PY / "Lib").iterdir():
        if item.name not in STDLIB_SKIP:
            copy(item, lib / item.name)
    sp = lib / "site-packages"
    for src, name in PACKAGES:
        copy(src / name, sp / name)
    eng = root / "engine"
    for n in ("vradio.py", "player.py", "spotify_lib.py", "sources.py", "shards_boot.py"):
        shutil.copy2(VR / "engine_src" / n, eng / n) if eng.exists() else (eng.mkdir(), shutil.copy2(VR / "engine_src" / n, eng / n))
    compileall.compile_dir(str(eng), quiet=1)
    compileall.compile_dir(str(sp), quiet=1, workers=4)
    if FFMPEG.exists():
        copy(FFMPEG, root / "ffmpeg" / "ffmpeg.exe")
    else:
        print("WARNING: ffmpeg not found; the engine will look for it on PATH")
    shutil.copy2(VR / "plugin" / "SHARDS.dll", root / "SHARDS.dll")
    size = sum(f.stat().st_size for f in root.rglob("*") if f.is_file())
    print(f"bundle ready: {root}  ({size / 1e6:.0f} MB)")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
