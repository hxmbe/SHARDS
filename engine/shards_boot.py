"""Starts the SHARDS music engine inside Cyberpunk 2077.

Run by SHARDS.dll (a RED4ext plugin) on its own thread, using the Python runtime that ships
inside the plugin folder. Nothing runs outside the game: every helper process (ffmpeg) is tied
to the game and is closed by Windows the moment the game exits.

Layout:  <game>/red4ext/plugins/SHARDS/{SHARDS.dll, runtime/, engine/, ffmpeg/}
"""
import ctypes
import os
import subprocess
import sys
import traceback
from ctypes import wintypes
from pathlib import Path

ENGINE = Path(os.path.abspath(__file__)).parent     # not resolve(): mod managers (MO2) map files in from elsewhere
PLUGIN = ENGINE.parent


def _game_dir() -> Path:
    """The game folder, taken from the running Cyberpunk2077.exe (<game>/bin/x64/Cyberpunk2077.exe).
    The plugin's own location isn't reliable: MO2 and similar tools keep mod files in their own folders."""
    try:
        buf = ctypes.create_unicode_buffer(32768)
        n = ctypes.WinDLL("kernel32").GetModuleFileNameW(None, buf, len(buf))
        exe = Path(buf.value[:n])
        if exe.name.lower() == "cyberpunk2077.exe":
            return exe.parents[2]
    except Exception:
        pass
    return PLUGIN.parents[2]


GAME = _game_dir()
DATA = Path(os.environ.get("LOCALAPPDATA") or str(Path.home())) / "SHARDS"


def _job_for_children():
    """A Windows job that kills every process in it when the game exits."""
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateJobObjectW.restype = wintypes.HANDLE
    k32.CreateJobObjectW.argtypes = [wintypes.LPVOID, wintypes.LPCWSTR]
    k32.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, wintypes.LPVOID, wintypes.DWORD]
    k32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]

    class IO(ctypes.Structure):
        _fields_ = [(n, ctypes.c_ulonglong) for n in ("r", "w", "o", "rb", "wb", "ob")]

    class BASIC(ctypes.Structure):
        _fields_ = [("PerProcessUserTimeLimit", ctypes.c_longlong), ("PerJobUserTimeLimit", ctypes.c_longlong),
                    ("LimitFlags", wintypes.DWORD), ("MinimumWorkingSetSize", ctypes.c_size_t),
                    ("MaximumWorkingSetSize", ctypes.c_size_t), ("ActiveProcessLimit", wintypes.DWORD),
                    ("Affinity", ctypes.c_size_t), ("PriorityClass", wintypes.DWORD),
                    ("SchedulingClass", wintypes.DWORD)]

    class EXT(ctypes.Structure):
        _fields_ = [("Basic", BASIC), ("Io", IO), ("ProcessMemoryLimit", ctypes.c_size_t),
                    ("JobMemoryLimit", ctypes.c_size_t), ("PeakProcessMemoryUsed", ctypes.c_size_t),
                    ("PeakJobMemoryUsed", ctypes.c_size_t)]

    job = k32.CreateJobObjectW(None, None)
    if not job:
        return None, None
    info = EXT()
    info.Basic.LimitFlags = 0x2000                    # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if not k32.SetInformationJobObject(job, 9, ctypes.byref(info), ctypes.sizeof(info)):
        return None, None
    return k32, job                                   # handle is never closed: it closes with the game


def _tie_children_to_game(log):
    k32, job = _job_for_children()
    if not job:
        log.warning("could not create the child-process job; ffmpeg may outlive the game")
        return
    base = subprocess.Popen

    class GamePopen(base):
        def __init__(self, *a, **kw):
            kw["creationflags"] = kw.get("creationflags", 0) | 0x08000000     # no console window
            super().__init__(*a, **kw)
            try:
                k32.AssignProcessToJobObject(job, int(self._handle))
            except Exception:
                pass

    subprocess.Popen = GamePopen


def run():
    DATA.mkdir(parents=True, exist_ok=True)
    os.environ["SHARDS_DATA"] = str(DATA)
    os.environ["SHARDS_GAME"] = str(GAME)
    ff = PLUGIN / "ffmpeg" / "ffmpeg.exe"
    if ff.exists():
        os.environ["SHARDS_FFMPEG"] = str(ff)
    # The game has no console: send stray prints to a file instead of nowhere.
    out = open(DATA / "engine_output.txt", "w", encoding="utf-8", buffering=1)
    sys.stdout = sys.stderr = out
    print(f"game folder: {GAME}\nplugin folder: {PLUGIN}\nffmpeg found: {ff.exists()}", flush=True)
    sys.argv = [str(ENGINE / "vradio.py")]
    sys.path.insert(0, str(ENGINE))
    try:
        import logging
        import vradio
        _tie_children_to_game(logging.getLogger("vradio"))
        vradio.main()
    except BaseException:
        traceback.print_exc(file=out)
        out.flush()
