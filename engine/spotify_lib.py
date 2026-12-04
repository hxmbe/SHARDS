"""Read-only Spotify library access (liked songs, playlists, search) for SHARDS.

Uses the Authorization Code + PKCE flow with the user's own Spotify developer app, so there is
no client secret. Tokens are stored locally next to this file (tokens.json) and refreshed
automatically. Playback never goes through Spotify: we only read the song lists.
"""
from __future__ import annotations

import base64
import hashlib
import json
import secrets
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

API = "https://api.spotify.com/v1"
AUTH = "https://accounts.spotify.com/authorize"
TOKEN = "https://accounts.spotify.com/api/token"
SCOPES = "user-library-read playlist-read-private playlist-read-collaborative"


def _track(t: dict) -> dict | None:
    if not t or t.get("type", "track") != "track" or not t.get("name"):
        return None
    imgs = (t.get("album") or {}).get("images") or []
    return {
        "id": t.get("id") or "",
        "title": t["name"],
        "artist": ", ".join(a.get("name", "") for a in t.get("artists") or [] if a.get("name")),
        "album": (t.get("album") or {}).get("name", ""),
        "duration": round((t.get("duration_ms") or 0) / 1000),
        "art": imgs[-1]["url"] if imgs else "",
    }


EMBED = "https://open.spotify.com/embed/playlist/"


def playlist_id_from_link(text: str) -> str | None:
    """open.spotify.com/playlist/<id>?si=..., spotify:playlist:<id>, or the bare id."""
    import re
    m = re.search(r"playlist[/:]([A-Za-z0-9]{22})", text or "") or re.fullmatch(r"\s*([A-Za-z0-9]{22})\s*", text or "")
    return m.group(1) if m else None


def public_playlist(pid: str, log=None, info: dict | None = None) -> list[dict] | None:
    """Songs of a public playlist, from Spotify's embeddable player page (what websites show).
    No login needed. If `info` is given it is filled with the playlist's name and cover."""
    import re
    try:
        req = urllib.request.Request(EMBED + urllib.parse.quote(pid), headers={
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
                          "Chrome/131.0 Safari/537.36", "Accept-Language": "en"})
        with urllib.request.urlopen(req, timeout=15) as r:
            html = r.read().decode("utf-8", "replace")
        m = re.search(r'<script id="__NEXT_DATA__" type="application/json">(.*?)</script>', html, re.S)
        ent = json.loads(m.group(1))["props"]["pageProps"]["state"]["data"]["entity"] if m else {}
    except Exception as e:
        if log:
            log.warning("public playlist %s: %s", pid, e)
        return None
    if info is not None:
        info["name"] = ent.get("name") or ent.get("title") or "Playlist"
        srcs = (ent.get("coverArt") or {}).get("sources") or []
        info["art"] = srcs[-1].get("url", "") if srcs else ""
    out = []
    for x in ent.get("trackList") or []:
        uri = x.get("uri") or ""
        if not x.get("title") or not uri.startswith("spotify:track:"):
            continue                      # podcasts, local files
        out.append({"id": uri.rsplit(":", 1)[-1], "title": x["title"],
                    "artist": (x.get("subtitle") or "").replace(" ", " "),
                    "album": "", "duration": round((x.get("duration") or 0) / 1000), "art": ""})
    if log:
        log.info("public playlist %s: %d songs", pid, len(out))
    return out or None


class Spotify:
    def __init__(self, client_id: str, redirect: str, token_path: Path, log):
        self.client_id = client_id
        self.redirect = redirect
        self.token_path = token_path
        self.log = log
        self.token: dict | None = None
        self.lock = threading.Lock()
        self.blocked_until = 0.0      # Spotify said "too many requests": don't ask again before this time
        self.last_status = 0          # HTTP code of the last refused request

    def blocked_for(self) -> float:
        """Seconds until Spotify accepts requests again (0 = fine)."""
        return max(0.0, self.blocked_until - time.time())

    @property
    def connected(self) -> bool:
        if not self.token and self.token_path.exists():  # also picks up a sign-in done by another process
            try:
                self.token = json.loads(self.token_path.read_text(encoding="utf-8"))
            except Exception:
                self.token = None
        return bool(self.token and self.token.get("refresh_token"))

    def _save(self, data: dict) -> None:
        prev = self.token or {}
        self.token = {
            "access_token": data["access_token"],
            "refresh_token": data.get("refresh_token") or prev.get("refresh_token"),
            "expires_at": time.time() + int(data.get("expires_in", 3600)) - 60,
        }
        self.token_path.write_text(json.dumps(self.token), encoding="utf-8")

    def _post_token(self, fields: dict) -> dict:
        body = urllib.parse.urlencode({"client_id": self.client_id, **fields}).encode()
        req = urllib.request.Request(TOKEN, data=body, headers={"Content-Type": "application/x-www-form-urlencoded"})
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.loads(r.read())

    def connect(self, open_browser=True, timeout=300) -> bool:
        """One-time sign-in. Opens Spotify's own login page; nothing is typed into our code."""
        verifier = secrets.token_urlsafe(64)[:96]
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state = secrets.token_urlsafe(16)
        url = AUTH + "?" + urllib.parse.urlencode({
            "client_id": self.client_id, "response_type": "code", "redirect_uri": self.redirect,
            "code_challenge_method": "S256", "code_challenge": challenge, "scope": SCOPES, "state": state,
        })
        result: dict = {}
        parsed = urllib.parse.urlparse(self.redirect)

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                ok = q.get("state", [""])[0] == state and "code" in q
                if ok:
                    result["code"] = q["code"][0]
                else:
                    result["error"] = q.get("error", ["denied"])[0]
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.end_headers()
                msg = "SHARDS is connected to your Spotify. You can close this tab." if ok else "Spotify sign-in was cancelled."
                self.wfile.write(f"<html><body style='font-family:sans-serif;padding:40px'><h2>{msg}</h2></body></html>".encode())

        srv = HTTPServer((parsed.hostname, parsed.port), H)
        srv.timeout = 1
        if open_browser:
            webbrowser.open(url)
        self.log.info("spotify: waiting for sign-in")
        end = time.time() + timeout
        while not result and time.time() < end:
            srv.handle_request()
        srv.server_close()
        if "code" not in result:
            self.log.warning("spotify: sign-in failed: %s", result.get("error", "timeout"))
            return False
        data = self._post_token({"grant_type": "authorization_code", "code": result["code"],
                                 "redirect_uri": self.redirect, "code_verifier": verifier})
        self._save(data)
        self.log.info("spotify: connected")
        return True

    def _access(self) -> str | None:
        with self.lock:
            if not self.connected:
                return None
            if time.time() >= self.token.get("expires_at", 0):
                try:
                    self._save(self._post_token({"grant_type": "refresh_token", "refresh_token": self.token["refresh_token"]}))
                except urllib.error.HTTPError as e:
                    if e.code in (400, 401):
                        self.log.warning("spotify: refresh rejected; disconnecting")
                        self.token = None
                        self.token_path.unlink(missing_ok=True)
                    return None
                except Exception as e:
                    self.log.warning("spotify: refresh failed: %s", e)
                    return None
            return self.token["access_token"]

    def get(self, path: str, **params) -> dict | None:
        if self.blocked_for() > 0:
            return None
        tok = self._access()
        if not tok:
            return None
        url = path if path.startswith("http") else API + path
        if params:
            url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
        for _ in range(3):
            req = urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}"})
            try:
                with urllib.request.urlopen(req, timeout=15) as r:
                    return json.loads(r.read() or b"{}")
            except urllib.error.HTTPError as e:
                if e.code == 429:
                    try:
                        wait = int(e.headers.get("Retry-After", "2"))
                    except ValueError:
                        wait = 60
                    if wait > 15:   # a real lockout: back off completely instead of hammering it
                        self.blocked_until = time.time() + wait
                        self.log.warning("spotify: request limit reached; pausing Spotify for %.1f h", wait / 3600)
                        return None
                    time.sleep(wait)
                    continue
                self.last_status = e.code
                self.log.warning("spotify GET %s -> %s", path, e.code)
                return None
            except Exception as e:
                self.log.warning("spotify GET %s failed: %s", path, e)
                return None
        return None

    def liked(self, offset=0, limit=50) -> tuple[list[dict] | None, int]:
        """One page of liked songs; (None, 0) if the request failed."""
        d = self.get("/me/tracks", limit=limit, offset=offset)
        if d is None:
            return None, 0
        items = [_track(i.get("track")) for i in d.get("items", [])]
        return [t for t in items if t], int(d.get("total", 0))

    def liked_all(self, cap=5000) -> list[dict] | None:
        """All liked songs, or None if any page failed (never a silently cut-short list)."""
        out, off = [], 0
        while off < cap:
            page, total = self.liked(off)
            if page is None:
                return None
            out += page
            off += 50
            if off >= total or not page:
                break
        return out

    def playlists(self) -> list[dict] | None:
        out, url = [], "/me/playlists?limit=50"
        while url and len(out) < 500:
            d = self.get(url)
            if d is None:
                return None
            for p in d.get("items", []) or []:
                if p and p.get("id"):
                    total = ((p.get("items") or p.get("tracks") or {}).get("total")) or 0
                    imgs = p.get("images") or []
                    out.append({"id": p["id"], "name": p.get("name", ""), "count": total,
                                "art": imgs[-1]["url"] if imgs else "",
                                "owner": (p.get("owner") or {}).get("display_name", "")})
            url = d.get("next")
        return out

    def playlist_tracks(self, pid: str, cap=1000) -> list[dict] | None:
        out = []
        self.last_status = 0
        d = self.get(f"/playlists/{pid}/items?limit=100")
        if d is None and self.blocked_for() == 0 and self.last_status not in (401, 403):  # older endpoint name
            d = self.get(f"/playlists/{pid}/tracks?limit=100")
        if d is None:
            # Since 2026 Spotify only lets personal apps read the songs of playlists you own. Playlists
            # you follow are read from Spotify's public player page instead (no login, no request limit).
            return public_playlist(pid, self.log)
        while d and len(out) < cap:
            for i in d.get("items", []) or []:
                t = _track(i.get("item") or i.get("track"))
                if t:
                    out.append(t)
            nxt = d.get("next")
            if not nxt:
                break
            d = self.get(nxt)
            if d is None:
                return None
        return out

    def search(self, q: str, limit=10) -> list[dict]:
        d = self.get("/search", q=q, type="track", limit=limit) or {}
        return [t for t in (_track(x) for x in (d.get("tracks") or {}).get("items", [])) if t]
