#!/usr/bin/env python3
"""Builds dist/HECKLR-<version>.zip, a mod archive Vortex (or MO2, or manual unzip) can install.

The archive mirrors the game folder, which is what Vortex's Cyberpunk 2077 support expects
for Cyber Engine Tweaks mods:

    bin/x64/plugins/cyber_engine_tweaks/mods/heckler/
        init.lua                 the CET mod
        Start HECKLR.bat         starts the companion (Claude talks through this)
        README.txt
        companion/               heckler.py, persona.md, config.example.toml, requirements.txt
"""

import re
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
MOD_PATH = "bin/x64/plugins/cyber_engine_tweaks/mods/heckler"

VOICES_BAT = r"""@echo off
rem Lists the voices you can pick, then says a test line with the configured voice.
rem The first run also sets up the natural voice (installs kokoro-onnx, downloads ~350 MB).
cd /d "%~dp0companion"
if not exist config.toml copy config.example.toml config.toml >nul
where py >nul 2>nul && (py -3 heckler.py --list-voices) || (python heckler.py --list-voices)
where py >nul 2>nul && (py -3 heckler.py --say "Voice check. Yes, I'll be narrating your failures.") || (python heckler.py --say "Voice check. Yes, I'll be narrating your failures.")
pause
"""

START_BAT = r"""@echo off
rem Starts the HECKLR companion. Leave this window open while you play.
cd /d "%~dp0companion"
if not exist config.toml copy config.example.toml config.toml >nul
where py >nul 2>nul && (py -3 heckler.py %*) || (python heckler.py %*)
pause
"""

README = """HECKLR {version} - Claude heckles your Cyberpunk 2077 run
==========================================================

Requires
  * Cyber Engine Tweaks (CET)
  * Python 3.11 or newer  (python.org - tick "Add python.exe to PATH")
  * Claude Code, logged in with your Claude account:
      install it from https://code.claude.com/docs/en/setup
      then open a terminal, run:  claude   and log in
      check it with:              claude -p "say hi"

Every time you play
  1. Double-click "Start HECKLR.bat" in this folder and leave the window open.
     In Vortex: Mods > right-click HECKLR > Open in File Manager, or add the .bat
     as a tool on the Vortex dashboard so it's one click.
  2. Launch the game. Comments appear as dialogue subtitles ("HECKLR: ..."), like an
     NPC talking. The game's subtitles option must be on (Settings > Interface).

Where this folder is
  <Cyberpunk 2077>\\bin\\x64\\plugins\\cyber_engine_tweaks\\mods\\heckler

In game
  Open the CET overlay for the HECKLR settings window (mute, savagery up to
  UNHINGED, voice on/off, subtitles or bubble, bubble
  position/size, Roast me now). Bind hotkeys under CET overlay > Bindings > HECKLR.

Voice
  Lines are read aloud with a natural-sounding voice (Kokoro) that runs on your PC.
  The first start installs it and downloads the model (~350 MB); until then the
  Windows voice fills in. Double-click "List voices.bat" to set it up and hear it.
  Pick another voice with kokoro_voice in companion\\config.toml, e.g. am_puck,
  bm_george or af_heart. Turn speech off with the "Speak lines aloud" checkbox in game.

Settings
  companion\\config.toml is created the first time you start it. Change how mean
  (savagery 1-6), how chatty (chattiness 1-5), the model (opus / sonnet / haiku),
  voice, and screenshots there. Edit companion\\persona.md to change who HECKLR is.

Usage
  Each comment is one request against your Claude plan's usage limits.
  Set model = "haiku" for faster replies that use less of your plan.
"""


def version() -> str:
    m = re.search(r'version\s*=\s*"([^"]+)"', (ROOT / "mod/heckler/init.lua").read_text(encoding="utf-8"))
    return m.group(1) if m else "dev"


def crlf(text: str) -> bytes:
    return text.replace("\r\n", "\n").replace("\n", "\r\n").encode("utf-8")


def main() -> Path:
    ver = version()
    out = ROOT / "dist" / f"HECKLR-{ver}.zip"
    out.parent.mkdir(exist_ok=True)
    files = {
        "init.lua": (ROOT / "mod/heckler/init.lua").read_bytes(),
        "Start HECKLR.bat": crlf(START_BAT),
        "README.txt": crlf(README.format(version=ver)),
        "List voices.bat": crlf(VOICES_BAT),
    }
    for name in ("heckler.py", "persona.md", "config.example.toml", "requirements.txt"):
        files[f"companion/{name}"] = (ROOT / "companion" / name).read_bytes()

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for rel, data in files.items():
            z.writestr(f"{MOD_PATH}/{rel}", data)
    print(f"built {out} ({out.stat().st_size // 1024} KB)")
    return out


if __name__ == "__main__":
    main()
