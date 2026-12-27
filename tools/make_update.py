"""Build the small update zip (text files only) from a full release:  python make_update.py 1.2.9"""
import sys, time, zipfile
from pathlib import Path
V = sys.argv[1]; REL = Path(__file__).resolve().parents[1] / "release"
KEEP = ["bin/x64/plugins/cyber_engine_tweaks/mods/shards/init.lua", "r6/scripts/SHARDS/Shards.reds"] + \
       [f"red4ext/plugins/SHARDS/engine/{n}.py" for n in ("player", "shards_boot", "sources", "spotify_lib", "vradio")]
README = (f"Small update for SHARDS 1.1.0 or newer. Extract into your Cyberpunk 2077 folder and overwrite.\r\n"
          "Only text files (engine .py, CET .lua, redscript), no programs.\r\n"
          f"If you don't have SHARDS yet, get the full SHARDS {V} zip instead.\r\n"
          "On game patch 2.51 you also need the newest RED4ext, Cyber Engine Tweaks, redscript, Codeware and RadioExt.\r\n")
with zipfile.ZipFile(REL / f"SHARDS-{V}.zip") as src, zipfile.ZipFile(REL / f"SHARDS-{V}-update.zip", "w", zipfile.ZIP_DEFLATED) as dst:
    for k in KEEP:
        o = src.getinfo(k); zi = zipfile.ZipInfo(k, o.date_time)
        zi.compress_type = zipfile.ZIP_DEFLATED; zi.external_attr = o.external_attr
        dst.writestr(zi, src.read(k))
    zi = zipfile.ZipInfo(f"SHARDS {V} update - README.txt", time.localtime()[:6]); zi.compress_type = zipfile.ZIP_DEFLATED
    dst.writestr(zi, README)
    assert f'VERSION = "{V}"'.encode() in src.read(KEEP[-1])
print("ok")
