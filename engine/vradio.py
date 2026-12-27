"""SHARDS music engine: runs inside Cyberpunk 2077 (loaded by the SHARDS RED4ext plugin).

* Serves one continuous MP3 radio stream on http://127.0.0.1:<port>/vradio.mp3.
  RadioExt plays that stream as a normal in-game station, so the music comes out of the game.
* Plays songs on its own (YouTube audio via yt-dlp), so Spotify outside the game is never touched.
* Reads your Spotify liked songs / playlists / search as song lists (one-time sign-in).
* Talks to the game through small files in the CET mod folder:
      state.json  helper -> game   now playing, up next, status
      view.json   helper -> game   the list the device is showing
      cmd.json    game -> helper   button presses
Runs hidden from the Windows Startup folder; idles at ~0% CPU while the game isn't listening.

    pythonw vradio.py            run the helper
    python  vradio.py connect    one-time Spotify sign-in (opens Spotify's login page)
"""
from __future__ import annotations

import json
import logging
import logging.handlers
import os
import random
import socket
import shutil
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

APP_DIR = Path(os.path.abspath(__file__)).parent
sys.path.insert(0, str(APP_DIR))
from player import Player, Resolver  # noqa: E402
import sources  # noqa: E402
from spotify_lib import Spotify  # noqa: E402

# Everything the engine saves (sign-in, library, caches, log) lives outside the game folder,
# so reinstalling or updating the mod never loses it.
DATA_DIR = Path(os.environ.get("SHARDS_DATA") or APP_DIR)
DATA_DIR.mkdir(parents=True, exist_ok=True)
GAME_DIR = Path(os.environ["SHARDS_GAME"]) if os.environ.get("SHARDS_GAME") else None
CET_MODS = GAME_DIR / "bin" / "x64" / "plugins" / "cyber_engine_tweaks" / "mods" if GAME_DIR else None
LUA_MARK = "SHARDS: in-game side of the SHARDS music player"   # first line of our init.lua
ENCODER_NOTE = ("No sound: the audio encoder (ffmpeg) keeps stopping. Trying again in 20 s. "
                "If it keeps happening, send debug.txt (Copy debug info).")
NO_GAME_NOTE = ("No sound? The game isn't playing the SHARDS station. Update RadioExt (it needs "
                "RadioExt.dll and fmod.dll in red4ext\\plugins) and try with other radio mods turned off.")
CONFIG_PATH = DATA_DIR / "config.json"
LOG_PATH = DATA_DIR / "shards.log"
VERSION = "1.2.10"
LINK_KIND = {"folder": "folder on this PC", "spotify": "Spotify link", "spotify_album": "Spotify album",
             "youtube": "YouTube", "soundcloud": "SoundCloud", "apple": "Apple Music", "deezer": "Deezer"}
MAX_STATIONS = 6


def to_s16(pcm: bytes) -> bytes:
    """32-bit float samples to 16-bit whole numbers for the encoder. Broken values (NaN, infinity)
    become silence and anything past full scale is clipped, so one bad sample can't stop the stream."""
    try:
        import numpy as np
        x = np.frombuffer(pcm[: len(pcm) // 4 * 4], dtype=np.float32)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        return (np.clip(x, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    except ImportError:
        import array, math
        a = array.array("f")
        a.frombytes(pcm[: len(pcm) // 4 * 4])
        out = array.array("h", (0 if not math.isfinite(v) else int(max(-1.0, min(1.0, v)) * 32767.0) for v in a))
        if sys.byteorder != "little":
            out.byteswap()
        return out.tobytes()        # playlists that get their own radio station
NO_WINDOW = 0x08000000
PAGE = 50
THUMB_N = 8        # little covers on list rows (8 x 8 colours)
ART_N = 32                            # cover art is sent to the game as a 32 x 32 colour grid

DEFAULTS = {
    "port": 8777,
    "path": "/vradio.mp3",
    "cet_mod_dir": r"C:\Program Files (x86)\Steam\steamapps\common\Cyberpunk 2077\bin\x64\plugins\cyber_engine_tweaks\mods\shards",
    "ffmpeg": "",
    "bitrate": "192k",
    "encoder_input": "",          # "", "pipe" or "socket": how audio reaches the MP3 encoder ("" = pick)
    "gain": 1.0,
    "idle_pause_seconds": 3.0,
    "spotify_client_id": "",
    "spotify_redirect": "http://127.0.0.1:43829/callback",
}

log = logging.getLogger("vradio")


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    if CONFIG_PATH.exists():
        try:
            cfg.update(json.loads(CONFIG_PATH.read_text(encoding="utf-8-sig")))
        except Exception as e:
            log.error("config.json unreadable (%s); using defaults", e)
    if GAME_DIR:     # running inside the game: always talk to this game's copy of the mod
        cfg["cet_mod_dir"] = str(CET_MODS / "shards")
    bundled = os.environ.get("SHARDS_FFMPEG")
    if bundled and Path(bundled).exists():
        cfg["ffmpeg"] = bundled
    if not cfg["ffmpeg"]:
        cfg["ffmpeg"] = shutil.which("ffmpeg") or "ffmpeg"
    return cfg


def find_window(default: Path) -> Path | None:
    """The CET folder of the SHARDS window. Normally mods/shards, but people rename it ("shards-1.2.0",
    "SHARDS (2)") when unzipping by hand, so any mods folder whose init.lua is ours counts."""
    if (default / "init.lua").is_file():
        return default
    mods = default.parent
    try:
        subs = sorted((d for d in mods.iterdir() if d.is_dir()), key=lambda d: d.name.lower() != "shards")
    except OSError:
        return None
    for d in subs:
        try:
            with open(d / "init.lua", encoding="utf-8", errors="replace") as f:
                if LUA_MARK in f.read(400):
                    return d
        except OSError:
            continue
    return None


def engine_off(cfg: dict, why: str) -> None:
    """The engine can't run this game session: leave the reason where the SHARDS window shows it
    (first line of debug.txt) and where "Copy debug info" picks it up."""
    try:
        with open(LOG_PATH, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 6000))
            logtail = "\n".join(f.read().decode("utf-8", "replace").splitlines()[-30:])
    except OSError:
        logtail = "(none)"
    text = (f"ENGINE OFF: {why}\nengine {VERSION}, Python {sys.version.split()[0]}\n"
            f"----- shards.log (last 30 lines) -----\n{logtail}\n")
    for d in (find_window(Path(cfg["cet_mod_dir"])), DATA_DIR):
        if d:
            try:
                (d / "debug.txt").write_text(text, encoding="utf-8")
            except OSError:
                pass


def atomic_write(path: Path, data: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=True), encoding="utf-8")
        os.replace(tmp, path)
    except Exception as e:
        log.debug("write %s failed: %s", path, e)


def label(t: dict | None) -> str:
    if not t:
        return ""
    return " - ".join(x for x in (t.get("artist"), t.get("title")) if x)


class Encoder:
    """PCM from the player -> one MP3 stream shared by every listener (normally just the game)."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.proc: subprocess.Popen | None = None
        self.clients: list[deque] = []
        self.cond = threading.Condition()
        self.recent: deque[bytes] = deque(maxlen=8)
        self.err_tail: deque[str] = deque(maxlen=12)   # ffmpeg's own error lines (why it stopped)
        self.started_at = 0.0
        self.quick_deaths = 0                          # died within a few seconds of starting, in a row
        # Wine/Proton (Linux, Steam Deck): its pipes make ffmpeg stop reading after a second, so start
        # with the socket there. Elsewhere the pipe; if it keeps failing, the other way is tried once.
        forced = cfg.get("encoder_input") if cfg.get("encoder_input") in ("pipe", "socket") else ""
        self.mode = forced or self._saved_mode() or ("socket" if sources.on_wine() else "pipe")
        self.tried = {"pipe", "socket"} if forced else {self.mode}
        self.sock: socket.socket | None = None         # socket mode: where the PCM goes

    @property
    def running(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def start(self):
        if self.running:
            return
        gain = float(self.cfg["gain"])
        af = f"volume={gain:.3f},alimiter=limit=0.97" if gain != 1.0 else "anull"
        # LAME gets plain 16-bit samples. Its float path gave up with "Cannot allocate memory" on
        # Linux/Proton (LAME refuses non-finite samples); whole numbers can't be NaN or infinite.
        af += ",aformat=sample_fmts=s16p"
        srv = None
        if self.mode == "socket":
            # Audio goes in over a local socket instead of stdin. Wine/Proton's pipes can make
            # ffmpeg stop reading stdin after a second or so; sockets don't have that problem.
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.bind(("127.0.0.1", 0))
            srv.listen(1)
            src = f"tcp://127.0.0.1:{srv.getsockname()[1]}"
        else:
            src = "pipe:0"
        bad = ["-bogus_test_option"] if self.mode == "pipe" and self.cfg.get("_test_break_pipe") else []
        self.proc = subprocess.Popen(
            [self.cfg["ffmpeg"], "-hide_banner", "-loglevel", "error", "-nostdin", *bad,
             "-f", "s16le", "-ar", "48000", "-ac", "2", "-i", src, "-af", af,
             "-c:a", "libmp3lame", "-b:a", self.cfg["bitrate"], "-f", "mp3", "-flush_packets", "1", "pipe:1"],
            stdin=subprocess.PIPE if srv is None else subprocess.DEVNULL, bufsize=0,   # no half-sent leftovers
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=NO_WINDOW)
        self.started_at = time.monotonic()
        self.err_tail.clear()
        if self.sock:                    # the previous run's connection (it stopped on its own)
            try:
                self.sock.close()
            except OSError:
                pass
        self.sock = None
        if srv is not None:
            threading.Thread(target=self._accept, args=(srv, self.proc), daemon=True, name="encoder-in").start()
        threading.Thread(target=self._pump, args=(self.proc,), daemon=True, name="pump").start()
        threading.Thread(target=self._errs, args=(self.proc,), daemon=True, name="encoder-err").start()
        log.info("encoder started (%s)", self.mode)

    def _accept(self, srv: socket.socket, proc: subprocess.Popen):
        srv.settimeout(10.0)
        try:
            conn, _ = srv.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.settimeout(5.0)        # ffmpeg stuck: don't freeze the audio clock with it
            if self.proc is proc:
                self.sock = conn
            else:
                conn.close()
        except OSError:
            pass
        finally:
            srv.close()

    def switch_mode(self) -> bool:
        """This way of feeding ffmpeg keeps failing: try the other one (and remember it for next time).
        False when both were tried already."""
        other = "pipe" if self.mode == "socket" else "socket"
        if other in self.tried:
            return False
        self.mode = other
        self.tried.add(other)
        try:
            (DATA_DIR / "encoder_input.txt").write_text(other, encoding="utf-8")
        except OSError:
            pass
        return True

    @staticmethod
    def _saved_mode() -> str:
        try:
            m = (DATA_DIR / "encoder_input.txt").read_text(encoding="utf-8").strip()
            return m if m in ("pipe", "socket") else ""
        except OSError:
            return ""

    def write(self, pcm: bytes):
        p = self.proc
        if p and p.poll() is None:
            pcm = to_s16(pcm)
            try:
                if self.mode == "socket":
                    if self.sock:
                        self.sock.sendall(pcm)
                else:
                    p.stdin.write(pcm)
            except (OSError, ValueError):
                # It just stopped, or (socket) a send broke off halfway: the stream would be out of step
                # from here on, so end this run. The engine loop notices and starts a clean one.
                if self.mode == "socket" and p.poll() is None:
                    try:
                        p.kill()
                    except OSError:
                        pass

    def _errs(self, proc: subprocess.Popen):
        for line in proc.stderr:
            t = line.decode("utf-8", "replace").strip()
            if t:
                self.err_tail.append(t)

    def died(self) -> str:
        """Called when the encoder stopped on its own: says why, as far as ffmpeg told us."""
        p = self.proc
        code = p.poll() if p else None
        quick = time.monotonic() - self.started_at < 5.0
        self.quick_deaths = self.quick_deaths + 1 if quick else 0
        why = " | ".join(list(self.err_tail)[-3:]) or "no error text"
        return f"exit code {code}, {why}"

    def _pump(self, proc: subprocess.Popen):
        while True:
            chunk = proc.stdout.read(8192)     # unbuffered pipe: returns what has arrived
            if not chunk:
                break
            with self.cond:
                self.recent.append(chunk)
                for q in self.clients:
                    q.append(chunk)
                    while len(q) > 300:
                        q.popleft()
                self.cond.notify_all()

    def stop(self):
        p, self.proc = self.proc, None
        sk, self.sock = self.sock, None
        if sk:
            try:
                sk.close()
            except OSError:
                pass
        if p and p.poll() is None:
            try:
                if p.stdin:
                    p.stdin.close()
            except Exception:
                pass
            p.kill()
        self.recent.clear()
        log.info("encoder stopped")


class Station:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.mod_default = Path(cfg["cet_mod_dir"])
        self.mod_dir = self.mod_default
        self.window_ok = False        # found the SHARDS window's CET folder (else: music only, no buttons)
        self.window_checked = 0.0
        self.wlock = threading.Lock()
        self.write_warned = False
        self.dirty = True
        self._locate_window(first=True)
        self.spotify = Spotify(cfg["spotify_client_id"], cfg["spotify_redirect"], DATA_DIR / "tokens.json", log)
        self.resolver = Resolver(DATA_DIR / "yt_cache.json", log)
        self.encoder = Encoder(cfg)
        self.player = Player(cfg["ffmpeg"], self.resolver, log, self.changed)
        self.player.input_mode = self.encoder.mode
        self.folders = sources.Folders(cfg["ffmpeg"], DATA_DIR / "local_tags.json", log)
        self.player.output = self._out
        self.lock = threading.RLock()
        self.listeners = 0
        self.last_left = 0.0
        self.live = False
        self.paused_by_tuneout = False
        self.last_cmd = -1
        self.cmd_epoch = None
        self.started_at = time.time()
        self.art_key = ""             # song whose cover is in art.json
        self.art_want = ""            # song whose cover we're getting
        self.art_cache: dict[str, str] = {}
        # little row covers, kept on disk
        self.thumbs_path = DATA_DIR / "thumbs.json"
        try:
            self.thumbs: dict[str, str] = json.loads(self.thumbs_path.read_text(encoding="utf-8"))
        except Exception:
            self.thumbs = {}
        self.thumbs_dirty = 0
        self.thumb_busy = False
        self.view_offset = 0
        self.view_gen = 0             # bumps when a different list is shown
        self.state_seq = 0
        self.view_seq = 0
        self.view_items: list[dict] = []
        self.view_meta: dict = {}
        self.status = ""
        self.status_until = 0.0
        self.dirty = True
        self.last_state = 0.0
        # Spotify lists kept on disk, so starting the helper never re-downloads your whole library
        # (that used up Spotify's request limit on 2026-12-03).
        self.lib_path = DATA_DIR / "library.json"
        self.cache: dict[str, list] = {}
        self.cache_times: dict[str, float] = {}
        self.refreshing: set[str] = set()
        try:
            lib = json.loads(self.lib_path.read_text(encoding="utf-8"))
            self.cache, self.cache_times = lib.get("lists", {}), lib.get("times", {})
        except Exception:
            pass
        self.saved_path = DATA_DIR / "saved.json"
        try:
            self.saved: list[dict] = json.loads(self.saved_path.read_text(encoding="utf-8"))
        except Exception:
            self.saved = []
        self.links: list[dict] = self._load_links()   # playlists added by pasting a share link
        if self.window_ok:
            try:
                (self.mod_dir / "cmd.json").unlink(missing_ok=True)  # never replay old button presses
            except OSError:
                pass
        self.cmd_sig = None           # (mtime, size) of cmd.json when last read
        self.started = time.monotonic()
        self.last_debug = 0.0
        self.last_debug_text = ""
        self.last_cmd_at = 0.0        # when the window last sent a button press (polls faster for a while)
        self.no_game_since = 0.0      # playing, but the game never picked up the stream (since when)
        self.no_game_warned = False
        self.enc_retry_at = 0.0        # encoder kept dying: don't restart it before this
        self.enc_last_error = ""       # why it last stopped (for debug.txt)
        self.stations_sig = None
        self.tuned: str | None = None  # playlist station the game last tuned in to (None = 100.7 SHARDS)
        self._sync_stations()
        threading.Thread(target=self._warm_up, daemon=True, name="warm-up").start()

    @staticmethod
    def _warm_up():
        """Load the YouTube library early (about a second of work) while the game is still loading,
        so the first song or search isn't slowed down by it."""
        time.sleep(4.0)
        try:
            import yt_dlp  # noqa: F401
            from yt_dlp.extractor import youtube  # noqa: F401
        except Exception as e:
            log.warning("YouTube library didn't load: %s", e)

    # ---------------------------------------------------------------- the CET window's folder
    def _locate_window(self, first: bool = False):
        self.window_checked = time.monotonic()
        found = find_window(self.mod_default)
        if found:
            if not self.window_ok or found != self.mod_dir:
                self.mod_dir, self.window_ok = found, True
                note = "" if found == self.mod_default else " (renamed folder; works, but 'shards' is the usual name)"
                log.info("talking to the CET window in %s%s", found, note)
                self.dirty = True
            return
        if first or self.window_ok:
            mods = self.mod_default.parent
            try:
                there = sorted(d.name for d in mods.iterdir() if d.is_dir())
                seen = f"CET mods folder has: {', '.join(there[:40]) or 'nothing'}"
            except OSError as e:
                seen = f"CET mods folder can't be read ({e.__class__.__name__})"
            log.warning("can't find the SHARDS window: no %s. %s. Music still plays; the SHARDS window and its "
                        "buttons won't work until bin\\x64\\plugins\\cyber_engine_tweaks\\mods\\shards\\init.lua is "
                        "installed in this game folder. Looking again every 10 s.", self.mod_default / "init.lua", seen)
        self.window_ok = False

    def _wwrite(self, name: str, data) -> None:
        """Write one of the window's files (state/view/art), only into a real SHARDS window folder.
        Overwritten in place (10x cheaper than write-and-rename on Windows): the game reads it as JSON
        and a half-written file never parses, so it simply picks it up on its next check."""
        if not self.window_ok:
            return
        text = json.dumps(data, ensure_ascii=True)
        try:
            with self.wlock:      # two threads writing view.json at once would interleave
                with open(self.mod_dir / name, "w", encoding="utf-8") as f:
                    f.write(text)
        except OSError as e:
            if not self.write_warned:      # say it once, it'd repeat every tick
                self.write_warned = True
                log.warning("can't write %s in the SHARDS window folder %s (%s). Antivirus or folder "
                            "permissions may be blocking the game from writing there.", name, self.mod_dir, e)

    # ---------------------------------------------------------------- saved songs (the in-game playlist)
    @staticmethod
    def _key(t: dict) -> str:
        return t.get("id") or (t.get("artist", "") + "|" + t.get("title", "")).lower()

    def is_saved(self, t: dict | None) -> bool:
        return bool(t) and any(self._key(s) == self._key(t) for s in self.saved)

    def toggle_saved(self, t: dict | None):
        if not t:
            return
        k = self._key(t)
        if self.is_saved(t):
            self.saved = [s for s in self.saved if self._key(s) != k]
            self.status = "Removed from Saved"
        else:
            self.saved.insert(0, {f: t[f] for f in ("id", "yt", "page", "file", "pic", "title", "artist", "album", "duration") if f in t})
            self.status = "Saved"
        atomic_write(self.saved_path, self.saved)  # type: ignore[arg-type]
        self.status_until = time.monotonic() + 2.0
        if self.view_meta.get("kind") == "saved":
            self._show("saved", "Saved", list(self.saved))

    def _out(self, pcm: bytes):
        if self.live:
            self.encoder.write(pcm)

    def changed(self):
        self.dirty = True

    # ---------------------------------------------------------------- game tuning in / out
    def joined(self, list_id: str | None = None):
        with self.lock:
            self.listeners += 1
            # Only a station change switches playlists. Reconnects to the same station (loading screens,
            # missions) keep whatever you picked in the player meanwhile.
            switch = bool(list_id) and (list_id != self.tuned or not self.player.queue)
            self.tuned = list_id
            if not self.live:
                self.encoder.start()
                self.live = True
                self.player.set_hold(False)
                log.info("LIVE")
                if not switch:
                    threading.Thread(target=self._autoplay, daemon=True).start()
            if switch:
                threading.Thread(target=self._tune, args=(list_id,), daemon=True).start()

    def _tune(self, list_id: str):
        """Tuned in to a playlist's own station: play that playlist, shuffled."""
        entry = next((x for x in self._station_lists() if x["id"] == list_id), None)
        name = (entry or {}).get("name") or "Playlist"
        self.status = f"Loading {name}..."
        self.changed()
        items, msg = self._playlist_items({"id": list_id, "name": name})
        if items:
            self.player.set_queue(items, random.randrange(len(items)), name, shuffle=True)
            self.status = ""
            log.info("station %s: %d songs", name, len(items))
        else:
            self.status, self.status_until = msg or "Couldn't load this playlist", time.monotonic() + 8.0
        self.paused_by_tuneout = False
        self.changed()

    # ---------------------------------------------------------------- one radio station per playlist
    def _station_lists(self) -> list[dict]:
        mine = (self.cache.get("playlists") or []) if self.spotify.connected else []
        out, seen = [], set()
        for x in self.links + mine:
            if x.get("id") and x["id"] not in seen and int(x.get("count") or 0) > 0:
                seen.add(x["id"])
                out.append(x)
        return out[:MAX_STATIONS]

    def _sync_stations(self):
        """Write a RadioExt station for each playlist (100.8, 100.9...). RadioExt reads them when the
        game starts, so new ones show up in the radio list after a restart."""
        try:
            radios = self.mod_default.parent / "radioExt" / "radios"
            if not radios.is_dir():
                return
            lists = self._station_lists()
            sig = [(x["id"], x.get("name")) for x in lists]
            if sig == self.stations_sig:
                return
            self.stations_sig = sig
            from urllib.parse import quote
            for i, x in enumerate(lists, 1):
                fm = round(100.7 + 0.1 * i, 1)
                name = " ".join(str(x.get("name") or "Playlist").split())
                if len(name) > 24:
                    name = name[:23].rstrip() + "."
                meta = {"displayName": f"{fm} {name}", "fm": fm, "volume": 1.0, "icon": "UIIcon.RadioHipHop",
                        "customIcon": {"inkAtlasPath": "", "inkAtlasPart": "", "useCustom": False},
                        "streamInfo": {"streamURL": f"http://127.0.0.1:{self.cfg['port']}{self.cfg['path']}?list={quote(x['id'], safe='')}",
                                       "isStream": True},
                        "order": []}
                d = radios / f"SHARDS_{i}"
                d.mkdir(exist_ok=True)
                f = d / "metadata.json"
                text = json.dumps(meta, indent=4)
                if not f.exists() or f.read_text(encoding="utf-8") != text:
                    f.write_text(text, encoding="utf-8")
            for d in radios.glob("SHARDS_*"):
                try:
                    n = int(d.name.split("_", 1)[1])
                except ValueError:
                    continue
                if n > len(lists):
                    (d / "metadata.json").unlink(missing_ok=True)
                    try:
                        d.rmdir()
                    except OSError:
                        pass
            log.info("playlist stations: %s", ", ".join(n for _, n in sig) or "none")
        except Exception:
            log.exception("couldn't write playlist stations")

    # ---------------------------------------------------------------- debug info (CET "Copy debug info")
    def _write_debug(self):
        def tail(path: Path, n: int) -> str:
            try:
                with open(path, "rb") as f:
                    f.seek(0, 2)
                    f.seek(max(0, f.tell() - 16000))
                    lines = f.read().decode("utf-8", "replace").splitlines()
                return "\n".join(lines[-n:])
            except OSError:
                return "(none)"
        up = int(time.monotonic() - self.started)
        lines = [
            f"engine {VERSION}, Python {sys.version.split()[0]}",
            f"engine folder: {APP_DIR}",
            f"data folder: {DATA_DIR}",
            f"CET folder: {self.mod_dir}" + ("" if self.window_ok else "  (NOT FOUND: the SHARDS window can't talk to the engine)"),
            f"running for: {up // 60} min",
            f"stream: {'live' if self.live else 'idle'}, {self.listeners} listening, encoder {'on' if self.encoder.running else 'off'}",
            f"encoder input: {self.encoder.mode}{' (Wine/Proton)' if sources.on_wine() else ''}, "
            f"last stopped: {self.enc_last_error or 'never'}",
            f"spotify login: {'yes' if self.spotify.connected else 'no'}",
            "links: " + ("; ".join(f"{x.get('name')} ({x.get('kind', 'spotify')}, {x.get('count')})" for x in self.links) or "none"),
            "stations: " + (", ".join(n for _, n in (self.stations_sig or [])) or "none"),
            f"songs looked up: {len(self.resolver.cache)}",
            "----- engine_output.txt -----",
            tail(DATA_DIR / "engine_output.txt", 15),
            "----- shards.log (last 40 lines) -----",
            tail(LOG_PATH, 40),
        ]
        text = "\n".join(lines) + "\n"
        cid = self.spotify.client_id or ""
        if len(cid) >= 8:
            text = text.replace(cid, "[hidden]")      # older logs may still have it
        if text == self.last_debug_text:
            return                                    # nothing new: no disk write
        self.last_debug_text = text
        # Also kept next to shards.log, so it can be sent even when the window folder is missing.
        for d in ([self.mod_dir] if self.window_ok else []) + [DATA_DIR]:
            try:
                (d / "debug.txt").write_text(text, encoding="utf-8")
            except OSError as e:
                log.debug("debug.txt in %s: %s", d, e)

    def _autoplay(self):
        p = self.player
        if p.queue:
            if self.paused_by_tuneout or not p.playing:
                p.resume()
        elif self.spotify.connected:
            self.status = "Loading your liked songs..."
            self.changed()
            if "liked" in self.cache:
                first = self._liked_all()          # from disk; refreshes quietly if old
            else:
                first, _ = self.spotify.liked(0)   # start on the first page right away...
            if not first and self.saved:           # Spotify unavailable: fall back to your Saved songs
                p.set_queue(list(self.saved), random.randrange(len(self.saved)), "Saved", shuffle=True)
                self.status, self.status_until = self._spotify_note(), time.monotonic() + 6.0
            elif first:
                p.set_queue(first, random.randrange(len(first)), "Liked Songs", shuffle=True)
                self.status = ""
                if "liked" not in self.cache:      # ...and mix in the rest of the library in the background
                    def more():
                        rest = [t for t in self._liked_all() if t not in first]
                        random.shuffle(rest)
                        with p.lock:
                            if p.context == "Liked Songs":
                                p.queue.extend(rest)
                        self.changed()
                    threading.Thread(target=more, daemon=True).start()
            else:
                self.status = self._spotify_note() or "No liked songs found"
        else:
            self.status = "Use Search, or add a playlist link or music folder in the CET overlay"
        self.paused_by_tuneout = False
        self.changed()

    def left(self):
        with self.lock:
            self.listeners = max(0, self.listeners - 1)
            self.last_left = time.monotonic()

    # ---------------------------------------------------------------- library (cached on disk)
    LIB_MAX_AGE = {"liked": 6 * 3600, "playlists": 12 * 3600}   # playlist songs: 24 h

    def _store(self, key: str, items: list[dict] | None):
        if not items:                 # failed or empty answers are never cached
            return
        self.cache[key] = items
        self.cache_times[key] = time.time()
        atomic_write(self.lib_path, {"lists": self.cache, "times": self.cache_times})

    def _stale(self, key: str) -> bool:
        return time.time() - self.cache_times.get(key, 0) > self.LIB_MAX_AGE.get(key, 24 * 3600)

    def _spotify_note(self) -> str:
        wait = self.spotify.blocked_for()
        if wait <= 0:
            return ""
        when = f"{wait / 3600:.0f} h" if wait >= 5400 else f"{max(1, wait / 60):.0f} min"
        return f"Spotify is resting (request limit) - back in about {when}. Search and Saved still work."

    def _cached(self, key: str, fetch, refresh=None) -> list[dict] | None:
        """Cached list right away; if it's old, refresh it quietly in the background."""
        if key in self.cache:
            if self._stale(key) and key not in self.refreshing and self.spotify.blocked_for() == 0:
                self.refreshing.add(key)

                def bg():
                    try:
                        (refresh or (lambda: self._store(key, fetch())))()
                    finally:
                        self.refreshing.discard(key)
                threading.Thread(target=bg, daemon=True).start()
            return self.cache[key]
        items = fetch()
        self._store(key, items)
        return items

    def _refresh_liked(self):
        """Add songs liked since last time: usually 1 request, not the whole library."""
        old = self.cache.get("liked") or []
        if self.cache_times.get("liked_partial"):   # only part of the library was ever saved: get it all once
            items = self.spotify.liked_all()
            if items:
                self.cache_times.pop("liked_partial", None)
                self._store("liked", items)
            return
        known = {t.get("id") for t in old[:300]}
        new, off = [], 0
        while off < 2000:
            page, _ = self.spotify.liked(off)
            if page is None:
                return
            hit = False
            for t in page:
                if t.get("id") in known:
                    hit = True
                    break
                new.append(t)
            if hit or len(page) < 50:
                break
            off += 50
        if new:
            self._store("liked", new + old)
        else:
            self.cache_times["liked"] = time.time()

    def _liked_all(self) -> list[dict]:
        return self._cached("liked", self.spotify.liked_all, self._refresh_liked) or []

    # ---------------------------------------------------------------- "For you" (Search tab before typing)
    @staticmethod
    def _norm(s: str) -> str:
        return "".join(ch for ch in (s or "").lower() if ch.isalnum())

    def _for_you(self) -> tuple[str, list[dict]]:
        """Songs like what you play: YouTube's Mix of the current song (or a recent liked one),
        minus what's already in your library. Falls back to songs by your top artists."""
        liked = self.cache.get("liked") or []
        cur = self.player.current
        seed = cur if cur and cur.get("title") else None
        if not seed and liked:
            recent = liked[:40]
            cached = [t for t in recent if self.resolver.cache.get(t.get("id") or "")]
            seed = random.choice(cached or recent)
        fy = getattr(self, "foryou", None)
        seed_key = self._norm((seed or {}).get("title", ""))
        if fy and time.time() - fy[0] < 900 and (not cur or fy[1] == seed_key):
            return fy[2], fy[3]
        items: list[dict] = []
        title = "For you"
        if seed:
            yid = self.resolver.quick_id(seed)
            if yid:
                known = {self._norm(t.get("title", "")) for t in liked}
                known.add(seed_key)
                seen = set()
                for t in self.resolver.mix(yid, 30):
                    k = self._norm(t["title"])
                    if t.get("yt") == yid or k in known or k in seen:
                        continue
                    seen.add(k)
                    items.append(t)
                title = f"For you  -  like {seed.get('title', '')}"
        if len(items) < 5 and liked:
            # fallback: your most-liked artists, shuffled
            counts: dict[str, int] = {}
            for t in liked:
                counts[t.get("artist", "")] = counts.get(t.get("artist", ""), 0) + 1
            top = set(sorted(counts, key=counts.get, reverse=True)[:6])
            pool = [t for t in liked if t.get("artist") in top]
            random.shuffle(pool)
            items, title = pool[:25], "For you  -  your top artists"
        self.foryou = (time.time(), seed_key, title, items)
        return title, items

    def _show(self, kind: str, title: str, items: list[dict], offset: int = 0, extra: dict | None = None):
        self.view_items = items
        self.view_gen += 1
        self.view_meta = {"kind": kind, "title": title, **(extra or {})}
        self._write_view(offset)

    def _write_view(self, offset: int):
        offset = max(0, min(offset, max(0, len(self.view_items) - 1)))
        self.view_seq += 1
        self.view_offset = offset
        page = self.view_items[offset:offset + PAGE]
        slim = []
        for t in page:
            row = {k: t.get(k, "") for k in ("id", "title", "artist", "album", "duration", "name", "count")}
            if t.get("name") and not t.get("title"):     # a playlist: say where it's from under its name
                row["owner"] = LINK_KIND.get(t.get("kind", ""), "") if t.get("kind") else (t.get("owner") or "")
            row["thumb"] = self.thumbs.get(self._thumb_key(t), "")
            slim.append(row)
        self._want_thumbs(offset)
        self._wwrite("view.json", {"seq": self.view_seq, **self.view_meta, "offset": offset,
                                                   "total": len(self.view_items), "items": slim})

    # ---------------------------------------------------------------- commands from the game
    def handle(self, c: dict):
        op = c.get("op")
        p = self.player
        log.info("cmd %s", {**c, "id": "[hidden]"} if c.get("op") == "client_id" else c)   # never log the Client ID
        if op in ("play", "resume"):
            p.resume() if p.queue else threading.Thread(target=self._autoplay, daemon=True).start()
        elif op == "pause":
            p.pause()
        elif op == "toggle":
            p.toggle() if p.queue else threading.Thread(target=self._autoplay, daemon=True).start()
        elif op == "next":
            p.next()
        elif op == "prev":
            p.prev()
        elif op == "open":
            threading.Thread(target=self._open, args=(c,), daemon=True).start()
        elif op == "page":
            self._write_view(int(c.get("offset", 0)))
        elif op == "pick":
            i = int(c.get("index", 0))
            kind = self.view_meta.get("kind")
            if kind == "playlists":
                if 0 <= i < len(self.view_items):
                    pl = self.view_items[i]
                    threading.Thread(target=self._open, args=({"what": "playlist", "id": pl["id"], "name": pl["name"]},), daemon=True).start()
            elif kind == "search":
                if 0 <= i < len(self.view_items):
                    p.play_now(self.view_items[i])
            elif kind == "queue":
                if p.queue:
                    p.play_index((int(self.view_meta.get("base", 0)) + i) % len(p.queue))
            elif self.view_items:
                p.set_queue(self.view_items, i, self.view_meta.get("title", ""), shuffle=bool(c.get("shuffle")))
        elif op == "shuffle_all":
            if self.view_items and self.view_meta.get("kind") in ("liked", "playlist"):
                p.set_queue(self.view_items, 0, self.view_meta.get("title", ""), shuffle=True)
        elif op == "connect":
            threading.Thread(target=self._connect, daemon=True).start()
        elif op == "client_id":
            self._set_client_id(str(c.get("id") or ""))
        elif op == "add_link":
            threading.Thread(target=self._add_link, args=(str(c.get("url") or ""),), daemon=True).start()
        elif op == "remove_link":
            self.links = [x for x in self.links if x["id"] != c.get("id")]
            atomic_write(DATA_DIR / "links.json", self.links)
            self._sync_stations()
            self.status, self.status_until = "Playlist removed", time.monotonic() + 3.0
        elif op == "disconnect":
            self.spotify.token = None
            (DATA_DIR / "tokens.json").unlink(missing_ok=True)
            self.status, self.status_until = "Spotify disconnected", time.monotonic() + 3.0
        elif op == "repeat":
            p.repeat_one = not p.repeat_one
            self.status, self.status_until = ("Repeat on" if p.repeat_one else "Repeat off"), time.monotonic() + 2.0
        elif op == "shuffle":
            p.set_shuffle(not p.shuffle)
            self.status, self.status_until = ("Shuffle on" if p.shuffle else "Shuffle off"), time.monotonic() + 2.0
        elif op == "save":
            i = c.get("index")
            if i is not None and self.view_meta.get("kind") in ("liked", "playlist", "search", "saved", "queue"):
                i = int(i)
                if self.view_meta.get("kind") == "queue" and p.queue:
                    t = p.queue[(int(self.view_meta.get("base", 0)) + i) % len(p.queue)]
                else:
                    t = self.view_items[i] if 0 <= i < len(self.view_items) else None
            else:
                t = p.current
            self.toggle_saved(t)
        elif op == "muffle":
            p.set_muffle(bool(c.get("on")))
        self.changed()

    def _open(self, c: dict):
        what = c.get("what")
        self.status = "Loading..."
        self.changed()
        try:
            if what == "liked":
                if not self.spotify.connected:
                    self._show("info", "Liked Songs", [], extra={"message": "Liked Songs needs a Spotify login, which is optional. Paste playlist links or add a music folder in the CET overlay (SHARDS window) instead, and press V to save songs to Saved."})
                else:
                    items = self._liked_all()
                    self._show("liked", "Liked Songs", items,
                               extra={"message": self._spotify_note() or "Couldn't load your liked songs right now."})
            elif what == "playlists":
                mine = (self._cached("playlists", self.spotify.playlists) or []) if self.spotify.connected else []
                have = {x["id"] for x in mine}
                items = [x for x in self.links if x["id"] not in have] + mine
                self._show("playlists", "Playlists", items,
                           extra={"message": (self._spotify_note() if self.spotify.connected else "") or "Open the CET overlay (SHARDS window) and paste a playlist link (Spotify, YouTube Music, SoundCloud, Apple Music, Deezer) or a music folder on your PC. No login needed."})
            elif what == "playlist":
                items, msg = self._playlist_items(c)
                self._show("playlist", c.get("name") or "Playlist", items, extra={"message": msg})
            elif what == "search":
                q = (c.get("q") or "").strip()
                if not q:
                    title, items = self._for_you()
                    self._show("search", title, items, extra={"query": "", "foryou": True,
                               "message": "Play a few songs and suggestions will show up here."})
                if q:
                    results = (self.spotify.search(q, 10) or []) if self.spotify.connected else []
                    if not results:
                        results = self.resolver.search(q, 10)
                    self._show("search", f'"{q}"', results, extra={"query": q})
            elif what == "queue":
                q, i = list(self.player.queue), self.player.index
                upnext = (q[i + 1:] + q[:max(0, i)])[:200] if q else []
                self._show("queue", "Up next", upnext, extra={"base": i + 1})
            elif what == "saved":
                self._show("saved", "Saved", list(self.saved))
            elif what == "refresh":
                self.cache_times.clear()           # lists refresh (cheaply) next time they're opened
        finally:
            if self.status == "Loading...":
                self.status = ""
            self.changed()

    def _playlist_items(self, c: dict) -> tuple[list[dict], str]:
        """Songs of a playlist (Spotify, a pasted link or a folder) and a message if there are none."""
        key = "pl:" + c["id"]
        pl = next((p for p in self.cache.get("playlists") or [] if p.get("id") == c["id"]), {})
        linked = next((x for x in self.links if x["id"] == c["id"]), None)
        kind = (linked or {}).get("kind", "spotify")
        if linked and (kind != "spotify" or not self.spotify.connected):
            if kind == "folder":
                self.cache_times[key] = 0           # show it now, pick up new files in the background
            items = self._cached(key, lambda: sources.load(kind, linked.get("key") or c["id"], log, {}, self.folders)) or []
            msg = ("No music files found in this folder." if kind == "folder" else
                   "Couldn't load this playlist. Check it's public, or try again in a moment.")
            if kind == "spotify" and len(items) >= 100:
                self.status, self.status_until = "First 100 songs (Spotify limit for links)", time.monotonic() + 7.0
        elif pl and not pl.get("count"):
            items, msg = [], "This playlist is empty."
        else:
            got = self._cached(key, lambda: self.spotify.playlist_tracks(c["id"]))
            items = got or []
            msg = self._spotify_note() or (
                "This playlist is empty." if got is not None else
                "Couldn't load this playlist right now. Try again in a moment."
                if self.spotify.last_status not in (401, 403) else
                "Spotify only shares this playlist's songs with its owner (it's private). "
                "Tip: in Spotify, add its songs to a playlist of your own and they'll show up here.")
            listed = int(pl.get("count") or 0)
            if items and listed > len(items) + 5 and len(items) >= 70:
                self.status = f"First {len(items)} of {listed} songs (Spotify limit)"
                self.status_until = time.monotonic() + 7.0
        return items, msg

    def _load_links(self) -> list[dict]:
        try:
            got = json.loads((DATA_DIR / "links.json").read_text(encoding="utf-8"))
            return [x for x in got if isinstance(x, dict) and x.get("id")]
        except Exception:
            return []

    def _add_link(self, text: str):
        """Playlist from a pasted link (Spotify, YouTube Music, SoundCloud, Apple Music, Deezer) or a
        music folder on this PC. No logins."""
        def say(msg: str, secs: float = 6.0):
            self.status, self.status_until = msg, time.monotonic() + secs
            self.changed()

        got = sources.parse(text)
        if not got:
            return say("That isn't a playlist link or a folder. Try a Spotify, YouTube Music, SoundCloud, "
                       "Apple Music or Deezer link, or a folder like C:\\Users\\you\\Music", 8.0)
        kind, key = got
        if kind == "badfolder":
            return say("Can't find that folder: " + key)
        if kind == "bandcamp":
            return say("Bandcamp doesn't let apps read its pages. Download your Bandcamp music and add "
                       "that folder here instead (paste the folder path).", 10.0)
        say("Reading your music folder..." if kind == "folder" else "Loading playlist...", 120.0)
        info: dict = {}
        songs = sources.load(kind, key, log, info, self.folders,
                             progress=lambda d, n: say(f"Reading your music folder... {d}/{n}", 60.0))
        if not songs:
            return say("No music files found in that folder." if kind == "folder" else
                       "Couldn't read that playlist. Is it public?")
        lid = sources.link_id(kind, key)
        entry = {"id": lid, "name": info.get("name") or "Playlist", "count": len(songs),
                 "art": info.get("art", ""), "owner": "folder" if kind == "folder" else "link",
                 "kind": kind, "key": key}
        self.links = [entry] + [x for x in self.links if x["id"] != lid]
        atomic_write(DATA_DIR / "links.json", self.links)
        self._store("pl:" + lid, songs)
        log.info("link added %s %s %d songs", kind, lid, len(songs))
        self._sync_stations()
        on_radio = any(x["id"] == lid for x in self._station_lists())
        say(f'Added "{entry["name"]}" ({len(songs)} songs)' +
            (". It gets its own radio station next time you start the game." if on_radio else ""), 7.0)
        if self.view_meta.get("kind") == "playlists" or self.view_meta.get("kind") == "info" and self.view_meta.get("title") == "Playlists":
            self._open({"what": "playlists"})
        self.changed()

    def _set_client_id(self, cid: str):
        """One-time setup from the CET window: remember the player's own Spotify app id."""
        cid = "".join(ch for ch in cid.strip() if ch.isalnum())
        if len(cid) != 32:
            self.status, self.status_until = "That Client ID doesn't look right (32 letters/numbers)", time.monotonic() + 5.0
            return
        try:
            saved = json.loads(CONFIG_PATH.read_text(encoding="utf-8-sig")) if CONFIG_PATH.exists() else {}
        except Exception:
            saved = {}
        saved["spotify_client_id"] = cid
        atomic_write(CONFIG_PATH, saved)
        self.cfg["spotify_client_id"] = cid
        self.spotify.client_id = cid
        log.info("spotify client id saved")

    def _connect(self):
        if not self.spotify.client_id:
            self.status, self.status_until = "Paste your Spotify Client ID first (CET overlay)", time.monotonic() + 5.0
            self.changed()
            return
        self.status = "Finish connecting in your browser"
        self.changed()
        ok = self.spotify.connect()
        if ok:                                     # maybe a different account: drop the old library
            self.cache.clear()
            self.cache_times.clear()
            self.lib_path.unlink(missing_ok=True)
        self.status = "Spotify connected" if ok else "Spotify connection cancelled"
        self.changed()

    def poll_cmds(self):
        if not self.window_ok:
            return
        path = self.mod_dir / "cmd.json"
        try:
            stt = os.stat(path)
        except OSError:
            return
        sig = (stt.st_mtime_ns, stt.st_size)
        if sig == self.cmd_sig:
            return            # unchanged since last read: one stat call, no file read
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return  # half-written; try again next tick (sig not stored, so it's read again)
        self.cmd_sig = sig
        self.last_cmd_at = time.monotonic()
        mtime = stt.st_mtime
        epoch = data.get("epoch")
        cmds = sorted(data.get("cmds", []), key=lambda c: c.get("n", 0))
        if self.cmd_epoch is None and cmds:
            # Helper just (re)started mid-game: the file still lists earlier presses. Never replay them;
            # only the newest one counts, and only if it was written after we started.
            self.cmd_epoch = epoch
            self.last_cmd = cmds[-1].get("n", 0) - (1 if mtime >= self.started_at else 0)
        elif epoch != self.cmd_epoch:   # game (re)started: its command counter restarted too
            self.cmd_epoch = epoch
            self.last_cmd = -1
        for c in cmds:
            if c.get("n", -1) > self.last_cmd:
                self.last_cmd = c["n"]
                try:
                    self.handle(c)
                except Exception as e:
                    log.exception("command failed: %s", e)

    # ---------------------------------------------------------------- loop
    def tick(self):
        with self.lock:
            if self.live and self.listeners == 0 and time.monotonic() - self.last_left > self.cfg["idle_pause_seconds"]:
                # Game tuned out (other station, left the car, menus): pause like an iPod, stop streaming.
                if self.player.playing:
                    self.player.pause()
                    self.paused_by_tuneout = True
                self.live = False
                self.player.set_hold(True)
                self.encoder.stop()
                log.info("IDLE")
            if self.live and not self.encoder.running and time.monotonic() >= self.enc_retry_at:
                if self.encoder.proc is not None:            # stopped on its own (not by us)
                    why = self.encoder.died()
                    self.enc_last_error = why
                    log.warning("encoder died (%s); restarting", why)
                    was = self.encoder.mode
                    if self.encoder.quick_deaths >= 2 and self.encoder.switch_mode():
                        log.warning("encoder keeps stopping when fed through a %s; switching to a %s", was,
                                    "local socket" if self.encoder.mode == "socket" else "pipe")
                        self.encoder.quick_deaths = 0
                        self.player.input_mode = self.encoder.mode   # songs are fed the same way
                    elif self.encoder.quick_deaths >= 3:
                        # Keeps dying right after starting: don't spin. Say so, and try again in a bit.
                        log.warning("encoder stopped 3 times in a row right after starting; waiting 20 s")
                        self.status, self.status_until = ENCODER_NOTE, time.monotonic() + 20.0
                        self.dirty = True
                        self.encoder.quick_deaths = 0
                        self.encoder.proc = None
                        self.enc_retry_at = time.monotonic() + 20.0
                if time.monotonic() >= self.enc_retry_at:
                    self.encoder.start()
        self.poll_cmds()
        now = time.monotonic()
        if self.status_until and now > self.status_until:   # short messages like "Saved" fade after 2 s
            self.status_until = 0.0
            self.status = ""
            self.dirty = True
        # Playing, but the game never connected to the stream: no sound, and nothing said why.
        # Usually RadioExt (or its RED4ext part) is missing or old, or another radio mod is in the way.
        if self.player.playing and not self.live:
            if not self.no_game_since:
                self.no_game_since = now
            elif now - self.no_game_since > 10.0:
                if not self.no_game_warned:
                    self.no_game_warned = True
                    log.warning("playing for 10 s but the game never connected to the stream "
                                "(RadioExt missing/outdated, or another radio mod blocking it?)")
                    self.dirty = True
                if not self.status:
                    self.dirty = True
                if not self.status or self.status == NO_GAME_NOTE:
                    self.status, self.status_until = NO_GAME_NOTE, now + 3.0
        else:
            self.no_game_since = 0.0
            self.no_game_warned = False
        self._art_tick(self.player.current)
        if not self.window_ok and now - self.window_checked > 10.0:
            self._locate_window()
        if now - self.last_debug > 20.0:
            self.last_debug = now
            if self.window_ok and not (self.mod_dir / "init.lua").is_file():
                self._locate_window()            # folder moved or removed while the game runs
            self._sync_stations()
            if self.thumbs_dirty:
                self.thumbs_dirty = 0
                atomic_write(self.thumbs_path, dict(self.thumbs))
            try:
                self._write_debug()
            except Exception as e:
                log.warning("couldn't write debug.txt: %s", e)
        if self.player.playing and now - self.last_state > 2.0:
            self.dirty = True   # re-syncs the device's progress bar (it moves the bar on its own in between)
        elif now - self.last_state > 3.0:
            self.dirty = True   # heartbeat: lets the game see the engine is alive even when idle
        if self.dirty:
            self.dirty = False
            self.last_state = now
            self.state_seq += 1
            snap = self.player.snapshot()
            self._wwrite("state.json", {
                "seq": self.state_seq, "label": label(snap["track"]) or self.status or "SHARDS",
                "status": self.status, "connected": self.spotify.connected, "live": self.live,
                "has_client": bool(self.spotify.client_id), "links": [{"id": x["id"], "name": x["name"], "count": x["count"], "kind": x.get("kind", "spotify")} for x in self.links], "redirect": self.cfg["spotify_redirect"],
                "saved": self.is_saved(snap["track"]), "artkey": self.art_key, **snap})

    def interval(self) -> float:
        """Main loop period: quick while the game listens or the window is in use, relaxed otherwise."""
        return 0.1 if self.live or time.monotonic() - self.last_cmd_at < 30.0 else 0.25

    # ---------------------------------------------------------------- little row covers
    @staticmethod
    def _thumb_key(t: dict) -> str:
        return ("pl:" if t.get("name") and not t.get("title") else "") + (t.get("id") or "")

    def _thumb_url(self, t: dict) -> str:
        if t.get("art"):
            return t["art"]
        if t.get("file"):
            return "file:" + t["file"] + ("" if t.get("pic", True) else "|nopic")
        yt = t.get("yt") or self.resolver.cache.get(t.get("id") or "")
        if isinstance(yt, dict):
            yt = yt.get("id")
        if isinstance(yt, str) and yt.startswith("sc:"):     # came from SoundCloud: no YouTube cover
            return ""
        return f"https://i.ytimg.com/vi/{yt}/mqdefault.jpg" if yt else ""

    def _want_thumbs(self, offset: int):
        """Fill in row covers for the page being shown, in the background (visible rows first)."""
        if self.thumb_busy:
            return
        todo = [t for t in self.view_items[offset:offset + PAGE]
                if self._thumb_key(t) and self._thumb_key(t) not in self.thumbs and self._thumb_url(t)]
        if not todo:
            return
        self.thumb_busy = True
        threading.Thread(target=self._thumb_worker, args=(todo, offset, self.view_gen), daemon=True).start()

    def _thumb_worker(self, todo: list[dict], offset: int, gen: int):
        made = 0
        try:
            for t in todo:
                if self.view_offset != offset or self.view_gen != gen:
                    break                       # the player moved to another list / page
                hx = self._cover_hex(self._thumb_url(t), THUMB_N)
                self.thumbs[self._thumb_key(t)] = hx   # "" = no picture; don't try again
                made += 1
                if made % 6 == 0 and self.view_gen == gen:
                    self._write_view(offset)
            if made % 6 and self.view_gen == gen and self.view_offset == offset:
                self._write_view(offset)
            if made:
                while len(self.thumbs) > 8000:
                    self.thumbs.pop(next(iter(self.thumbs)))
                self.thumbs_dirty = 1         # saved by the main loop at most every 20 s (it's a big file)
        except Exception as e:
            log.warning("row covers: %s", e)
        finally:
            self.thumb_busy = False
        if self.view_gen != gen or self.view_offset != offset:
            self._want_thumbs(self.view_offset)    # the player moved on meanwhile

    def _cover_hex(self, url: str, n: int) -> str:
        """Download a picture and shrink its centre square to n x n colours (hex rgb, row by row)."""
        import urllib.request
        bad = self.__dict__.setdefault("cover_bad", set())
        if url in bad:                      # failed before: don't retry (and re-log) every second
            return ""
        out = self._cover_hex_try(url, n)
        if not out:
            bad.add(url)
            if len(bad) > 2000:
                bad.clear()
        return out

    def _cover_hex_try(self, url: str, n: int) -> str:
        import urllib.request
        if url.startswith("file:"):
            path, _, flag = url[5:].partition("|")
            data = self.folders.cover_bytes({"file": path, "pic": flag != "nopic"})
            if not data:
                return ""
        else:
            try:
                with urllib.request.urlopen(url, timeout=8) as r:
                    data = r.read()
            except Exception as e:
                log.warning("cover download failed: %s", e)
                return ""
        try:
            import io
            from PIL import Image
            im = Image.open(io.BytesIO(data)).convert("RGB")
            w, h = im.size
            side = min(w, h)
            im = im.crop(((w - side) // 2, (h - side) // 2, (w + side) // 2, (h + side) // 2))
            return im.resize((n, n), Image.Resampling.BOX).tobytes().hex()
        except ImportError:
            pass
        except Exception as e:
            log.warning("cover decode failed: %s", e)
            return ""
        try:
            out = subprocess.run(
                [self.player.ffmpeg, "-hide_banner", "-loglevel", "error", "-i", "pipe:0",
                 "-vf", f"crop='min(iw,ih)':'min(iw,ih)',scale={n}:{n}:flags=area",
                 "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
                input=data, capture_output=True, timeout=15, creationflags=NO_WINDOW | 0x4000)
            if len(out.stdout) == n * n * 3:
                return out.stdout.hex()
        except Exception as e:
            log.warning("cover decode failed: %s", e)
        return ""

    def _art_tick(self, track: dict | None):
        key = (track or {}).get("id") or ""
        if key == self.art_want:
            return
        self.art_want = key
        if not key:
            return
        threading.Thread(target=self._fetch_art, args=(dict(track), key), daemon=True).start()

    def _fetch_art(self, t: dict, key: str):
        px = self.art_cache.get(key)
        if px is None:
            px = self._art_pixels(t)
            if px:
                self.art_cache[key] = px
            while len(self.art_cache) > 300:
                self.art_cache.pop(next(iter(self.art_cache)))
        if key != self.art_want:
            return
        self._wwrite("art.json", {"key": key, "n": ART_N, "px": px})
        self.art_key = key
        self.dirty = True

    def _art_pixels(self, t: dict) -> str:
        """The big cover: Spotify's image server (not the API - no request limit) or the YouTube thumbnail."""
        url = self._thumb_url(t)
        if not url:
            time.sleep(6)             # not looked up on YouTube yet: give the player a moment
            url = self._thumb_url(t)
        return self._cover_hex(url, ART_N) if url else ""

    def shutdown(self):
        self.player.pause()
        self.encoder.stop()


def make_handler(st: Station):
    cfg = st.cfg

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *args):
            pass

        def do_GET(self):
            if self.path.split("?")[0] != cfg["path"]:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "audio/mpeg")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("icy-name", "SHARDS")
            self.end_headers()
            enc = st.encoder
            q: deque = deque()
            log.info("game tuned in")
            try:
                from urllib.parse import parse_qs, urlsplit
                st.joined((parse_qs(urlsplit(self.path).query).get("list") or [None])[0])
                with enc.cond:
                    q.extend(enc.recent)
                    enc.clients.append(q)
                while True:
                    with enc.cond:
                        if not q:
                            enc.cond.wait(0.5)
                        data = b"".join(q)
                        q.clear()
                    if data:
                        self.wfile.write(data)
                        self.wfile.flush()
                        time.sleep(0.06)    # send in ~60 ms batches, not one write per MP3 frame
            except (ConnectionError, OSError):
                pass
            except Exception:
                log.exception("stream handler crashed")
            finally:
                with enc.cond:
                    enc.clients[:] = [c for c in enc.clients if c is not q]
                st.left()
                log.info("game tuned out")

    return Handler


def main():
    handler = logging.handlers.RotatingFileHandler(LOG_PATH, maxBytes=512_000, backupCount=1, encoding="utf-8")
    logging.basicConfig(level=logging.INFO, handlers=[handler], format="%(asctime)s %(levelname)s %(message)s")
    cfg = load_config()

    argv = getattr(sys, "argv", None) or []
    if len(argv) > 1 and argv[1] == "connect":
        logging.getLogger().addHandler(logging.StreamHandler(sys.stdout))
        ok = Spotify(cfg["spotify_client_id"], cfg["spotify_redirect"], DATA_DIR / "tokens.json", log).connect()
        print("connected" if ok else "not connected")
        return

    try:
        server = ThreadingHTTPServer(("127.0.0.1", int(cfg["port"])), BaseHTTPRequestHandler)
    except OSError as e:
        log.warning("can't use port %s (%s): another copy of SHARDS, or another program, is using it. "
                    "SHARDS stays off for this game session.", cfg["port"], e)
        engine_off(cfg, f"port {cfg['port']} is used by another program (or a second copy of SHARDS). "
                        "Close it, or remove the extra SHARDS folder, and restart the game.")
        return
    log.info("SHARDS engine %s starting (game folder: %s)", VERSION, GAME_DIR)
    try:
        st = Station(cfg)
    except Exception as e:
        log.exception("SHARDS engine couldn't start")
        engine_off(cfg, f"it couldn't start ({e.__class__.__name__}: {e}). Copy debug info and post it on Nexus.")
        raise
    server.RequestHandlerClass = make_handler(st)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True, name="http").start()
    log.info("SHARDS ready on http://127.0.0.1:%s%s", cfg["port"], cfg["path"])
    try:
        while True:
            try:
                st.tick()
            except Exception:
                log.exception("engine loop error")     # one bad tick must never stop the engine
                time.sleep(1.0)
            time.sleep(st.interval())
    except KeyboardInterrupt:
        pass
    finally:
        st.shutdown()


if __name__ == "__main__":
    main()
