# SHARDS

Your own music inside the Cyberpunk 2077 radio. Search any song, paste in playlist links from Spotify, YouTube Music, SoundCloud, Apple Music or Deezer (no login), play music folders from your PC, keep a saved list, and it keeps playing through missions and scenes.

Nexus page: https://www.nexusmods.com/cyberpunk2077/mods/40508

This repo is the full source of the mod, so anyone can check what it does before installing it.

## What's in the mod and what each part does

| Part | File in the mod | Source here |
|---|---|---|
| In-game player screen (Radioport / car radio) | `r6/scripts/SHARDS/Shards.reds` | `game/r6/...` |
| CET window, settings, volume ducking | `bin/x64/plugins/cyber_engine_tweaks/mods/shards/init.lua` | `game/bin/...` |
| The 100.7 SHARDS station (RadioExt) | `.../radioExt/radios/SHARDS/metadata.json` | `game/bin/...` |
| Music engine (search, playlists, links, local folders, streaming) | `red4ext/plugins/SHARDS/engine/*.py` | `engine/` |
| Tiny RED4ext plugin that starts the engine inside the game | `red4ext/plugins/SHARDS/SHARDS.dll` | `plugin/shards_plugin.c` |

## The executables, honestly

Antivirus tools and Nexus's scanner sometimes flag the mod because it ships programs. Here's every one:

- **SHARDS.dll**: built from `plugin/shards_plugin.c` (146 lines). It loads the bundled Python and runs `engine/shards_boot.py`. That's all it does.
- **ffmpeg.exe**: the standard FFmpeg Windows build from BtbN/FFmpeg-Builds on GitHub (GPLv3), unmodified. Turns the audio into the radio stream.
- **runtime/**: copied from an official python.org Python 3.13 install, plus the packages the engine imports (yt-dlp, requests, numpy, Pillow and their dependencies), unmodified.

SHA-256 of the binaries in 1.0.0:

```
697f74ddb9841f442dffd178380eb4e5b55bb968527a38bb7e9436d60ae1e638  SHARDS.dll
b9989f24e63be74e72aa45fec10a114ce660b562e4303d5f296f4fc8ba7cc896  ffmpeg.exe  (FFmpeg N-126374-g089a48eb36-20260831)
e820bf024efd2b56bb2b82791e6b6ddc7303f070f8e72cba7637482a8a906238  python313.dll
```

What the engine talks to on the internet: YouTube (to find and stream the songs, through yt-dlp), the public playlist pages of Spotify, YouTube, SoundCloud, Apple Music and Deezer's public API (for pasted links), SoundCloud (to play SoundCloud songs), and the Spotify Web API only if you use the optional login. It reads your library, never changes anything. Everything it saves lives in `%LOCALAPPDATA%\SHARDS`.

## Building it yourself

1. Install Python 3.13 (64-bit) and `pip install yt-dlp requests numpy pillow brotli`.
2. Put `ffmpeg.exe` on your PATH (https://github.com/BtbN/FFmpeg-Builds/releases, win64-gpl).
3. Build the plugin with MSYS2 UCRT64 gcc:
   `gcc -O2 -shared -s -static-libgcc -o plugin/SHARDS.dll plugin/shards_plugin.c -Wl,--kill-at`
4. `python tools/build_shards_bundle.py dist` assembles `dist/red4ext/plugins/SHARDS` (DLL + Python runtime + engine + ffmpeg).
5. Copy `dist/red4ext` and everything under `game/` into your Cyberpunk 2077 folder.

Needs Cyber Engine Tweaks, RED4ext, redscript, Codeware and RadioExt in the game.

## License

Apache License 2.0, see `LICENSE` and `NOTICE`. You can learn from it, fork it and build new things with it, as long as you keep the NOTICE and credit me. Please don't re-upload SHARDS itself as your own mod.

Bundled third-party software keeps its own license, see `THIRD_PARTY_NOTICES.txt`.
