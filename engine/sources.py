"""Playlists from pasted links and music folders on your PC. No logins anywhere.

Each source gives a list id (stored in links.json) and a loader that returns songs.
Songs from Spotify, Apple Music and Deezer only carry title/artist/length and get matched on
YouTube when played. YouTube songs carry "yt" (the video id), SoundCloud songs carry "page"
(played straight from SoundCloud) and songs from your PC carry "file".
"""
from __future__ import annotations

import hashlib
import html
import json
import os
import re
import subprocess
import threading
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

UA = {"User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
                    "Chrome/131.0 Safari/537.36", "Accept-Language": "en"}
AUDIO_EXT = {".mp3", ".flac", ".m4a", ".aac", ".ogg", ".opus", ".wav", ".wma", ".aiff", ".aif", ".alac", ".mka"}
MAX_LINK_SONGS = 500
MAX_FOLDER_SONGS = 5000
NO_WINDOW = 0x08000000 if os.name == "nt" else 0


_WINE: bool | None = None


def on_wine() -> bool:
    """True when the game runs through Wine/Proton (Linux, Steam Deck)."""
    global _WINE
    if _WINE is None:
        try:
            import ctypes
            _WINE = hasattr(ctypes.WinDLL("ntdll"), "wine_get_version")
        except Exception:
            _WINE = False
    return _WINE


def _wine_home() -> str:
    """The Linux home folder as a Windows path (Z:\\home\\you), or ""."""
    h = os.environ.get("WINEHOMEDIR") or ""          # Wine sets it as \??\Z:\home\you
    if h.startswith("\\??\\"):
        h = h[4:]
    return h if h and os.path.isdir(h) else ""


def _linux_path(t: str) -> str:
    """Under Proton, people paste Linux paths (/home/you/Music, ~/Music): turn them into Wine's
    Z:\\ paths. Their real home beats the empty one inside the Proton prefix."""
    if not on_wine():
        return t
    if re.match(r"^/[^/]", t):
        return "Z:" + t.replace("/", "\\")
    if t.startswith("~") and _wine_home():
        alt = _wine_home() + t[1:].replace("/", "\\")
        if os.path.isdir(alt):
            return alt
    return t


def _get(url: str, timeout=20) -> str:
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def _song(id_: str, title: str, artist: str, duration: float = 0, **extra) -> dict:
    return {"id": id_, "title": title or "Unknown", "artist": artist or "", "album": extra.pop("album", ""),
            "duration": int(duration or 0), "art": extra.pop("art", ""), **extra}


# ------------------------------------------------------------------ which kind of link is it
def parse(text: str) -> tuple[str, str] | None:
    """('kind', 'list id') for a pasted link or folder path, or None."""
    t = (text or "").strip().strip('"').strip()
    if not t:
        return None
    t = _linux_path(t)
    if re.match(r"^[A-Za-z]:[\\/]", t) or t.startswith("\\\\") or t.startswith("~"):
        p = Path(os.path.expandvars(os.path.expanduser(t)))
        return ("folder", str(p)) if p.is_dir() else ("badfolder", str(p))
    m = re.search(r"open\.spotify\.com/(?:intl-[a-z]+/)?(playlist|album)/([A-Za-z0-9]{22})", t) \
        or re.search(r"spotify:(playlist|album):([A-Za-z0-9]{22})", t)
    if m:
        return ("spotify", m.group(2)) if m.group(1) == "playlist" else ("spotify_album", m.group(2))
    if re.fullmatch(r"[A-Za-z0-9]{22}", t):
        return ("spotify", t)
    m = (re.search(r"(?:youtube\.com|youtu\.be)/.*[?&]list=([A-Za-z0-9_-]{10,})", t)
         or re.search(r"youtube\.com/browse/VL([A-Za-z0-9_-]{10,})", t))
    if m:
        return ("youtube", m.group(1))
    m = re.search(r"((?:on\.)?soundcloud\.com/[^\s?#]+)", t)
    if m:
        return ("soundcloud", "https://" + m.group(1).rstrip("/"))
    m = re.search(r"music\.apple\.com/[^\s?#]*/(playlist|album)/[^\s?#]*", t)
    if m:
        return ("apple", "https://" + m.group(0))
    m = re.search(r"deezer\.com/(?:[a-z]{2}/)?(playlist|album)/(\d+)", t)
    if m:
        return ("deezer", f"{m.group(1)}/{m.group(2)}")
    if "deezer.page.link" in t or "link.deezer.com" in t:
        try:      # short share link: follow it to the real page
            with urllib.request.urlopen(urllib.request.Request(re.search(r"\S+", t).group(0), headers=UA), timeout=10) as r:
                return parse(r.geturl()) if "deezer.com/" in r.geturl() else None
        except Exception:
            return None
    if "bandcamp.com" in t:
        return ("bandcamp", t)
    return None


def link_id(kind: str, key: str) -> str:
    if kind == "spotify":
        return key                                   # older SHARDS versions stored the bare id
    short = {"spotify_album": "spa", "youtube": "yt", "soundcloud": "sc", "apple": "am", "deezer": "dz",
             "folder": "local"}[kind]
    if kind in ("soundcloud", "apple", "folder"):
        key = hashlib.sha1(key.lower().encode()).hexdigest()[:16]
    return f"{short}:{key}"


# ------------------------------------------------------------------ loaders
def spotify_album(aid: str, log, info: dict) -> list[dict] | None:
    try:
        page = _get(f"https://open.spotify.com/embed/album/{aid}", 15)
        m = re.search(r'<script id="__NEXT_DATA__" type="application/json">(.*?)</script>', page, re.S)
        ent = json.loads(m.group(1))["props"]["pageProps"]["state"]["data"]["entity"]
    except Exception as e:
        log.warning("spotify album %s: %s", aid, e)
        return None
    info["name"] = ent.get("name") or "Album"
    srcs = (ent.get("coverArt") or {}).get("sources") or (ent.get("visualIdentity") or {}).get("image") or []
    srcs = sorted((x for x in srcs if x.get("url")), key=lambda x: x.get("maxWidth") or x.get("width") or 0)
    info["art"] = next((x["url"] for x in srcs if (x.get("maxWidth") or x.get("width") or 0) >= 200), srcs[-1]["url"] if srcs else "")
    return [_song(x["uri"].rsplit(":", 1)[-1], x["title"], (x.get("subtitle") or "").replace("\xa0", " "),
                  (x.get("duration") or 0) / 1000, album=info["name"])
            for x in ent.get("trackList") or [] if x.get("title") and str(x.get("uri", "")).startswith("spotify:track:")]


def youtube(list_id: str, log, info: dict) -> list[dict] | None:
    from player import Resolver
    try:
        import yt_dlp
        with yt_dlp.YoutubeDL({"quiet": True, "no_warnings": True, "extract_flat": "in_playlist",
                               "skip_download": True, "playlistend": MAX_LINK_SONGS}) as ydl:
            res = ydl.extract_info(f"https://www.youtube.com/playlist?list={list_id}", download=False)
    except Exception as e:
        log.warning("youtube playlist %s: %s", list_id, e)
        return None
    name = res.get("title") or "Playlist"
    info["name"] = name[len("Album - "):] if name.startswith("Album - ") else name
    thumbs = [t for t in res.get("thumbnails") or [] if t.get("url")]
    info["art"] = thumbs[-1]["url"] if thumbs else ""
    out = []
    for e in res.get("entries") or []:
        if not e or not e.get("id") or (e.get("title") or "") in ("[Private video]", "[Deleted video]"):
            continue
        title, artist = Resolver._clean(e.get("title") or "", e.get("channel") or e.get("uploader") or "")
        out.append(_song("yt:" + e["id"], title, artist, e.get("duration") or 0, yt=e["id"]))
    return out


def _slug_title(s: str) -> str:
    s = urllib.parse.unquote(s).replace("-", " ").replace("_", " ").strip()
    s = re.sub(r"\s+\d{6,}$", "", s)                  # trailing ids SoundCloud adds to duplicates
    return s[:1].upper() + s[1:] if s else s


def soundcloud(url: str, log, info: dict) -> list[dict] | None:
    """A SoundCloud set/album/likes/artist page. Songs play straight from SoundCloud."""
    try:
        import yt_dlp
        with yt_dlp.YoutubeDL({"quiet": True, "no_warnings": True, "extract_flat": "in_playlist",
                               "skip_download": True, "playlistend": MAX_LINK_SONGS}) as ydl:
            res = ydl.extract_info(url, download=False)
    except Exception as e:
        log.warning("soundcloud %s: %s", url, e)
        return None
    entries = res.get("entries")
    if entries is None:                               # a single song link
        entries = [{"url": res.get("webpage_url") or url, "title": res.get("title"),
                    "uploader": res.get("uploader"), "duration": res.get("duration")}]
        info["name"] = res.get("title") or "SoundCloud"
    else:
        info["name"] = res.get("title") or "SoundCloud"
    thumbs = [t for t in res.get("thumbnails") or [] if t.get("url")]
    info["art"] = thumbs[-1]["url"] if thumbs else ""
    out = []
    for e in entries:
        page = (e or {}).get("url") or ""
        m = re.match(r"https://soundcloud\.com/([^/]+)/([^/?#]+)$", page)
        if not m:
            continue
        title = e.get("title") or _slug_title(m.group(2))
        artist = e.get("uploader") or _slug_title(m.group(1))
        out.append(_song("sc:" + hashlib.sha1(page.encode()).hexdigest()[:16], title, artist,
                         e.get("duration") or 0, page=page))
    return out


def apple(url: str, log, info: dict) -> list[dict] | None:
    """A public Apple Music playlist or album page (what music.apple.com shows without signing in)."""
    try:
        page = _get(url)
        m = re.search(r'<script type="application/json" id="serialized-server-data">(.*?)</script>', page, re.S)
        sections = json.loads(m.group(1))["data"][0]["data"]["sections"]
    except Exception as e:
        log.warning("apple music %s: %s", url, e)
        return None
    head = next((s["items"][0] for s in sections if "header" in (s.get("id") or "") and s.get("items")), {})
    info["name"] = head.get("title") or "Apple Music"
    art = ((head.get("artwork") or {}).get("dictionary") or {}).get("url", "")
    info["art"] = art.replace("{w}x{h}bb.{f}", "300x300bb.jpg").replace("{w}", "300").replace("{h}", "300").replace("{f}", "jpg")
    album_artist = ""
    for s in head.get("subtitleLinks") or []:
        album_artist = album_artist or s.get("title", "")
    out = []
    for s in sections:
        if s.get("itemKind") not in ("trackLockup", "albumTrackLockup"):
            continue
        for x in s.get("items") or []:
            ids = ((x.get("contentDescriptor") or {}).get("identifiers") or {})
            artist = x.get("artistName") or ", ".join(a.get("title", "") for a in x.get("subtitleLinks") or []) or album_artist
            out.append(_song("am:" + str(ids.get("storeAdamID") or len(out)), x.get("title") or "", artist,
                             (x.get("duration") or 0) / 1000))
    return out[:MAX_LINK_SONGS]


def deezer(key: str, log, info: dict) -> list[dict] | None:
    """Deezer's public API: playlists and albums, no account."""
    kind, num = key.split("/")
    try:
        d = json.loads(_get(f"https://api.deezer.com/{kind}/{num}"))
        if d.get("error"):
            raise ValueError(d["error"].get("message"))
        tracks = list(d["tracks"]["data"])
        nxt = d["tracks"].get("next")
        while nxt and len(tracks) < MAX_LINK_SONGS:
            page = json.loads(_get(nxt))
            tracks += page.get("data") or []
            nxt = page.get("next")
    except Exception as e:
        log.warning("deezer %s: %s", key, e)
        return None
    info["name"] = d.get("title") or "Deezer"
    info["art"] = d.get("picture_medium") or d.get("cover_medium") or ""
    return [_song(f"dz:{t['id']}", t.get("title") or "", (t.get("artist") or {}).get("name", ""), t.get("duration") or 0)
            for t in tracks[:MAX_LINK_SONGS] if t.get("readable", True)]


# ------------------------------------------------------------------ music folders on your PC
# ---------------------------------------------------------------- song tags without ffmpeg
# Starting one ffmpeg per song is slow on big folders (very slow under Wine/Proton), so the common
# formats are read here directly. Anything odd returns None and goes to ffmpeg as before.

def _syncsafe(b: bytes) -> int:
    return (b[0] << 21) | (b[1] << 14) | (b[2] << 7) | b[3]


_MP3_RATES = {3: (44100, 48000, 32000), 2: (22050, 24000, 16000), 0: (11025, 12000, 8000)}
_MP3_KBPS = {  # (version is MPEG1, layer 3) and (MPEG2/2.5, layer 3)
    True: (0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0),
    False: (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0),
}


def _id3_text(data: bytes) -> str:
    if not data:
        return ""
    enc, body = data[0], data[1:]
    try:
        if enc == 0:
            t = body.decode("latin-1")
        elif enc == 1:
            t = body.decode("utf-16")
        elif enc == 2:
            t = body.decode("utf-16-be")
        else:
            t = body.decode("utf-8")
    except UnicodeDecodeError:
        return ""
    return t.split("\x00")[0].strip()


def _mp3(f, size: int) -> dict | None:
    head = f.read(10)
    tag, start = {}, 0
    if head[:3] == b"ID3":
        ver, flags = head[3], head[5]
        if flags & 0x80:
            return None                             # unsynchronised tag: rare, let ffmpeg read it
        tlen = _syncsafe(head[6:10])
        start = 10 + tlen + (10 if flags & 0x10 else 0)
        body = f.read(tlen)
        if ver in (3, 4):
            pos = 0
            if flags & 0x40:                       # extended header
                ext = _syncsafe(body[0:4]) if ver == 4 else int.from_bytes(body[0:4], "big") + 4
                pos = ext
            while pos + 10 <= len(body):
                fid = body[pos:pos + 4]
                if not fid.strip(b"\x00") or not fid.isalnum():
                    break
                n = _syncsafe(body[pos + 4:pos + 8]) if ver == 4 else int.from_bytes(body[pos + 4:pos + 8], "big")
                data = body[pos + 10:pos + 10 + n]
                pos += 10 + n
                key = {b"TIT2": "title", b"TPE1": "artist", b"TPE2": "album_artist", b"TALB": "album"}.get(fid)
                if key and key not in tag:
                    v = _id3_text(data)
                    if v:
                        tag[key] = v
                elif fid == b"APIC":
                    tag["pic"] = True
                elif fid == b"TLEN" and "duration" not in tag:
                    try:
                        tag["duration"] = int(int(_id3_text(data)) / 1000)
                    except ValueError:
                        pass
        elif ver == 2:
            return None                             # old ID3v2.2: let ffmpeg handle it
    # first MPEG audio frame -> Xing/Info frame count, else constant-bitrate estimate
    f.seek(start)
    buf = f.read(65536)
    i = 0
    while i + 4 <= len(buf):
        if buf[i] == 0xFF and (buf[i + 1] & 0xE6) == 0xE2:
            b1, b2, b3 = buf[i + 1], buf[i + 2], buf[i + 3]
            vbits, br, sr = (b1 >> 3) & 3, b2 >> 4, (b2 >> 2) & 3
            if vbits != 1 and br not in (0, 15) and sr != 3:
                mpeg1 = vbits == 3
                rate = _MP3_RATES[vbits][sr]
                spf = 1152 if mpeg1 else 576
                mono = (b3 >> 6) == 3
                side = (17 if mono else 32) if mpeg1 else (9 if mono else 17)
                x = buf[i + 4 + side:i + 4 + side + 12]
                if x[:4] in (b"Xing", b"Info") and x[7] & 1:
                    frames = int.from_bytes(x[8:12], "big")
                    tag.setdefault("duration", int(frames * spf / rate))
                else:
                    kbps = _MP3_KBPS[mpeg1][br]
                    tag.setdefault("duration", int((size - start - i) * 8 / (kbps * 1000)))
                tag.setdefault("pic", False)
                return tag
        i += 1
    return None


def _vorbis_comments(b: bytes, tag: dict) -> None:
    n = int.from_bytes(b[0:4], "little")
    pos = 4 + n
    count = int.from_bytes(b[pos:pos + 4], "little")
    pos += 4
    for _ in range(min(count, 500)):
        ln = int.from_bytes(b[pos:pos + 4], "little")
        s = b[pos + 4:pos + 4 + ln].decode("utf-8", "replace")
        pos += 4 + ln
        k, _, v = s.partition("=")
        k = k.lower()
        k = {"albumartist": "album_artist", "album artist": "album_artist"}.get(k, k)
        if k in ("title", "artist", "album_artist", "album") and k not in tag and v.strip():
            tag[k] = v.strip()
        elif k == "metadata_block_picture":
            tag["pic"] = True


def _flac(f) -> dict | None:
    if f.read(4) != b"fLaC":
        return None
    tag = {"pic": False}
    while True:
        h = f.read(4)
        if len(h) < 4:
            return None
        last, kind, n = h[0] & 0x80, h[0] & 0x7F, int.from_bytes(h[1:4], "big")
        if kind in (0, 4):
            b = f.read(n)
            if kind == 0:
                rate = (b[10] << 12) | (b[11] << 4) | (b[12] >> 4)
                total = ((b[13] & 0x0F) << 32) | int.from_bytes(b[14:18], "big")
                if rate:
                    tag["duration"] = int(total / rate)
            else:
                _vorbis_comments(b, tag)
        else:
            if kind == 6:
                tag["pic"] = True
            f.seek(n, 1)
        if last:
            return tag


def _mp4(f, size: int) -> dict | None:
    tag = {"pic": False}

    def atoms(start, end):
        pos = start
        while pos + 8 <= end:
            f.seek(pos)
            h = f.read(8)
            n, kind = int.from_bytes(h[:4], "big"), h[4:8]
            hl = 8
            if n == 1:
                n, hl = int.from_bytes(f.read(8), "big"), 16
            elif n == 0:
                n = end - pos
            if n < hl:
                return
            yield kind, pos + hl, pos + n
            pos += n

    found = False
    for kind, s, e in atoms(0, size):
        if kind != b"moov":
            continue
        found = True
        for k2, s2, e2 in atoms(s, e):
            if k2 == b"mvhd":
                f.seek(s2)
                b = f.read(32)
                if b[0] == 1:
                    scale, dur = int.from_bytes(b[20:24], "big"), int.from_bytes(b[24:32], "big")
                else:
                    scale, dur = int.from_bytes(b[12:16], "big"), int.from_bytes(b[16:20], "big")
                if scale:
                    tag["duration"] = int(dur / scale)
            elif k2 == b"udta":
                for k3, s3, e3 in atoms(s2, e2):
                    if k3 != b"meta":
                        continue
                    for k4, s4, e4 in atoms(s3 + 4, e3):     # meta has 4 bytes of version/flags
                        if k4 != b"ilst":
                            continue
                        for k5, s5, e5 in atoms(s4, e4):
                            key = {b"\xa9nam": "title", b"\xa9ART": "artist", b"aART": "album_artist",
                                   b"\xa9alb": "album"}.get(k5)
                            if k5 == b"covr":
                                tag["pic"] = True
                            if not key:
                                continue
                            for k6, s6, e6 in atoms(s5, e5):
                                if k6 == b"data":
                                    f.seek(s6 + 8)
                                    v = f.read(e6 - s6 - 8).decode("utf-8", "replace").strip()
                                    if v:
                                        tag.setdefault(key, v)
        break
    return tag if found and "duration" in tag else None


def _ogg(f, size: int) -> dict | None:
    head = f.read(65536)
    if head[:4] != b"OggS":
        return None
    tag = {"pic": False}
    if b"\x01vorbis" in head[:200]:
        j = head.index(b"\x01vorbis")
        rate = int.from_bytes(head[j + 12:j + 16], "little")
        c = head.find(b"\x03vorbis")
        skip = 0
        if c > 0:
            _vorbis_comments(head[c + 7:], tag)
    elif b"OpusHead" in head[:200]:
        j = head.index(b"OpusHead")
        rate, skip = 48000, int.from_bytes(head[j + 10:j + 12], "little")
        c = head.find(b"OpusTags")
        if c > 0:
            _vorbis_comments(head[c + 8:], tag)
    else:
        return None
    f.seek(max(0, size - 65536))
    tail = f.read()
    k = tail.rfind(b"OggS")
    if k < 0 or not rate:
        return None
    gran = int.from_bytes(tail[k + 6:k + 14], "little")
    tag["duration"] = int(max(0, gran - skip) / rate)
    return tag


def native_tags(p) -> dict | None:
    ext = p.suffix.lower()
    try:
        size = p.stat().st_size
        with open(p, "rb") as f:
            if ext == ".mp3":
                t = _mp3(f, size)
            elif ext == ".flac":
                t = _flac(f)
            elif ext in (".m4a", ".mp4", ".aac", ".alac", ".m4b"):
                t = _mp4(f, size)
            elif ext in (".ogg", ".oga", ".opus"):
                t = _ogg(f, size)
            else:
                return None
    except Exception:
        return None
    if not t or not t.get("duration"):
        return None
    return t


class Folders:
    """Reads tags with the bundled ffmpeg (no extra libraries). Tags are cached by file + date."""

    def __init__(self, ffmpeg: str, cache_path: Path, log):
        self.ffmpeg, self.cache_path, self.log = ffmpeg, cache_path, log
        self.lock = threading.Lock()
        try:
            self.tags = json.loads(cache_path.read_text(encoding="utf-8"))
        except Exception:
            self.tags = {}

    @staticmethod
    def files(folder: str) -> list[Path]:
        out = []
        for root, dirs, names in os.walk(folder):
            dirs.sort(key=str.lower)
            for n in sorted(names, key=str.lower):
                if Path(n).suffix.lower() in AUDIO_EXT:
                    out.append(Path(root) / n)
                    if len(out) >= MAX_FOLDER_SONGS:
                        return out
        return out

    @staticmethod
    def _from_name(p: Path) -> dict:
        stem = re.sub(r"^\s*\d{1,3}\s*[-._)]?\s+", "", p.stem)      # "01 - Song" -> "Song"
        if " - " in stem:
            a, t = stem.split(" - ", 1)
            return {"title": t.strip(), "artist": a.strip()}
        return {"title": stem.strip(), "artist": ""}

    def _probe(self, p: Path) -> dict:
        t = native_tags(p)
        if t is not None:
            return t
        try:
            r = subprocess.run([self.ffmpeg, "-hide_banner", "-nostdin", "-i", str(p)], capture_output=True,
                               stdin=subprocess.DEVNULL, timeout=10,
                               creationflags=NO_WINDOW | 0x4000)   # below normal priority
            err = r.stderr.decode("utf-8", "replace")
        except Exception:
            return {}
        tag = {}
        for line in err.splitlines():
            m = re.match(r"\s{4,}(title|artist|album_artist|album)\s*:\s(.*)$", line, re.I)
            if m and m.group(1).lower() not in tag:
                tag[m.group(1).lower()] = m.group(2).strip()
        m = re.search(r"Duration: (\d+):(\d+):(\d+\.?\d*)", err)
        if m:
            tag["duration"] = int(int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3)))
        tag["pic"] = "attached pic" in err
        return tag

    def _save(self):
        with self.lock:
            data = json.dumps(self.tags)
        try:
            tmp = self.cache_path.with_suffix(".tmp")
            tmp.write_text(data, encoding="utf-8")
            os.replace(tmp, self.cache_path)
        except OSError:
            pass

    def songs(self, folder: str, progress=None) -> list[dict]:
        files = self.files(folder)
        todo, out = [], [None] * len(files)
        for i, p in enumerate(files):
            try:
                st = p.stat()
            except OSError:
                continue
            k = f"{p}|{int(st.st_mtime)}|{st.st_size}"
            if k in self.tags:
                out[i] = (p, self.tags[k])
            else:
                todo.append((i, p, k))
        done = 0
        if todo:
            with ThreadPoolExecutor(4) as pool:
                for (i, p, k), tag in zip(todo, pool.map(lambda x: self._probe(x[1]), todo)):
                    out[i] = (p, tag)
                    with self.lock:
                        self.tags[k] = tag
                    done += 1
                    if progress and done % 25 == 0:
                        progress(done, len(todo))
                    if done % 500 == 0:             # big first scans: keep what's done if the game closes
                        self._save()
            self._save()
        songs = []
        for item in out:
            if not item:
                continue
            p, tag = item
            guess = self._from_name(p)
            songs.append(_song("local:" + hashlib.sha1(str(p).lower().encode()).hexdigest()[:16],
                               tag.get("title") or guess["title"],
                               tag.get("artist") or tag.get("album_artist") or guess["artist"] or p.parent.name,
                               tag.get("duration") or 0, album=tag.get("album") or p.parent.name,
                               file=str(p), pic=bool(tag.get("pic"))))
        return songs

    def cover_bytes(self, track: dict) -> bytes:
        """The song's embedded cover, else cover.jpg / folder.jpg next to it."""
        f = Path(track.get("file") or "")
        if track.get("pic", True) and f.exists():
            try:
                r = subprocess.run([self.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-i", str(f),
                                    "-an", "-frames:v", "1", "-c:v", "mjpeg", "-f", "image2pipe", "pipe:1"],
                                   capture_output=True, stdin=subprocess.DEVNULL, timeout=10,
                                   creationflags=NO_WINDOW | 0x4000)
                if len(r.stdout) > 500:
                    return r.stdout
            except Exception:
                pass
        for n in ("cover.jpg", "folder.jpg", "front.jpg", "cover.png", "folder.png", "album.jpg"):
            c = f.parent / n
            if c.exists():
                try:
                    return c.read_bytes()
                except OSError:
                    pass
        return b""


def load(kind: str, key: str, log, info: dict, folders: Folders | None = None, progress=None) -> list[dict] | None:
    if kind == "spotify":
        from spotify_lib import public_playlist
        return public_playlist(key, log, info)
    if kind == "spotify_album":
        return spotify_album(key, log, info)
    if kind == "youtube":
        return youtube(key, log, info)
    if kind == "soundcloud":
        return soundcloud(key, log, info)
    if kind == "apple":
        return apple(key, log, info)
    if kind == "deezer":
        return deezer(key, log, info)
    if kind == "folder" and folders:
        info["name"] = Path(key).name or key
        songs = folders.songs(key, progress)
        if songs:
            info["art"] = "file:" + songs[0]["file"]
        return songs
    return None
