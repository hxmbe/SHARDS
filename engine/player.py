"""SHARDS player: a queue of songs, played one after another into one continuous radio stream.

Songs come from Spotify lists (title/artist only) or YouTube search. When a song plays we look it
up on YouTube with yt-dlp, decode it with ffmpeg, and feed the audio in real time into a single
MP3 encoder that the game listens to. Between songs / while paused we feed silence, so the game's
radio stream never drops.
"""
from __future__ import annotations

import json
import os
import random
import re
import socket
import subprocess
import threading
import time
from collections import deque
from pathlib import Path

RATE, CH, BPS = 48000, 2, 4           # float32 stereo 48 kHz
FRAME_BYTES = CH * BPS
CHUNK_SEC = 0.04                      # the audio clock hands over 40 ms at a time
LINK_TRIES = 4                        # how many YouTube links to try per song when they get refused
READY_MAX_AGE = 45 * 60               # YouTube stream links expire after a few hours; stay well inside that
NO_WINDOW = 0x08000000
LOW = 0x00004000                      # BELOW_NORMAL_PRIORITY_CLASS: helpers that are never in a hurry


class Muffler:
    """'Heard through a wall' effect for menus / quickhacking: a low-pass filter faded in and out.

    Same sound as a 2nd-order Butterworth low-pass, done with numpy only (no scipy): the filter's
    impulse response is computed once and applied by convolution, carrying the input tail across chunks.
    """

    FADE_SEC = 0.25
    TAPS = 384                    # ~8 ms; the response has decayed to ~1e-9 by then

    def __init__(self, cutoff_hz: float = 900.0):
        import math
        import numpy as np
        self.np = np
        k = math.tan(math.pi * cutoff_hz / RATE)
        q = 1 / math.sqrt(2)
        n = 1 / (1 + k / q + k * k)
        b0 = k * k * n
        b1, b2 = 2 * b0, b0
        a1, a2 = 2 * (k * k - 1) * n, (1 - k / q + k * k) * n
        h = np.zeros(self.TAPS)
        x1 = x2 = y1 = y2 = 0.0
        for i in range(self.TAPS):                  # impulse response of the biquad
            x0 = 1.0 if i == 0 else 0.0
            y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            h[i] = y0
            x2, x1, y2, y1 = x1, x0, y1, y0
        self.h = h
        self.H: dict[int, object] = {}       # filter spectrum per FFT size
        self.tail = np.zeros((self.TAPS - 1, CH))
        self.mix = 0.0       # 0 = clear, 1 = fully muffled
        self.target = 0.0

    def _filter(self, x):
        """Same result as np.convolve(buf, h, "valid") per channel, done with one FFT (much cheaper)."""
        np = self.np
        buf = np.concatenate([self.tail, x])
        self.tail = buf[-(self.TAPS - 1):]
        size = 1 << (len(buf) + self.TAPS - 2).bit_length()
        H = self.H.get(size)
        if H is None:
            H = self.H[size] = np.fft.rfft(self.h, size)[:, None]
        y = np.fft.irfft(np.fft.rfft(buf, size, axis=0) * H, size, axis=0)
        return y[self.TAPS - 1:self.TAPS - 1 + len(x)]

    def process(self, data: bytes) -> bytes:
        np = self.np
        if self.mix == 0.0 and self.target == 0.0:
            self.tail[:] = 0.0
            return data
        x = np.frombuffer(data, dtype=np.float32).reshape(-1, CH).astype(np.float64)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        y = self._filter(x)
        if not np.isfinite(y).all():          # one bad value would stick in the filter's memory: start clean
            self.tail[:] = 0.0
            y = x
        step = len(x) / (RATE * self.FADE_SEC)
        new = min(self.target, self.mix + step) if self.target > self.mix else max(self.target, self.mix - step)
        ramp = np.linspace(self.mix, new, len(x))[:, None]
        self.mix = new
        out = x * (1.0 - ramp) + y * ramp * 1.15     # small make-up gain: muffled, not quieter
        return np.clip(out, -1.0, 1.0).astype(np.float32).tobytes()


class Resolver:
    """Find a playable YouTube audio URL for a song (cached by song id)."""

    def __init__(self, cache_path: Path, log):
        self.cache_path = cache_path
        self.log = log
        self.lock = threading.Lock()
        self.ready: dict[str, tuple[dict, float]] = {}   # song key -> (stream source, time looked up)
        try:
            self.cache = json.loads(cache_path.read_text(encoding="utf-8"))
        except Exception:
            self.cache = {}

    def _ydl(self):
        import yt_dlp
        return yt_dlp.YoutubeDL({"format": "bestaudio/best", "quiet": True, "no_warnings": True,
                                 "noplaylist": True, "skip_download": True, "extract_flat": False})

    @staticmethod
    def _rkey(track: dict) -> str:
        return track.get("yt") or track.get("id") or f"{track.get('artist')}|{track.get('title')}"

    def resolve(self, track: dict) -> dict | None:
        """Return {"url", "headers"} for streaming, or None. Uses a looked-up-ahead source if fresh."""
        with self.lock:
            hit = self.ready.pop(self._rkey(track), None)
        if hit and time.time() - hit[1] < READY_MAX_AGE:
            return hit[0]
        return self._resolve(track)

    def prepare(self, track: dict):
        """Look a song up ahead of time so it can start right away later."""
        k = self._rkey(track)
        with self.lock:
            hit = self.ready.get(k)
            if hit and time.time() - hit[1] < READY_MAX_AGE:
                return
        src = self._resolve(track)
        if src:
            with self.lock:
                self.ready[k] = (src, time.time())
                while len(self.ready) > 8:
                    self.ready.pop(next(iter(self.ready)))

    def _resolve(self, track: dict) -> dict | None:
        if track.get("file"):                        # a song on this PC
            return {"file": track["file"]} if Path(track["file"]).exists() else None
        if track.get("page"):                        # SoundCloud etc.: play from the site itself
            try:
                import yt_dlp
                with yt_dlp.YoutubeDL({"format": "bestaudio[protocol^=http]/bestaudio/best", "quiet": True,
                                       "no_warnings": True, "noplaylist": True, "skip_download": True}) as ydl:
                    info = ydl.extract_info(track["page"], download=False)
                src = {"url": info["url"], "headers": info.get("http_headers") or {}}
                if "m3u8" in (info.get("protocol") or ""):
                    src["hls"] = True
                return src
            except Exception as e:
                self.log.warning("couldn't play %s: %s", track.get("page"), e)
                return None
        key = track.get("yt") or self.cache.get(track.get("id") or "")
        if isinstance(key, str) and key.startswith("sc:"):            # found on SoundCloud before
            src = self._resolve({"page": key[3:]})
            if src:
                return src
            key = None
        info = None
        try:
            with self._ydl() as ydl:
                if key:
                    try:
                        info = ydl.extract_info(f"https://www.youtube.com/watch?v={key}", download=False)
                    except Exception as e:                            # video taken down: look again
                        self.log.info("YouTube video %s is gone (%s), searching again", key, e)
                        info = None
                if not info and (track.get("title") or "").strip():
                    info = self._search_best(ydl, track)
                    if info and track.get("id"):
                        self._remember(track["id"], info["id"])
        except Exception as e:
            self.log.warning("resolve failed for %s - %s: %s", track.get("artist"), track.get("title"), e)
        if info:
            return self._working_link(info)
        return self._soundcloud(track)

    @staticmethod
    def _refused(src: dict) -> bool:
        """True if YouTube says no (403) to this link. Any other trouble is left to the download itself.
        Checks the END of the song: bad links often play the first 1 MB (about a minute), then get refused."""
        import urllib.error
        import urllib.request

        def total_after(first: int) -> int:
            """Ask for 2 bytes; returns the full size if the server says."""
            req = urllib.request.Request(src["url"], headers={**src["headers"], "Range": f"bytes={first}-{first + 1}"})
            with urllib.request.urlopen(req, timeout=6) as r:
                r.read(2)
                size = (r.headers.get("Content-Range") or "").rsplit("/", 1)[-1]
            return int(size) if size.isdigit() else 0

        try:
            size = src.get("size") or total_after(0)
            if size > 2:
                total_after(size - 2)
            return False
        except urllib.error.HTTPError as e:
            return e.code == 403
        except Exception:
            return False

    @staticmethod
    def _source(info: dict) -> dict:
        return {"url": info["url"], "headers": info.get("http_headers") or {}, "size": info.get("filesize") or 0}

    def _working_link(self, info: dict) -> dict:
        """YouTube hands out links at random that are refused, from the start or after about a minute
        (since Dec 2026). A refused link stays refused, but one from a new session (a new _ydl) usually
        works: test it here, before the song is due."""
        src = self._source(info)
        for _ in range(LINK_TRIES - 1):
            if not info.get("id") or not self._refused(src):
                break
            self.log.info("YouTube gave a dead link for %s, asking for another", info.get("title") or info["id"])
            try:
                with self._ydl() as ydl:
                    new = ydl.extract_info(f"https://www.youtube.com/watch?v={info['id']}", download=False)
                src = self._source(new)
            except Exception as e:
                self.log.info("couldn't get another link: %s", e)
                break
        return src

    def _remember(self, song_id: str, where: str):
        with self.lock:
            self.cache[song_id] = where
            try:       # write-then-rename: a crash mid-write can't wipe every song already looked up
                tmp = self.cache_path.with_name(self.cache_path.name + ".tmp")
                tmp.write_text(json.dumps(self.cache), encoding="utf-8")
                os.replace(tmp, self.cache_path)
            except OSError as e:
                self.log.warning("couldn't save the song lookup cache: %s", e)

    def _soundcloud(self, track: dict) -> dict | None:
        """Backup when YouTube doesn't have the song (taken down, region locked, small bands).
        Strict: the title has to match, plus the artist or the length, so it never plays a random song."""
        import re
        import yt_dlp
        title, artist = (track.get("title") or "").strip(), (track.get("artist") or "").strip()
        if not title:
            return None
        norm = lambda s: re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()
        t, a, want = norm(title), norm(artist), track.get("duration") or 0
        try:
            with yt_dlp.YoutubeDL({"quiet": True, "no_warnings": True, "extract_flat": True,
                                   "skip_download": True}) as ydl:
                res = ydl.extract_info(f"scsearch8:{artist} {title}", download=False)
        except Exception as e:
            self.log.info("SoundCloud search failed for %s - %s: %s", artist, title, e)
            return None
        best, best_score = None, -1e9
        for e in res.get("entries") or []:
            if not e or not e.get("webpage_url"):
                continue
            et, up, d = norm(e.get("title") or ""), norm(e.get("uploader") or ""), e.get("duration") or 0
            if t not in et:
                continue
            artist_ok = bool(a) and (a in et or a in up or up in a)
            length_ok = bool(want and d) and abs(d - want) <= 8
            if not (artist_ok or length_ok):
                continue
            s = (3 if artist_ok else 0) + (3 if length_ok else 0) - (abs(d - want) / 10 if want and d else 0)
            for bad in ("remix", "cover", "live", "nightcore", "slowed", "sped up", "mix)"):
                if bad in et and bad not in t:
                    s -= 4
            if s > best_score:
                best, best_score = e, s
        if not best:
            self.log.info("not on YouTube or SoundCloud: %s - %s", artist, title)
            return None
        self.log.info("YouTube didn't have %s - %s, playing it from SoundCloud", artist, title)
        src = self._resolve({"page": best["webpage_url"]})
        if src and track.get("id"):
            self._remember(track["id"], "sc:" + best["webpage_url"])
        return src

    @staticmethod
    def _queries(track: dict) -> list[str]:
        """Search queries to try, best first.

        YouTube returns nothing to signed-out apps when a query has swear words in it, and a word
        starting with '-' means "exclude this word". So: strip symbols, then mask swear words, then
        fall back to the title alone (the song-length check still picks the right video).
        """
        import re
        artist, title = track.get("artist", "") or "", track.get("title", "") or ""

        def clean(s: str) -> str:
            s = re.sub(r"[\-\+\(\)\[\]\{\}\"|:;!?*#&/\\~_.,]+", " ", s)
            return re.sub(r"\s+", " ", s).strip()

        def mask(s: str) -> str:
            swear = r"\b(f+u+c+k\w*|sh+i+t\w*|b+i+t+c+h\w*|d+i+c+k\w*|c+o+c+k\w*|p+u+s+s+y\w*|c+u+n+t\w*|n+i+g+\w*|wh+o+r+e\w*|s+l+u+t\w*|f+a+g+\w*|a+s+s+h+o+l+e\w*|m+o+t+h+e+r+f+\w*)"
            return re.sub(swear, lambda m: m.group(0)[0] + re.sub(r"[aeiouAEIOU]", "", m.group(0)[1:]), s, flags=re.I)

        a, t = clean(artist), clean(title)
        out = []
        for q in (f"{a} {t} audio", f"{a} {t}", mask(f"{a} {t}"), mask(f"{t} {a}"), mask(t)):
            q = q.strip()
            if len(q) >= 3 and q not in out:
                out.append(q)
        return out

    def _search_best(self, ydl, track: dict) -> dict | None:
        entries = []
        for q in self._queries(track):
            res = ydl.extract_info(f"ytsearch5:{q}", download=False, process=False)
            entries = [e for e in (res.get("entries") or []) if e]
            if entries:
                break
        if not entries:
            self.log.info("no YouTube results for %s - %s", track.get("artist"), track.get("title"))
            return None
        want = track.get("duration") or 0
        title_l = track.get("title", "").lower()

        def score(e):
            s = 0.0
            d = e.get("duration") or 0
            if want and d:
                s -= abs(d - want) / 5.0             # closest length wins (skips long music-video intros)
            t = (e.get("title") or "").lower()
            if title_l and title_l in t:
                s += 3
            for bad in ("live", "cover", "remix", "8d", "slowed", "sped up", "nightcore", "1 hour", "10 hours"):
                if bad in t and bad not in title_l:
                    s -= 4
            return s

        entries.sort(key=score, reverse=True)
        for e in entries[:3]:
            try:
                return ydl.extract_info(f"https://www.youtube.com/watch?v={e['id']}", download=False)
            except Exception:
                continue
        return None

    @staticmethod
    def _clean(title: str, channel: str) -> tuple[str, str]:
        """'Artist - Song (Official Video)' -> ('Song', 'Artist')."""
        import re
        t = re.sub(r"\s*[\(\[][^\)\]]*(official|video|audio|lyric|visuali[sz]er|hd|4k|mv|m/v)[^\)\]]*[\)\]]", "", title, flags=re.I)
        t = re.sub(r"\s*\|.*$", "", t).strip()
        artist = re.sub(r"\s+and \d+ more$", "", channel or "", flags=re.I)
        artist = re.sub(r"\s*(- topic|vevo|official)\s*$", "", artist, flags=re.I).strip()
        if " - " in t:
            a, b = t.split(" - ", 1)
            m = re.match(r"(.+?)\s+by\s+(.+)$", b, flags=re.I)
            if m:                                   # 'GAME SOUNDTRACK - SONG by ARTIST'
                return m.group(1).strip(), m.group(2).strip()
            return b.strip(), a.strip()
        return t, artist

    def mix(self, yt_id: str, limit=25) -> list[dict]:
        """YouTube's own 'Mix' for a song: songs like it (about 2 s)."""
        try:
            import yt_dlp
            with yt_dlp.YoutubeDL({"quiet": True, "no_warnings": True, "extract_flat": "in_playlist",
                                   "skip_download": True, "playlistend": limit}) as ydl:
                info = ydl.extract_info(f"https://www.youtube.com/watch?v={yt_id}&list=RD{yt_id}", download=False)
            out = []
            for e in info.get("entries") or []:
                if not e or not e.get("id"):
                    continue
                d = int(e.get("duration") or 0)
                if d and (d < 60 or d > 900):        # skip shorts and hour-long compilations
                    continue
                title, artist = self._clean(e.get("title") or "", e.get("channel") or e.get("uploader") or "")
                out.append({"id": "yt:" + e["id"], "yt": e["id"], "title": title, "artist": artist,
                            "album": "", "duration": d, "art": ""})
            return out
        except Exception as e:
            self.log.warning("mix failed for %s: %s", yt_id, e)
            return []

    def quick_id(self, track: dict) -> str:
        """YouTube id for a song: from the cache, else one quick search."""
        k = track.get("yt") or self.cache.get(track.get("id") or "")
        if isinstance(k, dict):
            k = k.get("id")
        if k and not str(k).startswith("sc:"):
            return k
        hits = self.search(f"{track.get('artist', '')} {track.get('title', '')}", 1)
        return hits[0]["yt"] if hits else ""

    def search(self, q: str, limit=10) -> list[dict]:
        """Search any song on YouTube (used when Spotify isn't connected)."""
        try:
            with self._ydl() as ydl:
                res = ydl.extract_info(f"ytsearch{limit}:{q}", download=False, process=False)
            out = []
            for e in res.get("entries") or []:
                if e and e.get("id"):
                    title, artist = self._clean(e.get("title") or "", e.get("channel") or e.get("uploader") or "")
                    out.append({"id": "yt:" + e["id"], "yt": e["id"], "title": title,
                                "artist": artist, "album": "",
                                "duration": int(e.get("duration") or 0), "art": ""})
            return out
        except Exception as e:
            self.log.warning("youtube search failed: %s", e)
            return []


class SocketFeed:
    """Hands a song's bytes to ffmpeg over a local socket (ffmpeg -i tcp://...) instead of its stdin.
    Under Wine/Proton ffmpeg stops reading a pipe after a second or so; sockets don't have that problem."""

    def __init__(self):
        self.srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(1)
        self.url = f"tcp://127.0.0.1:{self.srv.getsockname()[1]}"
        self.conn: socket.socket | None = None
        self.closed = False

    def write(self, b: bytes):
        if self.conn is None:
            if self.closed:
                raise OSError("song feed closed")
            self.srv.settimeout(10.0)          # ffmpeg connects within a moment of starting
            try:
                conn, _ = self.srv.accept()
            finally:
                self.srv.close()
            conn.settimeout(None)              # then block like a pipe: ffmpeg reads at its own pace
            self.conn = conn
        self.conn.sendall(b)

    def close(self):
        self.closed = True
        try:
            self.srv.close()
        except OSError:
            pass
        if self.conn:
            try:
                self.conn.shutdown(socket.SHUT_WR)   # end of song: ffmpeg sees the end, like a closed pipe
            except OSError:
                pass
            try:
                self.conn.close()
            except OSError:
                pass


class Decoder:
    """One song: ffmpeg pulls audio from YouTube and outputs float PCM into a bounded buffer."""

    def __init__(self, ffmpeg: str, src: dict, start: float, log, mode: str = "pipe"):
        self.buf: deque[bytes] = deque()
        self.buffered = 0
        self.produced = 0
        self.eof = False
        self.cond = threading.Condition()
        self.log = log
        self.src = src
        self.killed = False
        self.net_failed = False       # the download broke off (YouTube said no, connection dropped)
        # Python downloads the song and pipes it into ffmpeg, so ffmpeg itself never needs internet
        # access (security software has been seen blocking ffmpeg's network traffic).
        args = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin"]
        if start > 0:
            args += ["-ss", f"{start:.2f}"]
        local = src.get("file")
        self.feed = SocketFeed() if not local and mode == "socket" else None
        args += ["-i", local or (self.feed.url if self.feed else "pipe:0"), "-vn",
                 "-af", "loudnorm=I=-14:TP=-1.5:LRA=11",
                 "-f", "f32le", "-ar", str(RATE), "-ac", str(CH), "pipe:1"]
        try:
            self.proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                         stdin=subprocess.PIPE if not local and not self.feed else subprocess.DEVNULL,
                                         creationflags=NO_WINDOW | LOW)    # 4 s ahead: it can wait for the game
        except Exception:
            if self.feed:
                self.feed.close()
            raise
        self.sink = None if local else (self.feed or self.proc.stdin)
        if not local:
            threading.Thread(target=self._download_hls if src.get("hls") else self._download,
                             daemon=True, name="download").start()
        threading.Thread(target=self._read, daemon=True, name="decode").start()
        threading.Thread(target=self._errors, daemon=True, name="ffmpeg-log").start()

    def _download(self):
        """Fetch the audio in 1 MB pieces (YouTube slows down single huge requests) into ffmpeg."""
        import http.client
        import urllib.request
        headers = dict(self.src.get("headers") or {})
        pos, piece, tries = 0, 1 << 20, 0
        try:
            while not self.killed:
                req = urllib.request.Request(self.src["url"], headers={**headers, "Range": f"bytes={pos}-{pos + piece - 1}"})
                try:
                    with urllib.request.urlopen(req, timeout=15) as r:
                        total = None
                        cr = r.headers.get("Content-Range") or ""
                        if "/" in cr and cr.rsplit("/", 1)[1].isdigit():
                            total = int(cr.rsplit("/", 1)[1])
                        cl = r.headers.get("Content-Length") or ""
                        expect = int(cl) if cl.isdigit() else None
                        # A server that ignores ranges starts from byte 0 again: skip what ffmpeg already has.
                        skip = pos if r.status == 200 and pos > 0 else 0
                        got = 0
                        while not self.killed:
                            b = r.read(65536)
                            if not b:
                                break
                            got += len(b)
                            if skip:
                                if len(b) <= skip:
                                    skip -= len(b)
                                    continue
                                b, skip = b[skip:], 0
                            self.sink.write(b)
                            pos += len(b)
                        if expect is not None and got < expect and not self.killed:
                            # the connection closed early: that's not the end of the song
                            raise ConnectionError(f"connection dropped after {got} of {expect} bytes")
                    tries = 0
                except urllib.error.HTTPError as e:
                    if e.code == 416:      # asked past the end: done
                        break
                    raise
                except (OSError, ValueError, http.client.HTTPException) as e:   # dropped mid-piece too
                    if self.killed:
                        return
                    tries += 1
                    if tries > 3:
                        raise
                    self.log.warning("download hiccup (%s), retrying", e)
                    time.sleep(0.5)
                    continue
                if total is not None and pos >= total:
                    break
                if total is None:          # server ignored the range: it sent the whole file
                    break
        except Exception as e:
            if not self.killed:
                self.net_failed = True
                self.log.warning("song download failed: %s", e)
        finally:
            try:
                self.sink.close()
            except Exception:
                pass

    def _download_hls(self):
        """Streams cut into small pieces (SoundCloud): fetch the pieces in order into ffmpeg."""
        import urllib.parse
        import urllib.request
        headers = dict(self.src.get("headers") or {})

        def get(u: str) -> bytes:
            for attempt in range(4):
                try:
                    with urllib.request.urlopen(urllib.request.Request(u, headers=headers), timeout=15) as r:
                        return r.read()
                except (OSError, ValueError):
                    if self.killed or attempt == 3:
                        raise
                    time.sleep(0.5)
            return b""

        try:
            url = self.src["url"]
            text = get(url).decode("utf-8", "replace")
            if "#EXT-X-STREAM-INF" in text:          # a list of qualities: take the first
                url = urllib.parse.urljoin(url, next(l for l in text.splitlines() if l and not l.startswith("#")))
                text = get(url).decode("utf-8", "replace")
            for line in text.splitlines():
                if self.killed:
                    return
                line = line.strip()
                if line.startswith("#EXT-X-MAP:"):
                    m = re.search(r'URI="([^"]+)"', line)
                    if m:
                        self.sink.write(get(urllib.parse.urljoin(url, m.group(1))))
                elif line and not line.startswith("#"):
                    self.sink.write(get(urllib.parse.urljoin(url, line)))
        except Exception as e:
            if not self.killed:
                self.net_failed = True
                self.log.warning("song download failed: %s", e)
        finally:
            try:
                self.sink.close()
            except Exception:
                pass

    def _errors(self):
        for line in self.proc.stderr:
            msg = line.decode(errors="replace").strip()
            if msg and not self.killed:
                self.log.warning("ffmpeg: %s", msg[:300])

    LIMIT = RATE * FRAME_BYTES * 4      # keep up to ~4 s decoded ahead; ffmpeg waits otherwise

    def _read(self):
        limit = self.LIMIT
        while True:
            data = self.proc.stdout.read(65536)
            with self.cond:
                if not data:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.append(data)
                self.buffered += len(data)
                self.produced += len(data)
                while self.buffered > limit and self.proc.poll() is None and not self.eof:
                    self.cond.wait(0.5)

    def take(self, n: int) -> bytes:
        out = bytearray()
        with self.cond:
            while self.buf and len(out) < n:
                b = self.buf.popleft()
                need = n - len(out)
                if len(b) > need:
                    out += b[:need]
                    self.buf.appendleft(b[need:])
                else:
                    out += b
            self.buffered -= len(out)
            if self.buffered < self.LIMIT // 2:   # wake the reader only when it has real work to do
                self.cond.notify_all()
        return bytes(out)

    @property
    def finished(self) -> bool:
        return self.eof and not self.buf

    def kill(self):
        self.killed = True
        if self.proc.poll() is None:
            self.proc.kill()
        if self.feed:
            self.feed.close()
        with self.cond:
            self.eof = True
            self.cond.notify_all()


class Player:
    def __init__(self, ffmpeg: str, resolver: Resolver, log, on_change):
        self.ffmpeg = ffmpeg
        self.resolver = resolver
        self.log = log
        self.on_change = on_change
        self.lock = threading.RLock()
        self.queue: list[dict] = []
        self.index = -1
        self.context = ""
        self.playing = False          # user intent: playing vs paused
        self.loading = False
        self.position = 0.0           # seconds into the current song
        self.decoder: Decoder | None = None
        self.output = None            # callable(bytes) -> None, set by the stream pipeline
        self.gen = 0                  # bumps on every song change so stale loads are dropped
        self.hold = True              # True while the game isn't listening: songs wait instead of playing into nothing
        self.wake = threading.Event() # wakes the audio clock when the game tunes in
        self.repeat_one = False       # repeat the current song
        self.shuffle = False          # play the list in random order
        self.unshuffled: list[dict] | None = None   # the list's real order, kept while shuffled
        self.fail_streak = 0          # songs in a row that gave no audio
        self.miss_streak = 0          # songs in a row that couldn't be found at all
        self.input_mode = "pipe"      # how song bytes reach ffmpeg: "pipe" or "socket" (Wine/Proton)
        self.retried = ""             # song whose broken download was already retried with a fresh link
        try:
            self.muffler: Muffler | None = Muffler()
        except Exception as e:        # numpy/scipy missing: music still plays, just no muffle effect
            self.log.warning("muffle effect unavailable: %s", e)
            self.muffler = None
        threading.Thread(target=self._feed, daemon=True, name="feeder").start()

    def set_hold(self, on: bool):
        self.hold = on
        if not on:
            self.wake.set()

    def set_muffle(self, on: bool):
        if self.muffler:
            self.muffler.target = 1.0 if on else 0.0

    def play_index(self, index: int):
        with self.lock:
            if 0 <= index < len(self.queue):
                self.fail_streak = 0
                self._load(index, 0.0, play=True)

    def set_shuffle(self, on: bool):
        """Shuffle the rest of the list (the current song keeps playing); off = back to the real order."""
        with self.lock:
            if on == self.shuffle:
                return
            self.shuffle = on
            cur = self.current
            if on:
                self.unshuffled = list(self.queue)
                rest = [t for i, t in enumerate(self.queue) if i != self.index]
                random.shuffle(rest)
                self.queue = ([cur] if cur else []) + rest
                self.index = 0 if cur else -1
            elif self.unshuffled:
                self.queue = self.unshuffled
                self.unshuffled = None
                self.index = next((i for i, t in enumerate(self.queue) if t is cur), max(0, self.index))
            self.on_change()
        threading.Thread(target=self._prefetch, args=(self.gen,), daemon=True).start()   # new "next song"

    @property
    def current(self) -> dict | None:
        with self.lock:
            return self.queue[self.index] if 0 <= self.index < len(self.queue) else None

    def set_queue(self, tracks: list[dict], start: int = 0, context: str = "", shuffle: bool = False):
        with self.lock:
            tracks = list(tracks)
            if not tracks:
                return
            first = tracks[start] if 0 <= start < len(tracks) else tracks[0]
            self.fail_streak = 0
            self.unshuffled = list(tracks) if (shuffle or self.shuffle) else None
            shuffle = shuffle or self.shuffle     # shuffle stays on when you start a new list
            self.shuffle = shuffle
            if shuffle:
                rest = [t for t in tracks if t is not first]
                random.shuffle(rest)
                tracks, start = [first] + rest, 0
            self.queue, self.context = tracks, context
            self._load(start, 0.0, play=True)

    def play_now(self, track: dict):
        """Play one song right away; it goes after the current one so the rest of the queue continues."""
        with self.lock:
            if not self.queue:
                self.queue, self.context = [track], "Search"
                self._load(0, 0.0, play=True)
            else:
                self.queue.insert(self.index + 1, track)
                self._load(self.index + 1, 0.0, play=True)

    def next(self):
        with self.lock:
            if self.queue:
                self._load((self.index + 1) % len(self.queue), 0.0, play=True)

    def prev(self):
        with self.lock:
            if not self.queue:
                return
            if self.position > 4:
                self._load(self.index, 0.0, play=True)   # restart song, like an iPod
            else:
                self._load((self.index - 1) % len(self.queue), 0.0, play=True)

    def pause(self):
        with self.lock:
            if self.playing:
                self.playing = False
                if self.decoder:
                    self.decoder.kill()
                    self.decoder = None
                self.on_change()

    def resume(self):
        with self.lock:
            if self.playing or not self.queue:
                return
            self.fail_streak = 0
            self._load(self.index, self.position, play=True)

    def toggle(self):
        with self.lock:
            self.pause() if self.playing else self.resume()

    def _load(self, index: int, start: float, play: bool):
        if self.decoder:
            self.decoder.kill()
            self.decoder = None
        self.gen += 1
        gen = self.gen
        self.index, self.position, self.playing, self.loading = index, start, play, True
        track = self.queue[index]
        self.on_change()

        def work():
            src = self.resolver.resolve(track)
            with self.lock:
                if gen != self.gen:
                    return
                self.loading = False
                if src:
                    self.miss_streak = 0
                if not src:
                    self.log.warning("skipping unplayable song: %s - %s", track.get("artist"), track.get("title"))
                    self.miss_streak += 1
                    if self.miss_streak >= 6:     # internet down or YouTube refusing: stop, don't spin through the list
                        self.miss_streak = 0
                        self.log.warning("6 songs in a row couldn't be found; pausing")
                        self.playing = False
                        self.on_change()
                    elif len(self.queue) > 1:
                        self._load((self.index + 1) % len(self.queue), 0.0, play=True)
                    else:
                        self.playing = False
                        self.on_change()
                    return
                if self.playing:
                    try:
                        self.decoder = Decoder(self.ffmpeg, src, start, self.log, self.input_mode)
                    except Exception as e:     # ffmpeg missing / blocked: say so instead of silence forever
                        self.log.warning("couldn't start ffmpeg for this song: %s", e)
                        self.playing = False
                self.on_change()
            self._prefetch(gen)

        threading.Thread(target=work, daemon=True, name="resolve").start()

    def _autofill(self, gen: int) -> bool:
        """A lone song (picked from Search) is followed by songs like it, like Spotify's autoplay,
        instead of the same song looping forever. True if songs were added."""
        with self.lock:
            if gen != self.gen or len(self.queue) != 1 or self.repeat_one:
                return False
            seed = dict(self.queue[0])
        yid = self.resolver.quick_id(seed)
        more = self.resolver.mix(yid, 25) if yid else []
        seen = {(seed.get("title") or "").lower()}
        fresh = []
        for t in more:
            k = (t.get("title") or "").lower()
            if t.get("yt") != yid and k not in seen:
                seen.add(k)
                fresh.append(t)
        with self.lock:
            if not fresh or gen != self.gen or len(self.queue) != 1:
                return False
            self.queue.extend(fresh)
            if self.shuffle:
                self.unshuffled = list(self.queue)
            self.context = "Songs like " + (seed.get("title") or "this")
            self.log.info("autoplay: %d songs like %s", len(fresh), seed.get("title"))
            self.on_change()
        return True

    def _prefetch(self, gen: int):
        """Look up the next song in the background so skipping is quick."""
        self._autofill(gen)
        with self.lock:
            if gen != self.gen or len(self.queue) < 2:
                return
            ahead = [self.queue[(self.index + k) % len(self.queue)] for k in (1, 2)]
        for t in ahead:                       # next two songs, so quick double-skips are instant too
            with self.lock:
                if gen != self.gen:
                    return
            self.resolver.prepare(t)

    def _feed(self):
        """Real-time clock: every 40 ms hand the stream exactly 40 ms of audio (song or silence)."""
        chunk = int(RATE * CHUNK_SEC) * FRAME_BYTES
        silence = bytes(chunk)
        t_next = time.perf_counter()
        while True:
            if self.hold:
                # Nobody is listening (radio off, other station, no car): nothing to clock out.
                # Sleep until the game tunes in instead of waking 50 times a second for nothing.
                self.wake.wait(1.0)
                self.wake.clear()
                t_next = time.perf_counter()
                continue
            t_next += CHUNK_SEC
            data = silence
            advance_song = False
            with self.lock:
                dec = self.decoder
                if dec and self.playing and not self.hold:
                    got = dec.take(chunk)
                    if got:
                        data = got if len(got) == chunk else got + silence[len(got):]
                        self.position += len(got) / (RATE * FRAME_BYTES)
                    elif dec.finished:
                        advance_song = True
            if advance_song:
                with self.lock:
                    cur = self.current or {}
                    key = self.resolver._rkey(cur) if cur else ""
                    if self.decoder is dec and dec.net_failed and key and self.retried != key:
                        # YouTube refused the link or the connection dropped: get a fresh link once and
                        # carry on from the same second, instead of skipping (or cutting) the song.
                        self.retried = key
                        self.log.warning("download of %s broke off at %.0f s; getting a fresh link",
                                         cur.get("title"), self.position)
                        self._load(self.index, self.position, play=True)
                        dec = None
                    elif self.decoder is dec and dec.produced == 0:
                        # The song gave no audio at all (download or decode failed): don't loop on it,
                        # and stop after a few in a row instead of silently skipping forever.
                        self.fail_streak += 1
                        self.log.warning("no audio from: %s", (self.current or {}).get("title"))
                        if self.fail_streak >= 3:
                            self.log.warning("3 songs in a row gave no audio; pausing")
                            self.decoder = None
                            self.playing = False
                            self.on_change()
                            dec = None
                    elif self.decoder is dec:
                        self.fail_streak = 0
                        if not dec.net_failed:
                            self.retried = ""
                    if dec is not None and self.decoder is dec:
                        if self.repeat_one and dec.produced > 0:
                            self._load(self.index, 0.0, play=True)
                        else:
                            self.next()
            if self.muffler:
                try:
                    data = self.muffler.process(data)
                except Exception:
                    pass
            out = self.output
            if out:
                try:
                    out(data)
                except Exception:
                    pass
            delay = t_next - time.perf_counter()
            if delay > 0:
                time.sleep(delay)
            elif delay < -0.5:          # fell far behind (PC hiccup): resync instead of bursting
                t_next = time.perf_counter()

    def snapshot(self) -> dict:
        with self.lock:
            cur = self.current
            return {
                "playing": self.playing, "loading": self.loading, "position": round(self.position, 1),
                "context": self.context, "index": self.index, "count": len(self.queue),
                "repeat": self.repeat_one, "shuffle": self.shuffle, "muffled": bool(self.muffler and self.muffler.target > 0),
                "track": cur,
                "up_next": [self.queue[(self.index + i) % len(self.queue)] for i in range(1, min(6, len(self.queue)))] if cur else [],
            }
