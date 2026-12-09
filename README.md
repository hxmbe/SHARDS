# SHARDS

A Cyberpunk 2077 mod that lets you play your own music on the in-game radio.

You can search for songs, paste playlist links from Spotify, YouTube Music, SoundCloud, Apple Music or Deezer, or point it at a music folder on your PC. You don't need to log in to anything. The music keeps going through missions and scenes, and it turns down when people talk to you.

Nexus page: https://www.nexusmods.com/cyberpunk2077/mods/40508

This is all the code for the mod. I put it up so people can see what it does before they install it.

## Where everything is

| Part | Where it goes in the game | Code in this repo |
|---|---|---|
| The player screen on the Radioport and car radio | `r6/scripts/SHARDS/Shards.reds` | `game/r6/...` |
| The CET window, settings and volume dipping | `bin/x64/plugins/cyber_engine_tweaks/mods/shards/init.lua` | `game/bin/...` |
| The 100.7 SHARDS station (uses RadioExt) | `.../radioExt/radios/SHARDS/metadata.json` | `game/bin/...` |
| One station per playlist (written by the engine, not shipped) | `.../radioExt/radios/SHARDS_1`, `SHARDS_2`... | `engine/vradio.py` |
| The music engine (search, playlists, links, folders, streaming) | `red4ext/plugins/SHARDS/engine/*.py` | `engine/` |
| The RED4ext plugin that starts the engine | `red4ext/plugins/SHARDS/SHARDS.dll` | `plugin/shards_plugin.c` |

## About the .dll and .exe files

Since the mod comes with programs, Nexus holds new uploads for a manual check, and some antivirus programs get nervous about it. Here's every program in it:

- **SHARDS.dll** is built from `plugin/shards_plugin.c`, which is 146 lines. When the game loads it, it starts the bundled Python and runs `engine/shards_boot.py`.
- **ffmpeg.exe** is the normal FFmpeg Windows build from BtbN/FFmpeg-Builds (GPLv3). I didn't change it. It turns the audio into the stream the radio plays.
- **runtime/** is Python 3.13 copied from the official python.org install, plus the packages the engine uses (yt-dlp, requests, numpy, Pillow and what they depend on). Also unchanged.

SHA-256 hashes (1.1.0 through 1.2.0 all use the same programs), so you can check your download:

```
697f74ddb9841f442dffd178380eb4e5b55bb968527a38bb7e9436d60ae1e638  SHARDS.dll
b9989f24e63be74e72aa45fec10a114ce660b562e4303d5f296f4fc8ba7cc896  ffmpeg.exe  (FFmpeg N-126374-g089a48eb36-20260831)
e820bf024efd2b56bb2b82791e6b6ddc7303f070f8e72cba7637482a8a906238  python313.dll
```

What it connects to: YouTube to find and play songs (through yt-dlp), the playlist pages of the sites you paste links from (Deezer through its public API), and SoundCloud when you play SoundCloud songs or when YouTube doesn't have a song. If you set up the optional Spotify login it also uses the Spotify Web API, but only to read your library. It never changes anything on your account. Your settings and saved songs are kept in `%LOCALAPPDATA%\SHARDS`.

## Building it yourself

1. Install Python 3.13 (64-bit), then run `pip install yt-dlp requests numpy pillow brotli`.
2. Put `ffmpeg.exe` on your PATH. I used the win64-gpl build from https://github.com/BtbN/FFmpeg-Builds/releases.
3. Build the plugin with MSYS2 UCRT64 gcc:
   `gcc -O2 -shared -s -static-libgcc -o plugin/SHARDS.dll plugin/shards_plugin.c -Wl,--kill-at`
4. Run `python tools/build_shards_bundle.py dist`. That puts the DLL, Python, the engine and ffmpeg together in `dist/red4ext/plugins/SHARDS`.
5. Copy `dist/red4ext` and everything in `game/` into your Cyberpunk 2077 folder.

You'll need Cyber Engine Tweaks, RED4ext, redscript, Codeware and RadioExt installed in the game.

## License

Apache 2.0 (see `LICENSE` and `NOTICE`). You can fork it or use parts of it in your own stuff. Just keep the NOTICE file and credit me. Please don't re-upload SHARDS itself as your own mod.

The third-party stuff bundled with it keeps its own licenses, listed in `THIRD_PARTY_NOTICES.txt`.
