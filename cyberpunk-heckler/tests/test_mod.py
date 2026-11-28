"""Runs mod/heckler/init.lua inside a fake Cyber Engine Tweaks environment.

    pip install lupa
    python tests/test_mod.py

The fake game is driven from Lua tables (health, speed, position...) and the test checks
which events the mod writes to events.jsonl, and that quips in inbox.txt reach the bubble.
"""

import json
import os
import shutil
import sys
import tempfile
from pathlib import Path

try:
    from lupa import luajit21 as lupa  # CET runs LuaJIT
except ImportError:
    import lupa

MOD = Path(__file__).resolve().parents[1] / "mod" / "heckler" / "init.lua"

FAKE_CET = r"""
W = { health = 100, dead = false, money = 5000, level = 10, combat = 0, wanted = 0,
      vehicle = nil, speed = 0, x = 0, y = 0, z = 0, hour = 21, paused = false,
      objective = "Meet Rogue", playerExists = true, items = {}, dialog = nil }
handlers, observers, hotkeys, drawn = {}, {}, {}, {}

function registerForEvent(name, fn) handlers[name] = fn end
function registerHotkey(id, label, fn) hotkeys[id] = fn end
function Observe(cls, method, fn) observers[cls .. "::" .. method] = fn end
function IsDefined(x) return x ~= nil end
function GetDisplayResolution() return 2560, 1440 end
function ToVariant(x, typeName) return { value = x, typeName = typeName } end
function CreateCRUID(n) return { hash = n } end
scnDialogLineData = { new = function() return {} end }
scnDialogLineType = { Regular = "Regular" }
function FromVariant(x) return x end
function EnumInt(x) return x end
function EnumValueToString(enum, v) return v end
TDBID = { ToStringDEBUG = function(x) return x end }
ItemID = { GetTDBID = function(id) return id.tdb end }
itemNames = {}
TweakDB = { GetRecord = function(_, tdb) return { DisplayName = function() return tdb end } end }

function makeItem(tdb, qty, name)
  itemNames[tdb] = name
  return { GetID = function() return { tdb = tdb } end, GetQuantity = function() return qty end }
end

function makeHit(attacker)
  return { attackData = { GetInstigator = function() return attacker end } }
end

gamedataStatPoolType = { Health = "Health" }
gamedataStatType = { Level = "Level" }
MarketSystem = { Money = function() return "money" end }
SimpleScreenMessage = { new = function() return {} end }

local bbDefs = { PlayerStateMachine = { Combat = "Combat" },
                 UI_WantedBar = { CurrentWantedLevel = "Wanted" },
                 UI_Notifications = { OnscreenMessage = "Msg" },
                 UIGameData = { ShowDialogLine = "ShowDialogLine", HideDialogLine = "HideDialogLine" } }
function GetAllBlackboardDefs() return bbDefs end

local player = {}
function player:GetEntityID() return { hash = 1 } end
function player:IsPlayer() return true end
playerObj = player
function player:IsDead() return W.dead end
function player:GetWorldPosition() return { x = W.x, y = W.y, z = W.z } end

local veh = {}
function veh:GetCurrentSpeed() return W.speed end
function veh:GetDisplayName() return W.vehicle end

function makeNpc(hash, name, faction, rarity, civilian)
  local npc = {}
  function npc:GetEntityID() return { hash = hash } end
  function npc:IsPlayer() return false end
  function npc:GetDisplayName() return name end
  function npc:GetRecord() return { Affiliation = function() return { LocalizedName = function() return faction end } end } end
  function npc:GetPuppetRarity() return { Type = function() return rarity or "Normal" end } end
  function npc:IsCharacterCivilian() return civilian == true end
  function npc:IsCharacterPolice() return false end
  return npc
end

blackboardWrites = {}
Game = {
  GetPlayer = function() if W.playerExists then return player end return nil end,
  GetStatPoolsSystem = function() return { GetStatPoolValue = function(_, id, t, perc) return W.health end } end,
  GetTransactionSystem = function() return {
    GetItemQuantity = function() return W.money end,
    GetItemList = function() return true, W.items end } end,
  GetLocalizedTextByKey = function(k) return itemNames[k] end,
  GetStatsSystem = function() return { GetStatValue = function() return W.level end } end,
  GetBlackboardSystem = function() return {
    GetLocalInstanced = function() return { GetInt = function() return W.combat end } end,
    Get = function(_, def)
      return { GetInt = function() return W.wanted end,
               GetVariant = function() return W.dialog end,
               SetVariant = function(_, k, v) table.insert(blackboardWrites, { key = k, variant = v }) end }
    end } end,
  GetMountedVehicle = function() if W.vehicle then return veh end return nil end,
  GetTimeSystem = function() return { GetGameTime = function() return { Hours = function() return W.hour end } end } end,
  GetSystemRequestsHandler = function() return { IsGamePaused = function() return W.paused end } end,
  GetJournalManager = function() return { GetTrackedEntry = function()
      return { GetDescription = function() return W.objective end } end } end,
  GetLocalizedText = function(x) return x end,
}

-- ImGui: record what the bubble draws
local function noop() end
ImGuiCond = { Always = 1 }
ImGuiStyleVar = { WindowRounding = 1, WindowBorderSize = 2, WindowPadding = 3 }
ImGuiCol = { WindowBg = 1, Border = 2, Text = 3 }
ImGuiWindowFlags = setmetatable({}, { __index = function() return 1 end })
ImGui = setmetatable({
  Begin = function(name) return true end,
  TextWrapped = function(t) table.insert(drawn, t) end,
  Checkbox = function(_, v) return v, false end,
  SliderFloat = function(_, v) return v, false end,
  Button = function() return false end,
}, { __index = function() return noop end })
"""


class Game:
    def __init__(self, workdir: Path):
        self.dir = workdir
        os.chdir(workdir)  # CET opens files relative to the mod folder
        self.lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute(FAKE_CET)
        self.mod = self.lua.execute(MOD.read_text(encoding="utf-8"))
        self.W = self.lua.globals().W
        self.h = self.lua.globals().handlers
        self.h.onInit()
        self.read = 0

    def run(self, seconds: float, dt: float = 0.05, **world):
        for k, v in world.items():
            self.W[k] = v
        t = 0.0
        while t < seconds:
            self.h.onUpdate(dt)
            self.h.onDraw()
            t += dt

    def events(self):
        lines = (self.dir / "events.jsonl").read_text(encoding="utf-8").splitlines()
        new = [json.loads(l) for l in lines[self.read:]]
        self.read = len(lines)
        return new

    def kinds(self):
        return [e["type"] for e in self.events()]


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        check.failed = True


check.failed = False


def main():
    tmp = Path(tempfile.mkdtemp(prefix="heckler-modtest-"))
    try:
        (tmp / "inbox.txt").write_text("#alive 1\n100\tstale line from last time\n", encoding="utf-8")
        (tmp / "settings.txt").unlink(missing_ok=True)
        g = Game(tmp)
        lua_g = g.lua.globals()

        print("load")
        g.run(1.0)
        evs = g.events()
        k = [e["type"] for e in evs]
        check(k[:2] == ["game_launch", "session_start"], f"launch + session start: {k}")
        check(evs[0]["data"].get("voice") is True, "game_launch reports voice on")
        check(evs[0]["data"].get("savagery") == 6, "game_launch reports savagery (UNHINGED by default)")

        print("driving")
        g.run(1.0, vehicle="Quadra Type-66", speed=0)
        g.run(1.0, speed=55)
        g.run(0.3, speed=1)
        evs = g.events()
        kinds = [e["type"] for e in evs]
        check("vehicle_enter" in kinds, "vehicle_enter")
        check("speed_demon" in kinds, "speed_demon at 198 km/h")
        crash = [e for e in evs if e["type"] == "crash"]
        check(len(crash) == 1 and crash[0]["data"]["fromKmh"] == 198, f"crash from 198 km/h: {crash}")
        rec = [e for e in evs if e["type"] == "speed_record"]
        check(len(rec) == 1 and rec[0]["data"]["kmh"] == 198 and rec[0]["data"]["previous"] == 0,
              f"one speed record at 198 km/h, reported after the peak: {[e['data'] for e in rec]}")
        g.run(1.0, vehicle=None, speed=0)
        check("vehicle_exit" in g.kinds(), "vehicle_exit")
        g.run(1.0, vehicle="Quadra Type-66", speed=0)
        g.run(1.0, speed=45)   # 162 km/h: not a record
        g.run(1.0, speed=60)   # 216 km/h: new record...
        g.run(1.0, speed=61)
        g.run(0.5, speed=40)   # ...reported once it slows down
        g.run(0.5, vehicle=None, speed=0)
        rec = [e["data"] for e in g.events() if e["type"] == "speed_record"]
        check(len(rec) == 1 and rec[0]["kmh"] == 220 and rec[0]["previous"] == 198, f"beat the record: {rec}")

        print("combat, kill, death")
        claw = lua_g.makeNpc(77, "Tyger Claws Ganger", "Tyger Claws")
        boss = lua_g.makeNpc(78, "Oda", "Arasaka", "Boss")
        lua_g.observers["NPCPuppet::OnHit"](claw, lua_g.makeHit(lua_g.playerObj))      # you shoot a ganger
        g.run(0.5, combat=1)
        lua_g.observers["PlayerPuppet::OnHit"](lua_g.playerObj, lua_g.makeHit(boss))   # the boss hits you
        g.run(3.0)
        fw = [e["data"] for e in g.events() if e["type"] == "fight_with"]
        check(len(fw) == 1 and fw[0]["count"] == 2 and "Oda" in fw[0]["bosses"]
              and fw[0]["factions"].get("Tyger Claws") == 1, f"fight_with names the opponents: {fw}")
        lua_g.observers["NPCPuppet::OnDeath"](claw)
        lua_g.observers["ScriptedPuppet::OnDeath"](claw)  # same NPC through the parent class hook
        g.run(0.3, health=90)
        g.run(0.3, health=40)
        g.run(0.3, health=15)
        g.run(0.5, health=0, dead=True)
        evs = g.events()
        kinds = [e["type"] for e in evs]
        check(kinds.count("kill") == 1, f"one kill counted despite duplicate hook: {kinds}")
        check("heavy_damage" in kinds, "heavy_damage")
        check("low_health" in kinds, "low_health")
        death = [e for e in evs if e["type"] == "death"]
        check(len(death) == 1 and death[0]["data"]["inCombat"], f"death in combat: {death}")
        check(death and death[0]["data"].get("killedBy", {}).get("name") == "Oda", "death knows the killer")
        kill = [e["data"] for e in evs if e["type"] == "kill"]
        check(kill and kill[0].get("name") == "Tyger Claws Ganger" and kill[0].get("faction") == "Tyger Claws",
              f"kill names the victim: {kill}")
        g.run(1.0)
        check("death" not in g.kinds(), "death reported once")

        print("reload after death")
        lua_g.observers["QuestTrackerGameController::OnUninitialize"]()
        g.run(0.5, playerExists=False)
        lua_g.observers["QuestTrackerGameController::OnInitialize"]()
        g.run(1.0, playerExists=True, health=100, dead=False, combat=0)
        evs = g.events()
        ss = [e for e in evs if e["type"] == "session_start"]
        check(len(ss) == 1 and ss[0]["data"]["reloadAfterDeath"] is True, f"session_start reloadAfterDeath: {ss}")

        print("fall, money, heat, level, objective")
        g.run(0.3, z=20)
        g.run(0.3, z=3, health=45)
        g.run(4.0, money=500)
        g.run(0.5, wanted=2, level=11)
        g.run(6.0, objective="Steal the Relic")
        kinds = g.kinds()
        for kind in ("fall_damage", "big_spend", "wanted_up", "level_up", "objective"):
            check(kind in kinds, kind)

        print("idle")
        g.run(245, dt=0.25)
        kinds = g.kinds()
        check("idle" in kinds, "idle after 4 minutes")
        check("tick" in kinds, "periodic tick")
        g.run(1.0, x=10)
        check("back_from_idle" in g.kinds(), "back_from_idle")

        print("shopping")
        lua_g.W.items = g.lua.table(lua_g.makeItem("Items.Ammo", 120, "Rifle Ammo"),
                                    lua_g.makeItem("Items.Katana", 1, "Satori"),
                                    lua_g.makeItem("Items.Junk", 6, "Junk"))
        g.run(0.5, money=20000)
        lua_g.observers["FullscreenVendorGameController::OnInitialize"](g.lua.table())
        lua_g.W.items = g.lua.table(lua_g.makeItem("Items.Ammo", 220, "Rifle Ammo"),
                                    lua_g.makeItem("Items.Katana", 1, "Satori"),
                                    lua_g.makeItem("Items.Gorilla_Arms", 1, "Gorilla Arms"))
        g.run(4.0, money=4200)
        lua_g.observers["FullscreenVendorGameController::OnUninitialize"](g.lua.table())
        g.run(4.0)
        evs = g.events()
        shopping = [e["data"] for e in evs if e["type"] == "shopping"]
        check(len(shopping) == 1, f"one shopping event: {len(shopping)}")
        if shopping:
            d = shopping[0]
            bought = {b["item"]: b["count"] for b in d["bought"]}
            sold = {b["item"]: b["count"] for b in d["sold"]}
            check(bought == {"Rifle Ammo": 100, "Gorilla Arms": 1} and sold == {"Junk": 6} and d["spent"] == 15800,
                  f"bought/sold/spent: {bought} {sold} {d['spent']}")
        check("big_spend" not in [e["type"] for e in evs], "no duplicate big_spend for the same purchase")

        print("dialogue")
        def line(text, name="", speaker=None):
            t = g.lua.table(text=text, speakerName=name)
            if speaker is not None:
                t.speaker = speaker
            return t
        lua_g.W.dialog = g.lua.table(line("Choom, you look like hell.", "Jackie"))
        g.run(1.0)
        lua_g.W.dialog = g.lua.table(line("Long night.", speaker=lua_g.playerObj), line("Nice parking.", "HECKLR"))
        g.run(2.0)
        dlg = [e["data"] for e in g.events() if e["type"] == "dialogue"]
        check([(d["speaker"], d["text"], d["you"]) for d in dlg] ==
              [("Jackie", "Choom, you look like hell.", False), ("V", "Long night.", True)],
              f"dialogue lines reported once each, HECKLR's own skipped: {dlg}")

        print("hotkeys")
        lua_g.hotkeys["heckler_roast"]()
        lua_g.hotkeys["heckler_mute"]()
        lua_g.hotkeys["heckler_mute"]()
        check(g.kinds() == ["roast_request", "muted", "unmuted"], "roast/mute/unmute")
        lua_g.hotkeys["heckler_voice"]()
        check(g.kinds() == ["voice_off"], "voice toggle")

        print("inbox -> game subtitles (default)")
        (tmp / "inbox.txt").write_text("#alive 2\n100\tstale line from last time\n200\tNice parking.\n", encoding="utf-8")
        g.run(1.0)
        writes = [dict(w.items()) for w in lua_g.blackboardWrites.values()]
        shows = [w for w in writes if w["key"] == "ShowDialogLine"]
        check(len(shows) == 1, f"one ShowDialogLine write: {len(shows)}")
        if shows:
            variant = shows[0]["variant"]
            line = variant.value[1]
            check(variant.typeName == "array:scnDialogLineData", "sent as array:scnDialogLineData")
            check(line.text == "Nice parking." and line.speakerName == "HECKLR", f"line text/speaker: {line.text!r} {line.speakerName!r}")
            check(line.type == "Regular" and line.id.hash > 0 and line.duration >= 4, "line type, id, duration")
        check(len(list(lua_g.drawn.values())) == 0, "no bubble while subtitles work")
        g.run(13.0)
        writes = [dict(w.items()) for w in lua_g.blackboardWrites.values()]
        hides = [w for w in writes if w["key"] == "HideDialogLine"]
        check(len(hides) == 1 and hides[0]["variant"].typeName == "array:CRUID", "line hidden after its duration")
        check("stale line from last time" not in [w["variant"].value[1].text for w in writes if w["key"] == "ShowDialogLine"], "stale quip skipped")

        print("subtitles unavailable -> bubble fallback")
        lua_g.scnDialogLineData = None
        g.mod.say("Fallback works.")
        g.run(1.0)
        check("Fallback works." in list(lua_g.drawn.values()), "bubble shown when subtitles fail")

        print("bubble mode")
        g.run(13.0)
        (tmp / "settings.txt").write_text("display=bubble\n", encoding="utf-8")
        g2 = Game(tmp)
        g2.mod.say("Bubble mode.")
        g2.run(1.0)
        check("Bubble mode." in list(g2.lua.globals().drawn.values()), "bubble mode draws the bubble")
        check(not any(dict(w.items())["key"] == "ShowDialogLine" for w in g2.lua.globals().blackboardWrites.values()),
              "bubble mode sends no subtitle")

        lines = (tmp / "events.jsonl").read_text(encoding="utf-8").splitlines()
        check(all(json.loads(l) for l in lines), f"all {len(lines)} event lines are valid JSON")
        check((tmp / "settings.txt").exists(), "settings saved")
    finally:
        os.chdir("/")
        shutil.rmtree(tmp, ignore_errors=True)

    print("\nFAILED" if check.failed else "\nall mod checks passed")
    return 1 if check.failed else 0


if __name__ == "__main__":
    sys.exit(main())
