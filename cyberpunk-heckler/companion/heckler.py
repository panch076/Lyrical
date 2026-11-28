#!/usr/bin/env python3
"""HECKLR companion: reads what the Cyberpunk 2077 mod sees, asks Claude for a quip,
and hands it back to the mod to show on screen.

    python heckler.py --install      copy the mod into the game folder
    python heckler.py                run (start it before or after the game)
    python heckler.py --simulate     fake a play session, no game needed
    python heckler.py --simulate --backend echo   ...and don't call Claude either
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from collections import deque
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
MOD_SOURCE = ROOT / "mod" / "heckler"
STATE_DIR = HERE / ".heckler"
MOD_SUBPATH = Path("bin/x64/plugins/cyber_engine_tweaks/mods/heckler")

DEFAULTS = {
    "game_dir": r"C:\Program Files (x86)\Steam\steamapps\common\Cyberpunk 2077",
    "mod_dir": "",
    "backend": "claude-code",
    "model": "opus",
    "effort": "low",
    "claude_path": "",
    "savagery": 3,
    "profanity": True,
    "chattiness": 3,
    "ambient_minutes": 6,
    "max_words": 22,
    "screenshots": False,
    "screenshot_monitor": 1,
    "screenshot_max_width": 1280,
    "screenshot_events": ["death", "crash", "fall_damage", "roast_request", "idle", "ambient"],
    "voice": True,
    "voice_name": "",
    "voice_rate": 1,
    "voice_engine": "kokoro",
    "kokoro_voice": "am_michael",
    "piper_voice": "en_US-ryan-high",
    "voice_speed": 1.0,
    "elevenlabs_api_key": "",
    "elevenlabs_voice_id": "",
    "elevenlabs_model": "eleven_flash_v2_5",
}

# chattiness -> (seconds between ordinary quips, minimum priority for an ordinary quip)
CHATTINESS = {1: (90, 70), 2: (55, 55), 3: (35, 40), 4: (20, 30), 5: (10, 20)}
MUST_SAY = 90          # priority at or above this always gets a line ...
HARD_GAP = 5           # ... as long as the last line was at least this many seconds ago
MUST_SAY_MAX_AGE = 25  # give up on a must-say event if it waited this long
BIG = 70               # big moments (civilian kill, fast crash, bad fall) get a shorter cooldown ...
BIG_MAX_AGE = 20       # ... and wait this long for it instead of being dropped

CONTROL_EVENTS = ("tick", "muted", "unmuted", "voice_on", "voice_off", "savagery")  # settings, not gameplay

SAVAGERY = {
    1: "Savagery 1/6: affectionate teasing. Think supportive friend who can't resist a joke.",
    2: "Savagery 2/6: light sarcasm with a warm undertone.",
    3: "Savagery 3/6: properly snarky. Sharp, dry, a little mean, always funny. A mocking nickname now and then.",
    4: "Savagery 4/6: brutal. You have no patience for their incompetence, you say so, and you call them names.",
    5: "Savagery 5/6: merciless roast-battle energy. Every failure is a gift you savor, and every line has an insult in it.",
    6: ("Savagery 6/6, UNHINGED: you have completely lost it. Feral, chaotic, gleefully deranged. "
        "Call the player names in almost every line, and invent new ones from whatever they just did "
        "(Sir Crashes-a-Lot, you chrome-plated disappointment, gonk-brained meat puppet, discount Delamain). "
        "Go off on short deranged tangents, make wild accusations, have the occasional ALL-CAPS meltdown, "
        "act personally betrayed by their choices. Still specific and funny: unhinged, not random noise."),
}
SAVAGERY_NAMES = {1: "gentle", 2: "teasing", 3: "snarky", 4: "brutal", 5: "merciless", 6: "UNHINGED"}


# --------------------------------------------------------------------------- output

def _enable_ansi() -> None:
    if os.name == "nt":
        os.system("")  # turns on VT escape processing in Windows consoles


DIM, YEL, RED, CYN, RST = "\033[2m", "\033[93m", "\033[91m", "\033[96m", "\033[0m"


def log(msg: str, color: str = "") -> None:
    stamp = time.strftime("%H:%M:%S")
    print(f"{DIM}{stamp}{RST} {color}{msg}{RST}" if color else f"{DIM}{stamp}{RST} {msg}", flush=True)


# --------------------------------------------------------------------------- config

def load_config(path: Path | None) -> dict:
    cfg = dict(DEFAULTS)
    candidates = [path] if path else [HERE / "config.toml"]
    for p in candidates:
        if p and p.exists():
            with open(p, "rb") as f:
                cfg.update(tomllib.load(f))
            cfg["_path"] = str(p)
            break
    cfg["savagery"] = max(1, min(6, int(cfg["savagery"])))
    cfg["chattiness"] = max(1, min(5, int(cfg["chattiness"])))
    return cfg


GAME_EXE = Path("bin/x64/Cyberpunk2077.exe")
GOG_ID = "1423049311"


def is_game_dir(p: Path) -> bool:
    try:
        return (p / GAME_EXE).exists()
    except OSError:
        return False


def in_mod_package() -> bool:
    """True when this companion was unpacked from the Vortex/Nexus zip (it sits inside the mod folder).
    That folder can be the real one in the game, or a mod manager's staging copy of it."""
    return (HERE.parent / "init.lua").exists() and HERE.parent.parent.name == "mods"


def packaged_mod_dir() -> Path | None:
    """The mod folder this companion sits in, if that folder is inside the actual game install."""
    if in_mod_package() and len(HERE.parent.parents) > 5 and is_game_dir(HERE.parent.parents[5]):
        return HERE.parent
    return None


def steam_libraries(vdf_text: str) -> list[Path]:
    return [Path(m.replace("\\\\", "\\")) for m in re.findall(r'"path"\s+"([^"]+)"', vdf_text)]


def find_game_dirs() -> list[Path]:
    """Cyberpunk 2077 installs on this PC: the running game first, then Steam, GOG and Epic."""
    found: list[Path] = []
    if os.name != "nt":
        return found
    try:  # the running game
        out = subprocess.run(
            ["powershell", "-NoProfile", "-Command",
             "Get-Process Cyberpunk2077 -ErrorAction SilentlyContinue | ForEach-Object { $_.Path }"],
            capture_output=True, text=True, timeout=15, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        for line in out.stdout.splitlines():
            if line.strip().lower().endswith("cyberpunk2077.exe"):
                found.append(Path(line.strip()).parents[2])
    except (OSError, subprocess.SubprocessError):
        pass
    import winreg
    try:  # Steam and its extra library folders
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as k:
            steam = Path(winreg.QueryValueEx(k, "SteamPath")[0])
        libs = [steam]
        vdf = steam / "steamapps" / "libraryfolders.vdf"
        if vdf.exists():
            libs += steam_libraries(vdf.read_text(encoding="utf-8", errors="ignore"))
        found += [lib / "steamapps" / "common" / "Cyberpunk 2077" for lib in libs]
    except OSError:
        pass
    for key in (rf"SOFTWARE\WOW6432Node\GOG.com\Games\{GOG_ID}", rf"SOFTWARE\GOG.com\Games\{GOG_ID}"):
        try:
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, key) as k:
                found.append(Path(winreg.QueryValueEx(k, "path")[0]))
        except OSError:
            pass
    manifests = Path(os.environ.get("PROGRAMDATA", r"C:\ProgramData")) / "Epic/EpicGamesLauncher/Data/Manifests"
    for item in manifests.glob("*.item") if manifests.exists() else []:
        try:
            data = json.loads(item.read_text(encoding="utf-8", errors="ignore"))
            if "cyberpunk" in str(data.get("DisplayName", "")).lower():
                found.append(Path(data["InstallLocation"]))
        except (OSError, ValueError, KeyError):
            pass
    out, seen = [], set()
    for d in found:
        key = str(d).lower()
        if key not in seen and is_game_dir(d):
            seen.add(key)
            out.append(d)
    return out


def resolve_mod_dir(cfg: dict) -> Path | None:
    if cfg.get("mod_dir"):
        return Path(cfg["mod_dir"]).expanduser()
    if packaged_mod_dir():
        return packaged_mod_dir()
    configured = Path(cfg["game_dir"]).expanduser()
    if is_game_dir(configured):
        return configured / MOD_SUBPATH
    games = find_game_dirs()
    deployed = [g for g in games if (g / MOD_SUBPATH / "init.lua").exists()]
    if deployed or games:
        return (deployed or games)[0] / MOD_SUBPATH
    return None


def install(cfg: dict) -> int:
    game = Path(cfg["game_dir"]).expanduser()
    target = resolve_mod_dir(cfg)
    if not cfg.get("mod_dir") and not (game / "bin" / "x64").exists():
        log(f"Can't find Cyberpunk 2077 at {game}. Set game_dir in config.toml.", RED)
        return 1
    cet = target.parent.parent
    if not (cet.exists() or cfg.get("mod_dir")):
        log("Cyber Engine Tweaks doesn't look installed (no plugins/cyber_engine_tweaks folder).", RED)
        log("Install CET first: https://www.nexusmods.com/cyberpunk2077/mods/107", RED)
        return 1
    target.mkdir(parents=True, exist_ok=True)
    shutil.copy2(MOD_SOURCE / "init.lua", target / "init.lua")
    log(f"Installed the mod to {target}", CYN)
    return 0


# --------------------------------------------------------------------------- files shared with the mod

class EventTail:
    """Follows events.jsonl, which the mod appends to (and truncates on game launch)."""

    def __init__(self, path: Path, from_start: bool = False):
        self.path = path
        self.offset = 0
        self.buf = b""
        if not from_start and path.exists():
            self.offset = path.stat().st_size

    def poll(self) -> list[dict]:
        try:
            size = self.path.stat().st_size
        except FileNotFoundError:
            return []
        if size < self.offset:  # the game relaunched and started a fresh file
            self.offset, self.buf = 0, b""
        if size == self.offset:
            return []
        try:
            with open(self.path, "rb") as f:
                f.seek(self.offset)
                chunk = f.read(size - self.offset)
        except OSError:
            return []
        self.offset += len(chunk)
        self.buf += chunk
        *lines, self.buf = self.buf.split(b"\n")
        out = []
        for line in lines:
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line.decode("utf-8", "replace")))
            except json.JSONDecodeError:
                pass
        return out


class Inbox:
    """inbox.txt: a heartbeat line plus the last few quips, rewritten atomically."""

    def __init__(self, path: Path):
        self.path = path
        self.quips: deque[tuple[int, str]] = deque(maxlen=8)
        self.lock = threading.Lock()
        self.last_id = 0

    def add(self, text: str) -> None:
        with self.lock:
            qid = max(int(time.time() * 1000), self.last_id + 1)
            self.last_id = qid
            self.quips.append((qid, text))
        self.write()

    def write(self) -> None:
        with self.lock:
            body = f"#alive {int(time.time())}\n" + "".join(f"{i}\t{t}\n" for i, t in self.quips)
        tmp = self.path.with_suffix(".tmp")
        for _ in range(10):  # Windows refuses the rename while the game has the file open
            try:
                tmp.write_text(body, encoding="utf-8")
                os.replace(tmp, self.path)
                return
            except OSError:
                time.sleep(0.05)


# --------------------------------------------------------------------------- turning events into words

def kmh(v) -> str:
    return f"{v} km/h" if v is not None else "unknown speed"


def as_list(x) -> list:
    """Lua sends an empty list as {}; accept both."""
    if isinstance(x, list):
        return x
    if isinstance(x, dict):
        return list(x.values())
    return []


def who(info: dict | None) -> str:
    """'Oda (Arasaka, boss)' from the mod's NPC info."""
    if not info:
        return "someone"
    name = info.get("name") or "someone"
    extra = [info["faction"]] if info.get("faction") and info.get("faction") not in name else []
    if "boss" in str(info.get("rank", "")).lower():
        extra.append("boss")
    return f"{name} ({', '.join(extra)})" if extra else name


def foes(summary: dict | None) -> str:
    if not summary:
        return ""
    factions = summary.get("factions") or {}
    groups = ", ".join(f"{n} {f}" for f, n in factions.items()) if isinstance(factions, dict) else ""
    names = ", ".join(as_list(summary.get("names")))
    bosses = as_list(summary.get("bosses"))
    txt = f"{summary.get('count', '?')} opponent(s)"
    if groups:
        txt += f" ({groups})"
    if names:
        txt += f", including {names}"
    if bosses:
        txt += f". BOSS: {', '.join(bosses)}"
    return txt


def items(lst) -> str:
    return ", ".join(f"{i.get('count', 1)}x {i.get('item')}" if (i.get("count") or 1) > 1 else str(i.get("item"))
                     for i in as_list(lst))


def describe(ev: dict, sess: "Session") -> str:
    d, kind = ev.get("data") or {}, ev.get("type")
    st = ev.get("state") or {}
    c = sess.counts
    if kind == "death":
        bits = [f"DIED. That's death #{c['death']} this session"]
        if d.get("inCombat"):
            bits.append("in the middle of a fight")
            if d.get("combatSeconds") is not None:
                bits.append(f"{d['combatSeconds']}s into it, after {d.get('killsThisFight') or 0} kills")
        if d.get("inVehicle"):
            bits.append("while in a vehicle")
        if not d.get("inCombat") and not d.get("inVehicle"):
            bits.append("and not even in combat")
        if d.get("killedBy"):
            bits.append(f"killed by {who(d['killedBy'])}")
        if d.get("fightingAgainst"):
            bits.append(f"fighting {foes(d['fightingAgainst'])}")
        return ", ".join(bits) + "."
    if kind == "session_start":
        if d.get("reloadAfterDeath"):
            return f"Reloaded a save after dying (reload #{c['reload']}). Back for more."
        return "Loaded into the game."
    if kind == "game_launch":
        return "Launched the game."
    if kind == "companion_joined":
        return ("You (HECKLR) just got switched on in the middle of their session. Say hi in character, "
                "and judge whatever the current state tells you.")
    if kind == "crash":
        return f"CRASHED {d.get('vehicle') or 'a vehicle'} going {kmh(d.get('fromKmh'))} to a dead stop. Crash #{c['crash']} this session."
    if kind == "speed_record":
        if not d.get("previous"):
            return f"Set their first top-speed record: {kmh(d.get('kmh'))} in {d.get('vehicle') or 'a vehicle'}."
        return (f"NEW TOP SPEED RECORD: {kmh(d.get('kmh'))} in {d.get('vehicle') or 'a vehicle'}, "
                f"beating their old best of {kmh(d.get('previous'))}.")
    if kind == "shopping":
        where = d.get("vendor") or ("a ripperdoc" if d.get("at") == "ripperdoc" else "a vendor")
        bits = [f"Went shopping at {where}"]
        if as_list(d.get("bought")):
            bits.append(f"bought {items(d['bought'])}")
        if as_list(d.get("sold")):
            bits.append(f"sold {items(d['sold'])}")
        if d.get("spent"):
            bits.append(f"{d['spent']:,} eddies spent")
        if d.get("earned"):
            bits.append(f"{d['earned']:,} eddies earned")
        return "; ".join(bits) + "."
    if kind == "fight_with":
        return f"In a fight with {foes(d)}."
    if kind == "dialogue":
        return f"{'V (the player)' if d.get('you') else d.get('speaker')} said: \"{d.get('text')}\""
    if kind == "conversation_ended":
        return ("A conversation just ended (it's under RECENT DIALOGUE). React to what was said, "
                "or to how V handled it. Don't just repeat their lines back.")
    if kind == "speed_demon":
        return f"Hit {kmh(d.get('kmh'))} in {d.get('vehicle') or 'a vehicle'} on city streets."
    if kind == "vehicle_enter":
        return f"Got into {d.get('vehicle') or 'a vehicle'}."
    if kind == "vehicle_exit":
        return f"Got out of {d.get('vehicle') or 'the vehicle'} after {d.get('seconds')}s, top speed {kmh(d.get('topKmh'))}."
    if kind == "heavy_damage":
        cause = {"vehicle": "while driving", "combat": "in combat", "unknown": "from who knows what"}.get(d.get("cause"), "")
        return f"Lost {d.get('lost')}% health in about a second {cause}. Now at {st.get('health')}%."
    if kind == "fall_damage":
        return f"Fell about {d.get('dropMeters')} m and lost {d.get('lost')}% health. Now at {st.get('health')}%."
    if kind == "low_health":
        return f"Health dropped to {st.get('health')}%."
    if kind == "combat_start":
        return "A fight started."
    if kind == "combat_end":
        txt = f"Won a fight: {d.get('seconds')}s, {d.get('kills')} kills, health went as low as {d.get('lowestHealth')}%"
        if d.get("against"):
            txt += f", against {foes(d['against'])}"
        return txt + (" (a very close call)." if (d.get("lowestHealth") or 100) < 15 else ".")
    if kind == "kill":
        where = " by running them over" if d.get("inVehicle") else ""
        name = f" ({who(d)})" if d.get("name") else ""
        if d.get("victim") == "civilian":
            return f"Took out a CIVILIAN{name}{where}. Civilian casualties this session: {c['civilian']}."
        if d.get("victim") == "police":
            return f"Took out a police officer{name}{where}. Cops dropped this session: {c['police']}."
        return f"Dropped {who(d) if d.get('name') else 'an enemy'}{where} ({d.get('how')})."
    if kind == "big_spend":
        return f"Spent {d.get('amount'):,} eddies. {d.get('balance'):,} left."
    if kind == "big_payday":
        return f"Gained {d.get('amount'):,} eddies. Balance now {d.get('balance'):,}."
    if kind == "level_up":
        return f"Leveled up to {d.get('level')}."
    if kind == "wanted_up":
        return f"Police heat went up to {d.get('stars')} star(s)."
    if kind == "wanted_cleared":
        return f"Shook off a {d.get('from')}-star police chase."
    if kind == "idle":
        return (f"Hasn't moved for {d.get('minutes')} minutes (could be a long conversation, "
                f"a cutscene, or they wandered off to make a sandwich).")
    if kind == "back_from_idle":
        return f"Finally moving again after {d.get('minutes')} minutes standing still."
    if kind == "objective":
        return f"New tracked objective: \"{d.get('text')}\"."
    if kind == "roast_request":
        return "The player pressed the ROAST ME button. They're asking for it: give them your best shot about how this session is going."
    if kind == "ambient":
        return "Nothing dramatic just happened. Comment on the general state of things, or reply with exactly SKIP if there's nothing worth saying."
    return f"{kind}: {json.dumps(d)}"


def priority(ev: dict) -> int:
    kind, d = ev.get("type"), ev.get("data") or {}
    if kind in ("death", "roast_request"):
        return 100
    if kind == "kill":
        return {"civilian": 80, "police": 55}.get(d.get("victim"), 5)
    if kind == "crash":
        return 75 if (d.get("fromKmh") or 0) >= 100 else 60
    if kind == "session_start":
        return 80 if d.get("reloadAfterDeath") else 45
    if kind == "combat_end":
        if (d.get("lowestHealth") or 100) < 15:
            return 70
        return 50 if (d.get("kills") or 0) >= 5 else 25
    if kind == "kill" and "boss" in str(d.get("rank", "")).lower():
        return 75
    if kind == "speed_record":
        return 55 if d.get("previous") else 40
    if kind == "shopping":
        return 60 if (d.get("spent") or 0) >= 10000 else 45
    if kind == "fight_with":
        return 70 if as_list(d.get("bosses")) else 35
    if kind == "dialogue":
        return 20 if d.get("you") else 0  # NPC lines are context; V's lines might get a jab
    return {
        "fall_damage": 70, "idle": 65, "wanted_up": 50, "level_up": 45, "big_spend": 40,
        "heavy_damage": 40, "big_payday": 35, "speed_demon": 35, "back_from_idle": 35,
        "wanted_cleared": 35, "low_health": 30, "objective": 20, "game_launch": 30, "companion_joined": 60,
        "conversation_ended": 45,
        "combat_start": 10, "vehicle_enter": 10, "vehicle_exit": 5,
    }.get(kind, 0)


class Session:
    def __init__(self):
        self.started = time.time()
        self.counts = {k: 0 for k in ("death", "reload", "crash", "civilian", "police", "kills", "fights", "fall_damage")}
        self.spent = 0
        self.earned = 0
        self.history: deque[tuple[float, str]] = deque(maxlen=14)
        self.quips: deque[str] = deque(maxlen=12)
        self.state: dict = {}
        self.muted = False
        self.voice: bool | None = None  # set by the in-game checkbox; None = use config.toml
        self.savagery: int | None = None  # set by the in-game slider; None = use config.toml
        self.dialogue: deque[tuple[float, str, str]] = deque(maxlen=16)  # (time, speaker, text)
        self.last_dialogue_at = 0.0
        self.conversation_lines = 0
        self.last_tick = 0.0

    def ingest(self, ev: dict) -> None:
        kind, d = ev.get("type"), ev.get("data") or {}
        if ev.get("state"):
            self.state = ev["state"]
        if kind == "death":
            self.counts["death"] += 1
        elif kind == "session_start" and d.get("reloadAfterDeath"):
            self.counts["reload"] += 1
        elif kind == "crash":
            self.counts["crash"] += 1
        elif kind == "fall_damage":
            self.counts["fall_damage"] += 1
        elif kind == "combat_end":
            self.counts["fights"] += 1
        elif kind == "kill":
            self.counts["kills"] += 1
            if d.get("victim") in ("civilian", "police"):
                self.counts[d["victim"]] += 1
        elif kind == "big_spend":
            self.spent += d.get("amount") or 0
        elif kind == "big_payday":
            self.earned += d.get("amount") or 0
        elif kind in ("muted", "unmuted"):
            self.muted = kind == "muted"
        elif kind in ("voice_on", "voice_off"):
            self.voice = kind == "voice_on"
        elif kind == "savagery" and d.get("level"):
            self.savagery = max(1, min(6, int(d["level"])))
        elif kind == "game_launch":
            self.muted = bool(d.get("muted"))
            if d.get("voice") is not None:
                self.voice = bool(d["voice"])
            if d.get("savagery"):
                self.savagery = max(1, min(6, int(d["savagery"])))
        elif kind == "dialogue":
            self.dialogue.append((time.time(), "V" if d.get("you") else str(d.get("speaker") or "someone"),
                                  str(d.get("text") or "")))
            self.last_dialogue_at = time.time()
            self.conversation_lines += 1
        if kind == "tick":
            self.last_tick = time.time()

    def remember(self, ev: dict) -> None:
        if ev.get("type") in CONTROL_EVENTS or ev.get("type") == "dialogue":  # dialogue has its own transcript
            return
        ev["_remembered"] = True
        self.history.append((time.time(), describe(ev, self)))

    def stats_line(self) -> str:
        c = self.counts
        mins = int((time.time() - self.started) / 60)
        tally = [("deaths", c["death"]), ("reloads after death", c["reload"]), ("car crashes", c["crash"]),
                 ("enemies dropped", c["kills"] - c["civilian"] - c["police"]), ("civilians killed", c["civilian"]),
                 ("cops killed", c["police"]), ("fights won", c["fights"]), ("bad falls", c["fall_damage"])]
        parts = [f"{mins} min into the session"] + [f"{name} {n}" for name, n in tally if n]
        if self.spent:
            parts.append(f"eddies spent {self.spent:,}")
        if self.earned:
            parts.append(f"eddies earned {self.earned:,}")
        return ", ".join(parts)

    def state_line(self) -> str:
        st, bits = self.state, []
        if st.get("health") is not None:
            bits.append(f"health {st['health']}%")
        if st.get("level") is not None:
            bits.append(f"level {st['level']}")
        if st.get("money") is not None:
            bits.append(f"{st['money']:,} eddies")
        if st.get("inVehicle"):
            bits.append(f"driving {st.get('vehicle') or 'something'} at {kmh(st.get('kmh'))}")
        if st.get("inCombat"):
            bits.append("in combat")
        if st.get("wanted"):
            bits.append(f"wanted level {st['wanted']}")
        if st.get("objective"):
            bits.append(f"tracked objective: \"{st['objective']}\"")
        if st.get("hour") is not None:
            bits.append(f"in-game time {st['hour']:02d}:00")
        return ", ".join(bits) or "unknown"


def build_system(cfg: dict) -> str:
    # The tone (savagery, swearing, length) changes from the in-game slider, so it goes in each prompt instead.
    return (HERE / "persona.md").read_text(encoding="utf-8").strip()


def savagery(cfg: dict, sess: "Session") -> int:
    return sess.savagery or cfg["savagery"]


def max_words(cfg: dict, sess: "Session") -> int:
    base = int(cfg["max_words"])
    return max(base, 32) if savagery(cfg, sess) >= 6 else base  # rants need a little room


def tone(cfg: dict, sess: "Session") -> str:
    level = savagery(cfg, sess)
    if not cfg["profanity"]:
        swearing = "Keep it clean: no real swear words (made-up ones are fine)."
    elif level >= 6:
        swearing = "Swear constantly and creatively. Fuck, shit, ass, dipshit: go wild."
    elif level >= 4:
        swearing = "Swear freely."
    else:
        swearing = "Swearing is allowed when it lands."
    return f"TONE: {SAVAGERY[level]} {swearing} Keep it under {max_words(cfg, sess)} words."


def build_prompt(batch: list[dict], sess: Session, has_image: bool, cfg: dict | None = None) -> str:
    now = time.time()
    out = ["BACKGROUND (for callbacks only; don't recite it):",
           f"- Session so far: {sess.stats_line()}.", f"- Current state: {sess.state_line()}."]
    in_history = sum(1 for ev in batch if ev.get("_remembered"))  # already logged by remember()
    earlier = list(sess.history)[: -in_history or None]
    if earlier:
        out.append("EARLIER (oldest first):")
        out += [f"- {int(now - t)}s ago: {txt}" for t, txt in earlier[-10:]]
    talk = [(t, spk, txt) for t, spk, txt in sess.dialogue if now - t < 180]
    if talk:
        out.append("RECENT DIALOGUE (what characters said out loud, oldest first):")
        out += [f"- {spk}: {txt}" for _, spk, txt in talk[-12:]]
    if sess.quips:
        out.append("YOUR RECENT LINES. Every joke, callback, nickname and phrase in these is used up; find new material:")
        out += [f"- {q}" for q in sess.quips]
    out.append("JUST HAPPENED (react to this):")
    out += [f"- {describe(ev, sess)}" for ev in batch]
    if has_image:
        out.append("A screenshot of the moment is attached.")
    if cfg is not None:
        out.append(tone(cfg, sess))
    out.append("Your line:")
    return "\n".join(out)


def clean(text: str, max_words: int) -> str | None:
    text = " ".join((text or "").split())
    for a, b in (("\u2019", "'"), ("\u2018", "'"), ("\u201c", '"'), ("\u201d", '"'),
                 ("\u2014", " - "), ("\u2013", "-"), ("\u2026", "...")):
        text = text.replace(a, b)
    text = text.encode("ascii", "ignore").decode()
    for prefix in ("HECKLR:", "HECKLR//", "Heckler:"):
        if text.upper().startswith(prefix.upper()):
            text = text[len(prefix):].strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
        text = text[1:-1].strip()
    if not text or text.upper().rstrip(".") == "SKIP":
        return None
    words = text.split()
    if len(words) > max_words + 12:
        text = " ".join(words[: max_words + 12]).rstrip(",;") + "..."
    return text


# --------------------------------------------------------------------------- Claude backends

class ClaudeCodeBackend:
    """Headless Claude Code (`claude -p`): uses whatever account Claude Code is logged into,
    including a Pro/Max subscription."""

    def __init__(self, cfg: dict, system: str):
        exe = cfg.get("claude_path") or shutil.which("claude")
        if not exe:
            raise SystemExit("Can't find the `claude` command. Install Claude Code and run `claude` once to log in, "
                             "or set claude_path in config.toml.")
        self.exe = exe
        self.cfg = cfg
        STATE_DIR.mkdir(exist_ok=True)
        self.workdir = STATE_DIR  # neutral folder, so no project CLAUDE.md gets pulled in
        self.system_file = STATE_DIR / "system_prompt.md"
        self.system_file.write_text(system, encoding="utf-8")

    def quip(self, prompt: str, image_b64: str | None) -> str | None:
        content: list[dict] = []
        if image_b64:
            content.append({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": image_b64}})
        content.append({"type": "text", "text": prompt})
        msg = json.dumps({"type": "user", "message": {"role": "user", "content": content}})
        cmd = [self.exe, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
               "--system-prompt-file", str(self.system_file), "--tools", "", "--no-session-persistence",
               "--model", self.cfg["model"]]
        if self.cfg.get("effort"):
            cmd += ["--effort", self.cfg["effort"]]
        proc = subprocess.run(cmd, input=msg + "\n", capture_output=True, text=True, encoding="utf-8",
                              errors="replace", cwd=self.workdir, timeout=90)
        result = None
        for line in proc.stdout.splitlines():
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            if obj.get("type") == "result":
                if obj.get("is_error"):
                    raise RuntimeError(obj.get("result") or "Claude Code reported an error")
                result = obj.get("result")
        if result is None:
            err = (proc.stderr or proc.stdout or "").strip().splitlines()
            raise RuntimeError(err[-1] if err else f"claude exited with code {proc.returncode}")
        return result


class ApiBackend:
    """Anthropic API with ANTHROPIC_API_KEY (billed per token, separate from a subscription)."""

    def __init__(self, cfg: dict, system: str):
        try:
            import anthropic
        except ImportError:
            raise SystemExit("The api backend needs the SDK: pip install anthropic")
        self.anthropic = anthropic
        self.client = anthropic.Anthropic()
        self.system = system
        self.model = cfg["model"] if cfg["model"].startswith("claude-") else "claude-opus-5-5"
        self.effort = cfg.get("effort") or "low"

    def quip(self, prompt: str, image_b64: str | None) -> str | None:
        content: list[dict] = []
        if image_b64:
            content.append({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": image_b64}})
        content.append({"type": "text", "text": prompt})
        kwargs = dict(
            model=self.model,
            max_tokens=2048,
            system=[{"type": "text", "text": self.system, "cache_control": {"type": "ephemeral"}}],
            messages=[{"role": "user", "content": content}],
            output_config={"effort": self.effort},
        )
        if "haiku" not in self.model:
            # If a safety classifier declines, retry on a fallback model in the same call.
            kwargs.update(betas=["server-side-fallback-2026-07-01"], fallbacks="default")
            resp = self.client.beta.messages.create(**kwargs)
        else:
            resp = self.client.messages.create(**kwargs)
        if resp.stop_reason == "refusal":
            return None
        return "".join(b.text for b in resp.content if b.type == "text")


class EchoBackend:
    """No Claude at all: prints the prompt. For testing the plumbing."""

    def __init__(self, cfg: dict, system: str):
        log("echo backend: prompts are printed, Claude isn't called", DIM)
        self.n = 0

    def quip(self, prompt: str, image_b64: str | None) -> str | None:
        self.n += 1
        print(DIM + "\n".join("    | " + line for line in prompt.splitlines()) + RST, flush=True)
        last = prompt.split("JUST HAPPENED")[-1].split(":", 1)[1].strip().splitlines()[0]
        return f"[echo #{self.n}] {last[2:80]}"


BACKENDS = {"claude-code": ClaudeCodeBackend, "api": ApiBackend, "echo": EchoBackend}


# --------------------------------------------------------------------------- screenshots and voice

class Screenshotter:
    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.ok = False
        try:
            import mss  # noqa: F401
            from PIL import Image  # noqa: F401
            self.ok = True
        except ImportError:
            log("screenshots are on but mss/pillow aren't installed: pip install mss pillow", RED)

    def grab(self) -> str | None:
        if not self.ok:
            return None
        try:
            import mss
            from PIL import Image
            with mss.mss() as sct:
                mons = sct.monitors
                mon = mons[min(int(self.cfg["screenshot_monitor"]), len(mons) - 1)]
                raw = sct.grab(mon)
            img = Image.frombytes("RGB", raw.size, raw.rgb)
            w = int(self.cfg["screenshot_max_width"])
            if img.width > w:
                img = img.resize((w, round(img.height * w / img.width)))
            out = io.BytesIO()
            img.save(out, "JPEG", quality=70)
            return base64.standard_b64encode(out.getvalue()).decode()
        except Exception as e:  # a failed screenshot should never cost a quip
            log(f"screenshot failed: {e}", RED)
            return None


def _ps_quote(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


PIPER_VOICES = {
    "en_US-ryan-high": "US male, clear and expressive (default)",
    "en_US-norman-medium": "US male, deeper",
    "en_US-joe-medium": "US male, casual",
    "en_US-hfc_male-medium": "US male, flat and dry",
    "en_GB-alan-medium": "British male",
    "en_GB-northern_english_male-medium": "Northern English male",
    "en_US-lessac-high": "US female, clear",
    "en_US-amy-medium": "US female",
    "en_US-kristin-medium": "US female, warm",
}
PIPER_SAMPLES = "https://rhasspy.github.io/piper-samples/"


class WindowsSpeech:
    """Windows' built-in speech engine (robotic, but always there). One PowerShell process
    stays running and speaks lines from stdin in order."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.proc: subprocess.Popen | None = None

    def _script(self) -> str:
        name = self.cfg.get("voice_name") or ""
        select = f"try {{ $s.SelectVoice({_ps_quote(name)}) }} catch {{ }};" if name else ""
        rate = max(-10, min(10, int(self.cfg.get("voice_rate", 1))))
        return ("Add-Type -AssemblyName System.Speech;"
                "$s = New-Object System.Speech.Synthesis.SpeechSynthesizer;"
                "$s.SetOutputToDefaultAudioDevice();"
                f"{select}$s.Rate = {rate}; $s.Volume = 100;"
                "while ($true) { $l = [Console]::In.ReadLine(); if ($l -eq $null) { break };"
                " if ($l.Trim()) { $s.Speak($l) } }")

    def speak(self, text: str) -> None:
        if os.name != "nt":
            return self._speak_other(text)
        if self.proc is None or self.proc.poll() is not None:
            self.proc = subprocess.Popen(
                ["powershell", "-NoProfile", "-Command", self._script()],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        self.proc.stdin.write((text + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def _speak_other(self, text: str) -> None:
        if sys.platform == "darwin":
            subprocess.run(["say", text], timeout=60)
            return
        for tool in ("spd-say", "espeak"):
            if shutil.which(tool):
                subprocess.run([tool, "--wait", text] if tool == "spd-say" else [tool, text], timeout=60)
                return
        raise RuntimeError("no speech engine found (install espeak)")

    def close(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(timeout=60)


def play_wav(path: Path) -> None:
    """Plays a WAV file and returns when it's done."""
    if os.name == "nt":
        import winsound
        winsound.PlaySound(str(path), winsound.SND_FILENAME)
    elif sys.platform == "darwin":
        subprocess.run(["afplay", str(path)], timeout=120)
    else:
        for tool in ("paplay", "aplay", "ffplay"):
            if shutil.which(tool):
                extra = ["-nodisp", "-autoexit", "-loglevel", "quiet"] if tool == "ffplay" else []
                subprocess.run([tool, *extra, str(path)], timeout=120)
                return
        raise RuntimeError("no audio player found (install pulseaudio-utils or alsa-utils)")


def ensure_package(module: str, package: str):
    """Imports `module`, pip-installing `package` the first time if needed."""
    import importlib
    try:
        return importlib.import_module(module)
    except ImportError:
        pass
    log(f"Installing the natural voice engine (pip install {package}), one time only...", CYN)
    proc = subprocess.run([sys.executable, "-m", "pip", "install", "--disable-pip-version-check", package],
                          capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"couldn't install {package}: " + (proc.stderr.strip().splitlines() or ["?"])[-1])
    import site
    importlib.invalidate_caches()
    try:
        site.addsitedir(site.getusersitepackages())  # pip may have done a per-user install
    except Exception:
        pass
    return importlib.import_module(module)


def download(url: str, dest: Path) -> None:
    import urllib.request
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    with urllib.request.urlopen(url, timeout=60) as r, open(part, "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        done, shown = 0, -1
        log(f"Downloading {dest.name}" + (f" ({total // 1_000_000} MB)..." if total else "..."), CYN)
        while chunk := r.read(1 << 20):
            f.write(chunk)
            done += len(chunk)
            if total and done * 4 // total > shown:  # 25% steps
                shown = done * 4 // total
                if 0 < shown < 4:
                    log(f"  {dest.name}: {shown * 25}%", DIM)
    os.replace(part, dest)


def write_wav(out: Path, samples, rate: int) -> None:
    import wave
    import numpy as np
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype("<i2").tobytes()
    with wave.open(str(out), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(pcm)


KOKORO_FILES = "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/"
KOKORO_VOICES = {
    "am_michael": "US male, natural and warm (default)",
    "am_puck": "US male, playful",
    "am_fenrir": "US male, rougher",
    "am_eric": "US male",
    "am_onyx": "US male, deep",
    "bm_george": "British male",
    "bm_lewis": "British male, deeper",
    "af_heart": "US female, the most natural one",
    "af_bella": "US female",
    "bf_emma": "British female",
}


class KokoroSpeech:
    """Kokoro: free neural text-to-speech that runs on your PC and sounds close to the paid
    services. The first run installs kokoro-onnx and downloads the model (~350 MB)."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.kokoro = None
        self.ready = threading.Event()
        threading.Thread(target=self._prepare, daemon=True).start()

    def _prepare(self) -> None:
        try:
            mod = ensure_package("kokoro_onnx", "kokoro-onnx")
            folder = STATE_DIR / "voices" / "kokoro"
            files = {}
            for name in ("kokoro-v1.0.onnx", "voices-v1.0.bin"):
                files[name] = folder / name
                if not files[name].exists():
                    download(KOKORO_FILES + name, files[name])
            self.kokoro = mod.Kokoro(str(files["kokoro-v1.0.onnx"]), str(files["voices-v1.0.bin"]))
            voice = self.voice()
            if voice not in self.kokoro.get_voices():
                log(f"kokoro_voice '{voice}' doesn't exist, using am_michael. See --list-voices.", RED)
                self.cfg["kokoro_voice"] = "am_michael"
            log(f"natural voice ready (Kokoro, {self.voice()})", CYN)
        except Exception as e:
            self.kokoro = None
            log(f"Kokoro voice unavailable, using the Windows voice: {e}", RED)
        finally:
            self.ready.set()

    def voice(self) -> str:
        return str(self.cfg.get("kokoro_voice") or "am_michael")

    def render(self, text: str, out: Path) -> bool:
        if not self.ready.is_set() or self.kokoro is None:
            return False
        voice = self.voice()
        lang = "en-gb" if voice.startswith("b") else "en-us"
        speed = max(0.5, min(2.0, float(self.cfg.get("voice_speed") or 1.0)))
        samples, rate = self.kokoro.create(text, voice=voice, speed=speed, lang=lang)
        write_wav(out, samples, rate)
        return True


class PiperSpeech:
    """Piper: free neural text-to-speech that runs on your PC. Sounds far more natural than the
    Windows voice. The first run installs the piper-tts package and downloads the voice (60-120 MB)."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.voice = None
        self.ready = threading.Event()
        self.error: str | None = None
        threading.Thread(target=self._prepare, daemon=True).start()

    def _import(self):
        return ensure_package("piper", "piper-tts").PiperVoice

    def _model_path(self) -> Path:
        name = str(self.cfg.get("piper_voice") or "en_US-ryan-high")
        if name.endswith(".onnx"):  # a model file you downloaded yourself
            return Path(name).expanduser()
        folder = STATE_DIR / "voices"
        onnx = folder / f"{name}.onnx"
        cfg_json = folder / f"{name}.onnx.json"
        if onnx.exists() and cfg_json.exists():
            return onnx
        try:
            lang, speaker, quality = name.split("-")
        except ValueError:
            raise RuntimeError(f"piper_voice '{name}' should look like en_US-ryan-high")
        base = (f"https://huggingface.co/rhasspy/piper-voices/resolve/main/"
                f"{lang.split('_')[0]}/{lang}/{speaker}/{quality}/{name}")
        for url, dest in ((base + ".onnx.json", cfg_json), (base + ".onnx", onnx)):
            download(url, dest)
        return onnx

    def _prepare(self) -> None:
        try:
            PiperVoice = self._import()
            path = self._model_path()
            self.voice = PiperVoice.load(str(path))
            log(f"natural voice ready ({path.stem})", CYN)
        except Exception as e:
            self.error = str(e)
            log(f"natural voice unavailable, using the Windows voice: {e}", RED)
        finally:
            self.ready.set()

    def render(self, text: str, out: Path) -> bool:
        if not self.ready.is_set() or self.voice is None:
            return False
        import wave
        syn = None
        speed = float(self.cfg.get("voice_speed") or 1.0)
        if speed != 1.0:
            from piper import SynthesisConfig
            syn = SynthesisConfig(length_scale=1.0 / max(0.5, min(2.0, speed)))
        with wave.open(str(out), "wb") as wf:
            self.voice.synthesize_wav(text, wf, syn_config=syn)
        return True


class ElevenLabsSpeech:
    """ElevenLabs: the most natural voices. Needs an ElevenLabs API key and uses its credits."""

    def __init__(self, cfg: dict):
        self.key = os.environ.get("ELEVENLABS_API_KEY") or cfg.get("elevenlabs_api_key") or ""
        self.voice_id = cfg.get("elevenlabs_voice_id") or ""
        self.model = cfg.get("elevenlabs_model") or "eleven_flash_v2_5"
        self.error = None
        if not self.key:
            self.error = "set ELEVENLABS_API_KEY (or elevenlabs_api_key in config.toml)"
        elif not self.voice_id:
            self.error = "set elevenlabs_voice_id in config.toml"
        if self.error:
            log(f"ElevenLabs voice unavailable: {self.error}", RED)

    def render(self, text: str, out: Path) -> bool:
        if self.error:
            return False
        import urllib.request
        import wave
        req = urllib.request.Request(
            f"https://api.elevenlabs.io/v1/text-to-speech/{self.voice_id}?output_format=pcm_22050",
            data=json.dumps({"text": text, "model_id": self.model}).encode(),
            headers={"xi-api-key": self.key, "Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=30) as r:
            pcm = r.read()
        with wave.open(str(out), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(22050)
            wf.writeframes(pcm)
        return True


class Voice:
    """Reads lines aloud one at a time, so two quips never talk over each other.
    Uses the configured engine and falls back (ElevenLabs -> Piper -> Windows) if one isn't working."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        engine = str(cfg.get("voice_engine") or "kokoro").lower()
        self.engines: list = []
        if engine == "elevenlabs":
            self.engines.append(ElevenLabsSpeech(cfg))
        if engine in ("elevenlabs", "kokoro"):
            self.engines.append(KokoroSpeech(cfg))
        if engine == "piper":
            self.engines.append(PiperSpeech(cfg))
        self.fallback = WindowsSpeech(cfg)
        self.lines: deque[str] = deque()
        self.wake = threading.Event()
        self.speaking = False
        self.n = 0
        (STATE_DIR / "tts").mkdir(parents=True, exist_ok=True)
        threading.Thread(target=self._run, daemon=True).start()

    def say(self, text: str) -> None:
        self.lines.append(text)
        self.wake.set()

    def _speak(self, text: str) -> None:
        for engine in self.engines:
            self.n += 1
            out = STATE_DIR / "tts" / f"line{self.n % 4}.wav"
            try:
                if engine.render(text, out):
                    play_wav(out)
                    return
            except Exception as e:
                log(f"{type(engine).__name__} failed, trying the next voice: {e}", RED)
        self.fallback.speak(text)

    def _run(self) -> None:
        while True:
            self.wake.wait()
            self.wake.clear()
            while self.lines:
                text = self.lines.popleft()
                self.speaking = True
                try:
                    self._speak(text)
                except Exception as e:
                    log(f"voice failed: {e}", RED)
                finally:
                    self.speaking = False

    def wait_ready(self, timeout: float = 600) -> None:
        for engine in self.engines:
            if hasattr(engine, "ready"):
                engine.ready.wait(timeout)

    def finish(self) -> None:
        while self.lines or self.speaking:
            time.sleep(0.2)
        self.fallback.close()


def list_voices() -> int:
    print("Kokoro voices (voice_engine = \"kokoro\", the default):")
    for name, desc in KOKORO_VOICES.items():
        print(f"  {name:38} {desc}")
    print("  Put the name in config.toml:  kokoro_voice = 'bm_george'")
    print("\nPiper voices (voice_engine = \"piper\"). Listen to them at " + PIPER_SAMPLES)
    for name, desc in PIPER_VOICES.items():
        print(f"  {name:38} {desc}")
    print("  ...and many more on that page. Put the name in config.toml:  piper_voice = 'en_GB-alan-medium'")
    print("\nWindows voices (voice_engine = \"windows\"):")
    if os.name == "nt":
        script = ("Add-Type -AssemblyName System.Speech;"
                  "(New-Object System.Speech.Synthesis.SpeechSynthesizer).GetInstalledVoices() |"
                  " ForEach-Object { '  ' + $_.VoiceInfo.Name + '  (' + $_.VoiceInfo.Gender + ')' }")
        subprocess.run(["powershell", "-NoProfile", "-Command", script])
        print("  Put the name in config.toml:  voice_name = 'Microsoft David Desktop'")
    else:
        print("  (only on Windows)")
    return 0


# --------------------------------------------------------------------------- the loop

class Heckler:
    def __init__(self, cfg: dict, mod_dir: Path, backend_name: str, from_start: bool = False):
        self.cfg = cfg
        self.mod_dir = mod_dir
        system = build_system(cfg)
        self.backend = BACKENDS[backend_name](cfg, system)
        self.tail = EventTail(mod_dir / "events.jsonl", from_start=from_start)
        self.inbox = Inbox(mod_dir / "inbox.txt")
        self.sess = Session()
        self.shots = Screenshotter(cfg) if cfg["screenshots"] else None
        self.pending: list[dict] = []
        self.busy = threading.Event()
        self.last_quip_at = 0.0
        self.last_event_at = time.time()
        self.min_gap, self.threshold = CHATTINESS[cfg["chattiness"]]
        self.reel = open(HERE / "highlight_reel.txt", "a", encoding="utf-8")
        self.voice = Voice(cfg)
        self.started_at = time.time()
        self.heard_from_game = False
        self.hinted = False
        if not from_start:
            self.catch_up()

    def catch_up(self) -> None:
        """If the game is already running, read what happened so far without commenting on all of it."""
        path = self.mod_dir / "events.jsonl"
        try:
            if time.time() - path.stat().st_mtime > 120:
                return  # left over from an earlier run
            lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            return
        events = []
        for line in lines:
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                pass
        for ev in events:
            self.sess.ingest(ev)
            self.sess.remember(ev)
        if any(ev.get("type") == "session_start" for ev in events):
            self.heard_from_game = True
            log("game already running: caught up on what happened so far", CYN)
            self.pending.append({"type": "companion_joined", "data": {}, "_rx": time.time()})

    def voice_on(self) -> bool:
        return self.sess.voice if self.sess.voice is not None else bool(self.cfg["voice"])

    # A batch is a burst of related events (heavy hit -> low health -> death) sent as one prompt.
    def pick_batch(self, now: float) -> list[dict] | None:
        sess = self.sess
        if sess.conversation_lines and now - sess.last_dialogue_at > 6:  # a conversation went quiet
            if sess.conversation_lines >= 4:
                self.pending.append({"type": "conversation_ended", "data": {}, "_rx": now})
            sess.conversation_lines = 0
        if self.pending:
            top = max(priority(e) for e in self.pending)
            newest = max(e["_rx"] for e in self.pending)
            oldest = min(e["_rx"] for e in self.pending)
            # don't talk over the characters: hold anything short of urgent while someone's speaking
            if top < MUST_SAY and now - sess.last_dialogue_at < 3.5 and now - oldest < 25:
                return None
            settle = 0.7 if top >= MUST_SAY else 1.8
            if now - newest < settle and now - oldest < 6:
                return None
            since = now - self.last_quip_at
            big_gap = max(10, self.min_gap / 3)
            if self.sess.muted:
                asked = [e for e in self.pending if e.get("type") == "roast_request"]
                self.pending = []
                return asked or None
            if ((top >= MUST_SAY and since >= HARD_GAP) or (top >= BIG and since >= big_gap)
                    or (top >= self.threshold and since >= self.min_gap)):
                batch, self.pending = self.pending, []
                return batch
            # not worth a line yet: drop the small stuff, let big moments wait a little
            def keep(e):
                p, age = priority(e), now - e["_rx"]
                return (p >= MUST_SAY and age < MUST_SAY_MAX_AGE) or (p >= BIG and age < BIG_MAX_AGE)
            self.pending = [e for e in self.pending if keep(e)]
            return None

        amb = self.cfg["ambient_minutes"]
        game_running = now - self.sess.last_tick < 100
        if amb and game_running and not self.sess.muted and now - max(self.last_quip_at, self.last_event_at) > amb * 60:
            self.last_event_at = now
            return [{"type": "ambient", "data": {}, "_rx": now}]
        return None

    def run_batch(self, batch: list[dict]) -> None:
        try:
            kinds = {e["type"] for e in batch}
            image = None
            if self.shots and kinds & set(self.cfg["screenshot_events"]):
                image = self.shots.grab()
            prompt = build_prompt(batch, self.sess, image is not None, self.cfg)
            t0 = time.time()
            raw = self.backend.quip(prompt, image)
            text = clean(raw, max_words(self.cfg, self.sess))
            if text is None:
                log("(HECKLR chose silence)", DIM)
                return
            self.sess.quips.append(text)
            self.inbox.add(text)
            self.last_quip_at = time.time()
            log(f"HECKLR: {text}  {DIM}({time.time() - t0:.1f}s){RST}", YEL)
            self.reel.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')}  [{', '.join(sorted(kinds))}]  {text}\n")
            self.reel.flush()
            if self.voice_on():
                self.voice.say(text)
        except subprocess.TimeoutExpired:
            log("Claude took too long; skipping that one", RED)
        except Exception as e:
            log(f"Claude call failed: {e}", RED)
            self.last_quip_at = time.time()  # back off instead of hammering a failing backend
        finally:
            self.busy.clear()

    def loop(self, stop: threading.Event | None = None) -> None:
        stop = stop or threading.Event()
        last_beat = 0.0
        while not stop.is_set():
            now = time.time()
            if now - last_beat >= 5:
                self.inbox.write()
                last_beat = now
            if not self.heard_from_game and not self.hinted and now - self.started_at > 90:
                self.hinted = True
                log("Nothing from the game yet. In game, open the CET overlay: you should see a 'HECKLR settings' "
                    "window and '[HECKLR] online' in the CET console. If not, the mod isn't loaded: check that "
                    "Cyber Engine Tweaks works and that HECKLR is enabled and deployed in Vortex.", RED)
            for ev in self.tail.poll():
                if not self.heard_from_game:
                    self.heard_from_game = True
                    log("connected to the game", CYN)
                ev["_rx"] = now
                self.sess.ingest(ev)
                self.sess.remember(ev)
                kind = ev.get("type")
                if kind in CONTROL_EVENTS:
                    if kind != "tick":
                        if kind == "savagery":
                            lvl = self.sess.savagery or self.cfg["savagery"]
                            log(f"savagery set to {lvl} ({SAVAGERY_NAMES[lvl]}) from in game", CYN)
                        else:
                            log(f"HECKLR {kind.replace('_', ' ')} from in game", CYN)
                    continue
                self.last_event_at = now
                self.pending.append(ev)
                log(f"event: {describe(ev, self.sess)}", DIM)
            if not self.busy.is_set():
                batch = self.pick_batch(now)
                if batch:
                    self.busy.set()
                    threading.Thread(target=self.run_batch, args=(batch,), daemon=True).start()
            stop.wait(0.25)


# --------------------------------------------------------------------------- simulation

SCRIPT = [
    (1, "game_launch", {"modVersion": "sim", "muted": False}, {}),
    (2, "session_start", {"reloadAfterDeath": False}, {"health": 100, "money": 8200, "level": 12, "objective": "Meet Rogue at the Afterlife", "hour": 22}),
    (1, "dialogue", {"speaker": "Jackie", "text": "V, you sure about this? Rogue doesn't do second chances.", "you": False}, {}),
    (2, "dialogue", {"speaker": "V", "text": "Relax. I'm a professional.", "you": True}, {}),
    (2, "dialogue", {"speaker": "Jackie", "text": "Last time you said that, you drove us into a noodle stand.", "you": False}, {}),
    (2, "dialogue", {"speaker": "V", "text": "That noodle stand came out of nowhere.", "you": True}, {}),
    (9, "vehicle_enter", {"vehicle": "Quadra Type-66 Javelina"}, {"inVehicle": True, "vehicle": "Quadra Type-66 Javelina", "kmh": 0}),
    (4, "speed_record", {"kmh": 214, "previous": 188, "vehicle": "Quadra Type-66 Javelina"}, {"kmh": 196}),
    (1, "kill", {"victim": "civilian", "how": "killed", "inVehicle": True, "name": "Pedestrian"}, {}),
    (1, "wanted_up", {"stars": 2}, {"wanted": 2}),
    (2, "crash", {"fromKmh": 171, "vehicle": "Quadra Type-66 Javelina"}, {"kmh": 0, "health": 62}),
    (6, "crash", {"fromKmh": 88, "vehicle": "Quadra Type-66 Javelina"}, {"kmh": 0, "health": 51}),
    (4, "vehicle_exit", {"vehicle": "Quadra Type-66 Javelina", "seconds": 64, "topKmh": 214}, {"inVehicle": False, "kmh": None}),
    (3, "combat_start", {}, {"inCombat": True}),
    (3, "fight_with", {"count": 4, "names": ["Maelstrom Ganger", "Royce"], "factions": {"Maelstrom": 4}, "bosses": ["Royce"]}, {}),
    (2, "kill", {"victim": "enemy", "how": "killed", "name": "Maelstrom Ganger", "faction": "Maelstrom"}, {}),
    (1, "heavy_damage", {"lost": 44, "cause": "combat"}, {"health": 7}),
    (0.5, "low_health", {}, {"health": 7}),
    (1, "death", {"inCombat": True, "combatSeconds": 9, "killsThisFight": 1, "killedBy": {"name": "Royce", "faction": "Maelstrom", "rank": "Boss"}}, {"health": 0}),
    (6, "session_start", {"reloadAfterDeath": True}, {"health": 100, "inCombat": False, "wanted": 0}),
    (4, "shopping", {"at": "vendor", "vendor": "Wilson", "bought": [{"item": "Rifle Ammo", "count": 300}, {"item": "Pink Flamingo Lawn Ornament", "count": 1}], "sold": [{"item": "Pistol", "count": 7}], "spent": 27500, "earned": 1400}, {"money": 1200}),
    (6, "fall_damage", {"lost": 52, "cause": "fall", "dropMeters": 14.5}, {"health": 48}),
    (6, "roast_request", {}, {}),
]


def simulate(tmp: Path, stop: threading.Event, speed: float) -> None:
    path = tmp / "events.jsonl"
    path.write_text("")
    state = {"health": 100, "money": 8200, "level": 12, "inCombat": False, "inVehicle": False, "wanted": 0, "hour": 22}
    seq = 0
    for delay, kind, data, st in SCRIPT:
        if stop.wait(delay * speed):
            return
        state.update(st)
        seq += 1
        line = {"seq": seq, "t": int(time.time()), "type": kind, "data": data, "state": dict(state)}
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(line) + "\n")
    stop.wait(30 * speed)
    stop.set()


# --------------------------------------------------------------------------- main

def main() -> int:
    _enable_ansi()
    ap = argparse.ArgumentParser(description="HECKLR: Claude heckles your Cyberpunk 2077 run.")
    ap.add_argument("--config", type=Path, help="path to config.toml")
    ap.add_argument("--install", action="store_true", help="copy the CET mod into the game folder and exit")
    ap.add_argument("--simulate", action="store_true", help="play back a fake session (no game needed)")
    ap.add_argument("--sim-speed", type=float, default=1.0, help="multiply the fake session's delays")
    ap.add_argument("--backend", choices=sorted(BACKENDS), help="override the backend from config.toml")
    ap.add_argument("--model", help="override the model from config.toml")
    ap.add_argument("--list-voices", action="store_true", help="show the voices you can pick with voice_name")
    ap.add_argument("--say", metavar="TEXT", help="speak TEXT with the configured voice and exit (voice test)")
    args = ap.parse_args()
    if args.list_voices:
        return list_voices()

    cfg = load_config(args.config)
    if args.model:
        cfg["model"] = args.model
    if args.say:
        v = Voice(cfg)
        v.wait_ready()  # first run: install + download before testing
        v.say(args.say)
        time.sleep(0.3)
        v.finish()
        return 0
    if args.install:
        if packaged_mod_dir():
            log(f"Already installed (by your mod manager) at {packaged_mod_dir()}. Nothing to do.", CYN)
            return 0
        return install(cfg)
    backend = args.backend or cfg["backend"]
    if backend == "api" and not cfg["model"].startswith("claude-"):
        cfg["model"] = "claude-opus-5-5"

    print(f"{RED}HECKLR//{RST} {DIM}backend={backend} model={cfg['model']} savagery={cfg['savagery']} "
          f"chattiness={cfg['chattiness']} voice={cfg['voice_engine'] if cfg['voice'] else 'off'}{RST}")
    if "_path" not in cfg and not args.simulate:
        log("No config.toml found; using defaults. Copy config.example.toml to config.toml to change them.", DIM)

    stop = threading.Event()
    if args.simulate:
        tmp = Path(tempfile.mkdtemp(prefix="heckler-sim-"))
        cfg["ambient_minutes"] = 0
        h = Heckler(cfg, tmp, backend, from_start=True)
        threading.Thread(target=simulate, args=(tmp, stop, args.sim_speed), daemon=True).start()
        log(f"simulating a session in {tmp}", CYN)
    else:
        mod_dir = resolve_mod_dir(cfg)
        if mod_dir is None:
            log("Can't find Cyberpunk 2077 yet. Start the game and I'll find it, or set game_dir in config.toml.", CYN)
            try:
                while mod_dir is None:
                    time.sleep(5)
                    mod_dir = resolve_mod_dir(cfg)
            except KeyboardInterrupt:
                return 0
        if in_mod_package() and mod_dir != packaged_mod_dir():
            log(f"(running from {HERE.parent}, which is a mod-manager copy; the game is elsewhere)", DIM)
        if not (mod_dir / "init.lua").exists():
            log(f"The mod isn't in the game folder: {mod_dir}", RED)
            if in_mod_package():
                log("Enable HECKLR in Vortex and click Deploy.", RED)
            else:
                log("Run `python heckler.py --install` first (and set game_dir in config.toml).", RED)
            return 1
        h = Heckler(cfg, mod_dir, backend)
        log(f"watching {mod_dir}. Launch the game whenever. Ctrl+C to quit.", CYN)

    try:
        h.loop(stop)
        while h.busy.is_set():  # let the last quip finish in simulate mode
            time.sleep(0.2)
    except KeyboardInterrupt:
        pass
    print(f"\n{DIM}Session tally: {h.sess.stats_line()}{RST}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
