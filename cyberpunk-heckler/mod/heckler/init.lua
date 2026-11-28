--[[
  HECKLR // black-market commentary shard
  A Cyber Engine Tweaks mod for Cyberpunk 2077.

  What this half does:
    * watches game state (health, deaths, crashes, combat, kills, money, heat, idling...)
    * appends what it sees to events.jsonl in this folder
    * reads quips from inbox.txt (written by the companion app, which talks to Claude)
    * shows them as a speech bubble on screen (and optionally as a native game message)

  CET's Lua sandbox can't open network connections, which is why a small companion app
  does the Claude part. Every game API call is wrapped in pcall, so if a game patch
  renames something, that one detector goes quiet instead of breaking the mod.
]]

local Heckler = { version = "1.6.0" }

local EVENTS_FILE   = "events.jsonl"
local INBOX_FILE    = "inbox.txt"
local SETTINGS_FILE = "settings.txt"

-- Tunables -------------------------------------------------------------------
local SAMPLE_INTERVAL   = 0.25   -- seconds between state samples
local INBOX_INTERVAL    = 0.5    -- seconds between inbox reads
local TICK_INTERVAL     = 45     -- seconds between "tick" snapshots (ambient commentary)
local IDLE_SECONDS      = 240    -- standing still this long counts as AFK
local CRASH_FROM_MS     = 14     -- m/s (~50 km/h) ...
local CRASH_TO_MS       = 3      -- ... to below this ...
local CRASH_WINDOW      = 0.6    -- ... within this many seconds = crash
local SPEED_DEMON_MS    = 50     -- m/s (~180 km/h)
local HEAVY_HIT_POINTS  = 35     -- health % lost ...
local HEAVY_HIT_WINDOW  = 1.5    -- ... within this many seconds
local FALL_DROP_METERS  = 6
local BIG_SPEND         = 1000
local BIG_PAYDAY        = 2000

-- Settings (persisted to settings.txt) ---------------------------------------
local settings = {
  muted        = false,
  display      = "subtitles", -- "subtitles" (game dialogue subtitles), "bubble", or "both"
  showBubble   = true,      -- (old setting, kept so older settings.txt files still load)
  showNative   = false,   -- also push quips through the game's own on-screen message
  voice        = true,    -- companion reads lines aloud
  savagery     = 6,       -- 1 gentle ... 5 merciless, 6 UNHINGED
  bubbleY      = 0.11,    -- fraction of screen height
  fontScale    = 1.25,
  bubbleWidth  = 0.40,    -- fraction of screen width
  topSpeedRecord = 0,     -- km/h, your fastest ever (kept between sessions)
}

-- Runtime state --------------------------------------------------------------
local clock = 0
local sampleAcc, inboxAcc, tickAcc, objectiveAcc, moneyAcc = 0, 0, 0, 0, 0
local overlayOpen = false
local seq = 0

local session = {
  active = false,
  lastDeathAt = nil,
}

local s = {}            -- last sampled state
local healthHist = {}   -- { {t, health, z}, ... } last few seconds
local speedHist = {}    -- { {t, speed}, ... }
local combat = nil      -- { start, startHealth, minHealth, kills }
local driving = nil     -- { start, vehicle, topSpeed, demon }
local dead = false
local lowHealthAt = -999
local lastCrashAt = -999
local idle = { anchor = nil, since = 0, flagged = false }
local moneyBaseline = nil
local seenKills = {}
local recentFoes = {}   -- { key = { info, at } } opponents seen in the last few seconds
local lastAttacker = nil -- { info, at }
local shop = nil        -- open vendor/ripperdoc menu: { kind, before, money, vendor }
local seenDialogue = {} -- recently reported subtitle lines (to report each once)
local seenDialogueOrder = {}

local quipQueue = {}
local current = nil     -- { text, shownAt, duration }
local lastQuip = nil
local lastInboxId = nil -- nil until first read (first read skips stale quips)
local companionSeen = nil

-- Helpers --------------------------------------------------------------------
local function try(fn, ...)
  local ok, r = pcall(fn, ...)
  if ok then return r end
  return nil
end

local function now()
  return clock
end

local function wallTime()
  return try(function() return os.time() end) or 0
end

local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function jsonEscape(str)
  return (str:gsub('[%c"\\]', function(c)
    return escapes[c] or string.format('\\u%04x', c:byte())
  end))
end

local function jsonEncode(v)
  local t = type(v)
  if t == "nil" then return "null"
  elseif t == "boolean" then return v and "true" or "false"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
    return string.format("%.2f", v)
  elseif t == "string" then return '"' .. jsonEscape(v) .. '"'
  elseif t == "table" then
    local parts = {}
    if #v > 0 then
      for i = 1, #v do parts[#parts + 1] = jsonEncode(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    for _, k in ipairs(keys) do
      parts[#parts + 1] = '"' .. jsonEscape(k) .. '":' .. jsonEncode(v[k])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return '"' .. jsonEscape(tostring(v)) .. '"'
end

local function round(x, places)
  if type(x) ~= "number" then return x end
  local m = 10 ^ (places or 0)
  return math.floor(x * m + 0.5) / m
end

local function snapshot()
  return {
    health    = round(s.health, 0),
    money     = s.money,
    level     = s.level,
    inCombat  = s.inCombat,
    inVehicle = s.inVehicle,
    vehicle   = s.vehicle,
    kmh       = s.speed and round(s.speed * 3.6, 0) or nil,
    wanted    = s.wanted,
    objective = s.objective,
    hour      = s.hour,
  }
end

local function emit(kind, data)
  seq = seq + 1
  local line = jsonEncode({
    seq = seq,
    t = wallTime(),
    type = kind,
    data = data or {},
    state = snapshot(),
  })
  local f = io.open(EVENTS_FILE, "a")
  if f then
    f:write(line, "\n")
    f:close()
  end
end

-- Settings persistence -------------------------------------------------------
local function saveSettings()
  local f = io.open(SETTINGS_FILE, "w")
  if not f then return end
  for k, v in pairs(settings) do f:write(k, "=", tostring(v), "\n") end
  f:close()
end

local function loadSettings()
  local f = io.open(SETTINGS_FILE, "r")
  if not f then return end
  for line in f:lines() do
    local k, v = line:match("^([%w_]+)=(.*)$")
    if k and settings[k] ~= nil then
      if type(settings[k]) == "boolean" then settings[k] = (v == "true")
      elseif type(settings[k]) == "number" then settings[k] = tonumber(v) or settings[k]
      else settings[k] = v end
    end
  end
  f:close()
end

-- Game state reading ---------------------------------------------------------
local function getPlayer()
  local p = try(function() return Game.GetPlayer() end)
  if p == nil then return nil end
  local defined = try(function() return IsDefined(p) end)
  if defined == false then return nil end
  return p
end

local function isPaused()
  return try(function() return Game.GetSystemRequestsHandler():IsGamePaused() end) == true
end

local function readState(player)
  local st = {}
  local id = try(function() return player:GetEntityID() end)

  st.health = try(function()
    return Game.GetStatPoolsSystem():GetStatPoolValue(id, gamedataStatPoolType.Health, true)
  end)
  st.dead = try(function() return player:IsDead() end)
  st.money = try(function() return Game.GetTransactionSystem():GetItemQuantity(player, MarketSystem.Money()) end)
  st.level = try(function() return Game.GetStatsSystem():GetStatValue(id, gamedataStatType.Level) end)

  st.inCombat = try(function()
    local defs = GetAllBlackboardDefs()
    local bb = Game.GetBlackboardSystem():GetLocalInstanced(id, defs.PlayerStateMachine)
    return bb:GetInt(defs.PlayerStateMachine.Combat) == 1
  end) or false

  st.wanted = try(function()
    local defs = GetAllBlackboardDefs()
    return Game.GetBlackboardSystem():Get(defs.UI_WantedBar):GetInt(defs.UI_WantedBar.CurrentWantedLevel)
  end)

  local veh = try(function() return Game.GetMountedVehicle(player) end)
  st.inVehicle = veh ~= nil
  if veh then
    st.speed = try(function() return math.abs(veh:GetCurrentSpeed()) end) or 0
    st.vehicle = try(function() return tostring(veh:GetDisplayName()) end)
  end

  local pos = try(function() return player:GetWorldPosition() end)
  if pos then st.x, st.y, st.z = pos.x, pos.y, pos.z end

  st.hour = try(function() return Game.GetTimeSystem():GetGameTime():Hours() end)
  st.objective = s.objective -- refreshed on its own slower timer
  return st
end

local function readObjective()
  return try(function()
    local entry = Game.GetJournalManager():GetTrackedEntry()
    if entry == nil then return nil end
    local text = Game.GetLocalizedText(entry:GetDescription())
    if text == nil or text == "" then return nil end
    return text
  end)
end

-- Detectors ------------------------------------------------------------------
local flushSpeedRecord -- defined below
local function pushHist(hist, item, keepSeconds)
  hist[#hist + 1] = item
  while #hist > 0 and item[1] - hist[1][1] > keepSeconds do table.remove(hist, 1) end
end

local function onSessionStart()
  if session.active then return false end
  session.active = true
  dead, combat, driving = false, nil, nil
  healthHist, speedHist = {}, {}
  idle = { anchor = nil, since = 0, flagged = false }
  moneyBaseline = nil
  return true
end

local function onSessionEnd()
  session.active = false
end

-- Who is who ------------------------------------------------------------------
local function npcKey(npc)
  return try(function() return tostring(npc:GetEntityID().hash) end) or tostring(npc)
end

local function isPlayer(obj)
  return obj ~= nil and try(function() return obj:IsPlayer() end) == true
end

local function npcInfo(npc)
  if npc == nil then return nil end
  local info = {}
  info.name = try(function()
    local n = npc:GetDisplayName()
    if n ~= nil and tostring(n) ~= "" then return tostring(n) end
  end)
  info.faction = try(function()
    local txt = Game.GetLocalizedText(npc:GetRecord():Affiliation():LocalizedName())
    if txt ~= nil and txt ~= "" then return txt end
  end) or try(function()
    return (TDBID.ToStringDEBUG(npc:GetRecord():Affiliation():GetID()):gsub("^Factions%.", ""))
  end)
  info.rank = try(function()
    return EnumValueToString("gamedataNPCRarity", EnumInt(npc:GetPuppetRarity():Type()))
  end)
  if try(function() return npc:IsCharacterCivilian() end) then info.civilian = true end
  if try(function() return npc:IsCharacterPolice() end) then info.police = true end
  return info
end

local function noteFoe(npc)
  if npc == nil or isPlayer(npc) then return end
  local key = npcKey(npc)
  local entry = recentFoes[key]
  if entry then entry.at = now() return end
  recentFoes[key] = { info = npcInfo(npc) or {}, at = now() }
  if combat then
    if combat.foes[key] == nil then
      combat.foes[key] = recentFoes[key].info
      combat.foeCount = combat.foeCount + 1
      if combat.firstFoeAt == nil then combat.firstFoeAt = now() end
    end
  end
end

local function foeSummary(foes)
  local names, factions, bosses, seen, n = {}, {}, {}, {}, 0
  for _, info in pairs(foes) do
    n = n + 1
    local name = info.name
    if name and not seen[name] and #names < 6 then seen[name] = true; names[#names + 1] = name end
    if info.faction then factions[info.faction] = (factions[info.faction] or 0) + 1 end
    if info.rank and tostring(info.rank):find("Boss") and name then bosses[#bosses + 1] = name end
  end
  return { count = n, names = names, factions = factions, bosses = bosses }
end

local function hookFights()
  local function onPlayerHit(evt)
    local attacker = try(function() return evt.attackData:GetInstigator() end)
    if attacker == nil or isPlayer(attacker) then return end
    noteFoe(attacker)
    local entry = recentFoes[npcKey(attacker)]
    lastAttacker = { info = entry and entry.info or npcInfo(attacker), at = now() }
  end
  local function onNpcHit(npc, evt)
    local by = try(function() return evt.attackData:GetInstigator() end)
    if isPlayer(by) then noteFoe(npc) end
  end
  pcall(function() Observe("PlayerPuppet", "OnHit", function(self, evt) onPlayerHit(evt) end) end)
  for _, cls in ipairs({ "NPCPuppet", "ScriptedPuppet" }) do
    pcall(function()
      Observe(cls, "OnHit", function(self, evt) if not isPlayer(self) then onNpcHit(self, evt) end end)
    end)
  end
end

local function detectHealth(st, prev)
  local h = st.health
  if h == nil then return end
  local t = now()
  pushHist(healthHist, { t, h, st.z or 0 }, 3)

  local isDead = (h <= 0.5) or st.dead == true
  if isDead and not dead then
    dead = true
    session.lastDeathAt = t
    local killer = (lastAttacker and t - lastAttacker.at < 10) and lastAttacker.info or nil
    emit("death", {
      inCombat = prev.inCombat or st.inCombat,
      inVehicle = prev.inVehicle or st.inVehicle,
      combatSeconds = combat and round(t - combat.start, 0) or nil,
      killsThisFight = combat and combat.kills or nil,
      killedBy = killer,
      fightingAgainst = combat and combat.foeCount > 0 and foeSummary(combat.foes) or nil,
    })
    combat = nil
    return
  elseif not isDead and dead and h > 5 then
    dead = false
  end
  if dead then return end

  -- big chunk lost quickly
  local peak, topZ = h, st.z or 0
  for _, e in ipairs(healthHist) do
    if t - e[1] <= HEAVY_HIT_WINDOW and e[2] > peak then peak = e[2] end
    if e[3] > topZ then topZ = e[3] end -- highest point in the last few seconds
  end
  if peak - h >= HEAVY_HIT_POINTS then
    local cause = "unknown"
    local drop = topZ - (st.z or 0)
    if st.inVehicle then cause = "vehicle"
    elseif drop >= FALL_DROP_METERS then cause = "fall"
    elseif st.inCombat then cause = "combat" end
    emit(cause == "fall" and "fall_damage" or "heavy_damage",
      { lost = round(peak - h, 0), cause = cause, dropMeters = round(drop, 1) })
    healthHist = { { t, h, st.z or 0 } }
  end

  if h < 20 and (prev.health or 100) >= 20 and t - lowHealthAt > 30 then
    lowHealthAt = t
    emit("low_health", {})
  end
  if combat and h < combat.minHealth then combat.minHealth = h end
end

local function detectCombat(st, prev)
  local t = now()
  if st.inCombat and not prev.inCombat and not dead then
    combat = { start = t, startHealth = st.health or 100, minHealth = st.health or 100, kills = 0,
               foes = {}, foeCount = 0, announced = false }
    for key, entry in pairs(recentFoes) do -- shots fired just before the combat flag flipped
      if t - entry.at < 10 then
        combat.foes[key] = entry.info
        combat.foeCount = combat.foeCount + 1
        combat.firstFoeAt = combat.firstFoeAt or t
      end
    end
    emit("combat_start", {})
  elseif not st.inCombat and prev.inCombat and combat then
    emit("combat_end", {
      seconds = round(t - combat.start, 0),
      kills = combat.kills,
      lowestHealth = round(combat.minHealth, 0),
      startHealth = round(combat.startHealth, 0),
      against = combat.foeCount > 0 and foeSummary(combat.foes) or nil,
    })
    combat = nil
  end
  -- say who the fight is with once a few of them have shown themselves
  if combat and not combat.announced and combat.firstFoeAt and t - combat.firstFoeAt >= 2.5 then
    combat.announced = true
    emit("fight_with", foeSummary(combat.foes))
  end
  for key, entry in pairs(recentFoes) do
    if t - entry.at > 30 then recentFoes[key] = nil end
  end
end

-- A new personal best is reported once you stop accelerating, not every km/h on the way up.
flushSpeedRecord = function()
  if not (driving and driving.recordPeak) then return end
  local peak, previous = driving.recordPeak, settings.topSpeedRecord
  driving.recordPeak = nil
  settings.topSpeedRecord = peak
  saveSettings()
  emit("speed_record", { kmh = round(peak, 0), previous = round(previous, 0), vehicle = driving.vehicle })
end

local function detectVehicle(st, prev)
  local t = now()
  if st.inVehicle and not prev.inVehicle then
    driving = { start = t, vehicle = st.vehicle, topSpeed = 0, demon = false, recordPeak = nil }
    speedHist = {}
    emit("vehicle_enter", { vehicle = st.vehicle })
  elseif not st.inVehicle and prev.inVehicle and driving then
    flushSpeedRecord()
    emit("vehicle_exit", {
      vehicle = driving.vehicle,
      seconds = round(t - driving.start, 0),
      topKmh = round(driving.topSpeed * 3.6, 0),
    })
    driving = nil
  end
  if not (st.inVehicle and driving) then return end

  local v = st.speed or 0
  if v > driving.topSpeed then driving.topSpeed = v end
  pushHist(speedHist, { t, v }, 2)

  local kmh = v * 3.6
  if kmh >= 80 and kmh > settings.topSpeedRecord + 3 then
    driving.recordPeak = math.max(driving.recordPeak or 0, kmh)
  end
  if driving.recordPeak and kmh < driving.recordPeak * 0.92 then flushSpeedRecord() end

  if v >= SPEED_DEMON_MS and not driving.demon then
    driving.demon = true
    emit("speed_demon", { kmh = round(v * 3.6, 0), vehicle = driving.vehicle })
  end

  if v <= CRASH_TO_MS and t - lastCrashAt > 5 then
    for _, e in ipairs(speedHist) do
      if t - e[1] <= CRASH_WINDOW and e[2] >= CRASH_FROM_MS then
        lastCrashAt = t
        emit("crash", { fromKmh = round(e[2] * 3.6, 0), vehicle = driving.vehicle })
        speedHist = {}
        break
      end
    end
  end
end

local function detectMoney(st)
  if st.money == nil then return end
  if shop then moneyBaseline = nil return end -- the shopping event reports it instead
  if moneyBaseline == nil then moneyBaseline = st.money return end
  if moneyAcc < 3 then return end
  moneyAcc = 0
  local delta = st.money - moneyBaseline
  if delta <= -BIG_SPEND then emit("big_spend", { amount = -delta, balance = st.money })
  elseif delta >= BIG_PAYDAY then emit("big_payday", { amount = delta, balance = st.money }) end
  moneyBaseline = st.money
end

local function detectProgress(st, prev)
  if st.level and prev.level and st.level > prev.level then emit("level_up", { level = st.level }) end
  if st.wanted and prev.wanted and st.wanted ~= prev.wanted then
    if st.wanted > prev.wanted then emit("wanted_up", { stars = st.wanted })
    elseif st.wanted == 0 then emit("wanted_cleared", { from = prev.wanted }) end
  end
end

local function detectIdle(st, dt)
  if st.x == nil or isPaused() then return end
  if idle.anchor == nil then idle.anchor = { st.x, st.y, st.z }; idle.since = 0 return end
  local dx, dy, dz = st.x - idle.anchor[1], st.y - idle.anchor[2], st.z - idle.anchor[3]
  if dx * dx + dy * dy + dz * dz > 0.25 then
    if idle.flagged then emit("back_from_idle", { minutes = round(idle.since / 60, 1) }) end
    idle = { anchor = { st.x, st.y, st.z }, since = 0, flagged = false }
  else
    idle.since = idle.since + dt
    if idle.since >= IDLE_SECONDS and not idle.flagged then
      idle.flagged = true
      emit("idle", { minutes = round(idle.since / 60, 1) })
    end
  end
end

local function sample(dt)
  local player = getPlayer()
  if player == nil then return end
  local started = onSessionStart()
  local st = readState(player)
  local prev = s
  s = st
  if started then
    local afterDeath = session.lastDeathAt ~= nil and (now() - session.lastDeathAt) < 180
    emit("session_start", { reloadAfterDeath = afterDeath })
    session.lastDeathAt = nil
  end
  if prev.health == nil then return end -- first sample after load: just set baseline

  detectHealth(st, prev)
  detectCombat(st, prev)
  detectVehicle(st, prev)
  detectMoney(st)
  detectProgress(st, prev)
  detectIdle(st, dt)
end

-- Kill tracking (event hooks) -------------------------------------------------
local function onNpcDown(npc, how)
  if not session.active or isPlayer(npc) then return end
  local key = try(function() return tostring(npc:GetEntityID().hash) end) or tostring(npc)
  if seenKills[key] then return end
  seenKills[key] = true

  local byPlayer = try(function()
    return npc:GetLastAttacker():IsPlayer()  -- may not exist in every game version
  end)
  if byPlayer == false then return end
  if byPlayer == nil and not (s.inCombat or s.inVehicle) then return end

  local info = (recentFoes[key] and recentFoes[key].info) or npcInfo(npc) or {}
  local victim = "enemy"
  if info.civilian then victim = "civilian" elseif info.police then victim = "police" end

  if combat then combat.kills = combat.kills + 1 end
  emit("kill", { victim = victim, how = how, inVehicle = s.inVehicle, vehicle = s.vehicle,
                 name = info.name, faction = info.faction, rank = info.rank })
end

local function hookKills()
  for _, cls in ipairs({ "NPCPuppet", "ScriptedPuppet" }) do -- same NPC is only counted once
    pcall(function() Observe(cls, "OnDeath", function(self) onNpcDown(self, "killed") end) end)
    pcall(function() Observe(cls, "OnDefeated", function(self) onNpcDown(self, "defeated") end) end)
  end
end

-- Shopping ---------------------------------------------------------------------
-- Snapshot the inventory when a vendor/ripperdoc menu opens, diff it when it closes.
local function inventory()
  local player = getPlayer()
  if player == nil then return nil end
  local ok, items = Game.GetTransactionSystem():GetItemList(player)
  if type(items) ~= "table" then items = type(ok) == "table" and ok or nil end
  if items == nil then return nil end
  local snap = {}
  for _, item in ipairs(items) do
    pcall(function()
      local tdb = ItemID.GetTDBID(item:GetID())
      local key = TDBID.ToStringDEBUG(tdb)
      if key and not key:lower():find("money") then
        local e = snap[key] or { qty = 0, tdb = tdb }
        e.qty = e.qty + (item:GetQuantity() or 1)
        snap[key] = e
      end
    end)
  end
  return snap
end

local function itemName(key, tdb)
  local n = try(function() return Game.GetLocalizedTextByKey(TweakDB:GetRecord(tdb):DisplayName()) end)
  if n ~= nil and n ~= "" then return n end
  return (key:gsub("^Items%.", ""):gsub("_", " "))
end

local function currentMoney()
  local player = getPlayer()
  return player and try(function() return Game.GetTransactionSystem():GetItemQuantity(player, MarketSystem.Money()) end)
end

local function vendorName(controller)
  for _, field in ipairs({ "VendorDataManager", "m_VendorDataManager", "vendorDataManager" }) do
    local n = try(function() return controller[field]:GetVendorName() end)
    if n ~= nil and tostring(n) ~= "" then return tostring(n) end
  end
  return nil
end

local function openShop(kind, controller)
  if shop then return end
  shop = { kind = kind, before = inventory(), money = currentMoney(), vendor = controller and vendorName(controller) }
end

local function closeShop()
  if not shop then return end
  local was = shop
  shop = nil
  local after = inventory()
  if not (was.before and after) then return end
  local bought, sold = {}, {}
  for key, e in pairs(after) do
    local before = was.before[key] and was.before[key].qty or 0
    if e.qty > before then bought[#bought + 1] = { item = itemName(key, e.tdb), count = e.qty - before } end
  end
  for key, e in pairs(was.before) do
    local now_ = after[key] and after[key].qty or 0
    if now_ < e.qty then sold[#sold + 1] = { item = itemName(key, e.tdb), count = e.qty - now_ } end
  end
  table.sort(bought, function(a, b) return a.item < b.item end)
  table.sort(sold, function(a, b) return a.item < b.item end)
  while #bought > 8 do table.remove(bought) end
  while #sold > 8 do table.remove(sold) end
  local money = currentMoney()
  moneyBaseline = money
  if #bought == 0 and #sold == 0 then return end
  local delta = (money and was.money) and (money - was.money) or nil
  emit("shopping", { at = was.kind, vendor = was.vendor, bought = bought, sold = sold,
                     spent = delta and delta < 0 and -delta or 0, earned = delta and delta > 0 and delta or 0 })
end

local function hookShops()
  for cls, kind in pairs({ FullscreenVendorGameController = "vendor", RipperDocGameController = "ripperdoc" }) do
    pcall(function() Observe(cls, "OnInitialize", function(self) openShop(kind, self) end) end)
    pcall(function() Observe(cls, "OnUninitialize", function() closeShop() end) end)
  end
end

local function hookSessions()
  -- The quest tracker HUD is (re)built on every save load and torn down on exit-to-menu.
  pcall(function()
    Observe("QuestTrackerGameController", "OnInitialize", function() session.active = false; s = {} end)
  end)
  pcall(function()
    Observe("QuestTrackerGameController", "OnUninitialize", function() onSessionEnd(); s = {} end)
  end)
end

-- Quip display ----------------------------------------------------------------
local function nativeMessage(text, seconds)
  pcall(function()
    local msg = SimpleScreenMessage.new()
    msg.message = text
    msg.isShown = true
    msg.duration = seconds
    local defs = GetAllBlackboardDefs()
    Game.GetBlackboardSystem():Get(defs.UI_Notifications)
      :SetVariant(defs.UI_Notifications.OnscreenMessage, ToVariant(msg), true)
  end)
end

-- Game dialogue subtitles ----------------------------------------------------
-- The game's subtitle widget listens on the UIGameData blackboard: ShowDialogLine takes an
-- array of scnDialogLineData, HideDialogLine an array of line IDs. Lines show up exactly
-- like an NPC talking ("HECKLR: ..."), as long as subtitles are on in the game's settings.
local SPEAKER = "HECKLR"
local subtitleSeq = 0
local subtitleError = nil

local function makeLineId(n)
  local id = try(function() return CreateCRUID(n) end)
  if id == nil then
    id = try(function() local c = CRUID.new(); c.hash = n; return c end)
  end
  return id
end

local function subtitleShow(text, seconds)
  subtitleSeq = subtitleSeq + 1
  local ok, result = pcall(function()
    local line = scnDialogLineData.new()
    line.id = makeLineId(4210000 + subtitleSeq)
    line.text = text
    line.type = scnDialogLineType.Regular
    line.speaker = Game.GetPlayer()
    line.speakerName = SPEAKER
    line.isPersistent = false
    line.duration = seconds
    local defs = GetAllBlackboardDefs()
    Game.GetBlackboardSystem():Get(defs.UIGameData)
      :SetVariant(defs.UIGameData.ShowDialogLine, ToVariant({ line }, "array:scnDialogLineData"), true)
    return line.id
  end)
  if not ok then
    if subtitleError == nil then print("[HECKLR] couldn't show a game subtitle, using the bubble instead: " .. tostring(result)) end
    subtitleError = tostring(result)
    return nil
  end
  return result
end

local function subtitleHide(id)
  if id == nil then return end
  pcall(function()
    local defs = GetAllBlackboardDefs()
    Game.GetBlackboardSystem():Get(defs.UIGameData)
      :SetVariant(defs.UIGameData.HideDialogLine, ToVariant({ id }, "array:CRUID"), true)
  end)
end

-- What characters say --------------------------------------------------------------
-- Every spoken line goes through the same subtitle channel; read it and report each line once.
local function pollDialogue()
  if not session.active then return end
  local defs = GetAllBlackboardDefs()
  local lines = FromVariant(Game.GetBlackboardSystem():Get(defs.UIGameData):GetVariant(defs.UIGameData.ShowDialogLine))
  if type(lines) ~= "table" then return end
  for _, line in ipairs(lines) do
    local text = try(function() return line.text end)
    local who = try(function() return line.speakerName end)
    if text ~= nil and text ~= "" and who ~= SPEAKER then
      local speaker = try(function() return line.speaker end)
      local you = isPlayer(speaker)
      if who == nil or who == "" then
        who = you and "V" or try(function() return tostring(speaker:GetDisplayName()) end) or "someone"
      end
      local key = who .. "|" .. text
      if not seenDialogue[key] then
        seenDialogue[key] = true
        seenDialogueOrder[#seenDialogueOrder + 1] = key
        if #seenDialogueOrder > 40 then seenDialogue[table.remove(seenDialogueOrder, 1)] = nil end
        emit("dialogue", { speaker = who, text = text, you = you })
      end
    end
  end
end

local function wantsSubtitles() return settings.display == "subtitles" or settings.display == "both" end
local function wantsBubble() return settings.display == "bubble" or settings.display == "both" end

local function durationFor(text)
  local words = 0
  for _ in text:gmatch("%S+") do words = words + 1 end
  return math.max(4, math.min(12, 2.5 + words * 0.38))
end

local function showQuip(text)
  if text == nil or text == "" then return end
  quipQueue[#quipQueue + 1] = text
end

local function advanceQuips()
  local t = now()
  if current and t - current.shownAt >= current.duration then
    subtitleHide(current.subtitleId)
    current = nil
  end
  if current == nil and #quipQueue > 0 then
    local text = table.remove(quipQueue, 1)
    current = { text = text, shownAt = t, duration = durationFor(text) }
    lastQuip = text
    if wantsSubtitles() then
      current.subtitleId = subtitleShow(text, current.duration)
      current.bubble = wantsBubble() or current.subtitleId == nil -- fall back if subtitles failed
    else
      current.bubble = true
    end
    if settings.showNative then nativeMessage(text, current.duration) end
  end
end

local function readInbox()
  local f = io.open(INBOX_FILE, "r")
  if not f then
    if lastInboxId == nil then lastInboxId = 0 end -- nothing stale to skip
    return
  end
  local maxId, fresh = lastInboxId or 0, {}
  for line in f:lines() do
    local alive = line:match("^#alive (%d+)")
    if alive then
      companionSeen = tonumber(alive)
    else
      local id, text = line:match("^(%d+)\t(.*)$")
      id = tonumber(id)
      if id and text then
        if lastInboxId ~= nil and id > lastInboxId then fresh[#fresh + 1] = { id, text } end
        if id > maxId then maxId = id end
      end
    end
  end
  f:close()
  lastInboxId = maxId
  table.sort(fresh, function(a, b) return a[1] < b[1] end)
  for _, q in ipairs(fresh) do showQuip(q[2]) end
end

local function companionStatus()
  if companionSeen == nil then return "not detected", false end
  local age = wallTime() - companionSeen
  if age <= 15 then return "connected", true end
  return string.format("no heartbeat for %ds", age), false
end

-- ImGui ----------------------------------------------------------------------
local C = {
  yellow = { 0.988, 0.933, 0.039 },
  cyan   = { 0.0, 0.94, 1.0 },
  red    = { 1.0, 0.0, 0.235 },
  bg     = { 0.04, 0.03, 0.07 },
}

local function drawBubble()
  if not (current and current.bubble) then return end
  local t = now() - current.shownAt
  local alpha = math.min(1, t / 0.25, (current.duration - t) / 0.6)
  if alpha <= 0 then return end

  local w, h = 1920, 1080
  local ok, rw, rh = pcall(GetDisplayResolution)
  if ok and type(rw) == "number" and type(rh) == "number" then w, h = rw, rh end
  local width = w * settings.bubbleWidth

  ImGui.SetNextWindowPos((w - width) * 0.5, h * settings.bubbleY, ImGuiCond.Always)
  ImGui.SetNextWindowSize(width, 0, ImGuiCond.Always)
  ImGui.PushStyleVar(ImGuiStyleVar.WindowRounding, 3)
  ImGui.PushStyleVar(ImGuiStyleVar.WindowBorderSize, 2)
  ImGui.PushStyleVar(ImGuiStyleVar.WindowPadding, 14, 10)
  ImGui.PushStyleColor(ImGuiCol.WindowBg, C.bg[1], C.bg[2], C.bg[3], 0.82 * alpha)
  ImGui.PushStyleColor(ImGuiCol.Border, C.red[1], C.red[2], C.red[3], alpha)

  local flags = ImGuiWindowFlags.NoTitleBar + ImGuiWindowFlags.NoResize + ImGuiWindowFlags.NoMove
    + ImGuiWindowFlags.NoScrollbar + ImGuiWindowFlags.NoCollapse + ImGuiWindowFlags.NoInputs
    + ImGuiWindowFlags.NoFocusOnAppearing + ImGuiWindowFlags.NoSavedSettings
    + ImGuiWindowFlags.AlwaysAutoResize

  if ImGui.Begin("##HecklrBubble", flags) then
    ImGui.SetWindowFontScale(settings.fontScale * 0.8)
    ImGui.PushStyleColor(ImGuiCol.Text, C.red[1], C.red[2], C.red[3], alpha)
    ImGui.Text("HECKLR//")
    ImGui.PopStyleColor(1)
    ImGui.SetWindowFontScale(settings.fontScale)
    ImGui.PushStyleColor(ImGuiCol.Text, C.yellow[1], C.yellow[2], C.yellow[3], alpha)
    ImGui.PushTextWrapPos(width - 14)
    ImGui.TextWrapped(current.text)
    ImGui.PopTextWrapPos()
    ImGui.PopStyleColor(1)
  end
  ImGui.End()
  ImGui.PopStyleColor(2)
  ImGui.PopStyleVar(3)
end

local function setMuted(value)
  settings.muted = value
  saveSettings()
  emit(value and "muted" or "unmuted", {})
end

local function setVoice(value)
  settings.voice = value
  saveSettings()
  emit(value and "voice_on" or "voice_off", {})
end

local function drawSettings()
  if not overlayOpen then return end
  if ImGui.Begin("HECKLR settings", ImGuiWindowFlags.AlwaysAutoResize) then
    local status, ok = companionStatus()
    if ok then ImGui.TextColored(C.cyan[1], C.cyan[2], C.cyan[3], 1, "Companion: " .. status)
    else ImGui.TextColored(C.red[1], C.red[2], C.red[3], 1, "Companion: " .. status .. " (is heckler.py running?)") end
    ImGui.Separator()

    local v, changed = ImGui.Checkbox("Mute (stops Claude calls too)", settings.muted)
    if changed then setMuted(v) end
    local names = { "gentle", "teasing", "snarky", "brutal", "merciless", "UNHINGED" }
    v, changed = ImGui.SliderInt("Savagery", settings.savagery, 1, 6, names[settings.savagery] or "%d")
    if changed and v ~= settings.savagery then
      settings.savagery = math.max(1, math.min(6, v))
      saveSettings()
      emit("savagery", { level = settings.savagery })
    end
    v, changed = ImGui.Checkbox("Speak lines aloud", settings.voice)
    if changed then setVoice(v) end
    ImGui.Text("Show lines as:")
    for _, mode in ipairs({ { "subtitles", "Dialogue subtitles" }, { "bubble", "Speech bubble" }, { "both", "Both" } }) do
      ImGui.SameLine()
      if ImGui.RadioButton(mode[2], settings.display == mode[1]) then settings.display = mode[1]; saveSettings() end
    end
    if subtitleError and wantsSubtitles() then
      ImGui.TextColored(C.red[1], C.red[2], C.red[3], 1, "Subtitles failed, showing the bubble instead (see CET console).")
    end
    ImGui.TextColored(0.6, 0.6, 0.6, 1, "Subtitles need the game's subtitle option on (Settings > Interface).")
    v, changed = ImGui.Checkbox("Also use the game's on-screen message", settings.showNative)
    if changed then settings.showNative = v; saveSettings() end
    v, changed = ImGui.SliderFloat("Bubble height", settings.bubbleY, 0.02, 0.85, "%.2f")
    if changed then settings.bubbleY = v; saveSettings() end
    v, changed = ImGui.SliderFloat("Bubble width", settings.bubbleWidth, 0.2, 0.8, "%.2f")
    if changed then settings.bubbleWidth = v; saveSettings() end
    v, changed = ImGui.SliderFloat("Text size", settings.fontScale, 0.8, 2.5, "%.2f")
    if changed then settings.fontScale = v; saveSettings() end

    ImGui.Text(string.format("Top speed record: %d km/h", round(settings.topSpeedRecord, 0)))
    ImGui.SameLine()
    if ImGui.Button("Reset record") then settings.topSpeedRecord = 0; saveSettings() end
    ImGui.Separator()
    if ImGui.Button("Roast me now") then emit("roast_request", {}) end
    ImGui.SameLine()
    if ImGui.Button("Test bubble") then showQuip("Bubble check. Yes, I can see you. Unfortunately.") end
    ImGui.SameLine()
    if ImGui.Button("Replay last") and lastQuip then showQuip(lastQuip) end
    ImGui.Text("Hotkeys: CET overlay > Bindings > HECKLR")
  end
  ImGui.End()
end

-- CET wiring -----------------------------------------------------------------
registerForEvent("onInit", function()
  loadSettings()
  local f = io.open(EVENTS_FILE, "w") -- fresh log every game launch
  if f then f:close() end
  hookKills()
  hookFights()
  hookShops()
  hookSessions()
  emit("game_launch", { modVersion = Heckler.version, muted = settings.muted, voice = settings.voice,
                        savagery = settings.savagery })
  print("[HECKLR] online. Try not to embarrass yourself.")
end)

registerForEvent("onUpdate", function(dt)
  clock = clock + dt
  sampleAcc, inboxAcc, tickAcc = sampleAcc + dt, inboxAcc + dt, tickAcc + dt
  objectiveAcc, moneyAcc = objectiveAcc + dt, moneyAcc + dt

  if sampleAcc >= SAMPLE_INTERVAL then
    local step = sampleAcc
    sampleAcc = 0
    pcall(sample, step)
  end

  if objectiveAcc >= 5 then
    objectiveAcc = 0
    if session.active then
      local obj = readObjective()
      if obj and obj ~= s.objective then
        local had = s.objective
        s.objective = obj
        if had ~= nil then emit("objective", { text = obj }) end
      end
    end
  end

  if tickAcc >= TICK_INTERVAL then
    tickAcc = 0
    if session.active and not isPaused() then emit("tick", { idleSeconds = round(idle.since, 0) }) end
  end

  if inboxAcc >= INBOX_INTERVAL then
    inboxAcc = 0
    pcall(readInbox)
    pcall(pollDialogue)
  end

  advanceQuips()
end)

registerForEvent("onDraw", function()
  pcall(drawBubble)
  pcall(drawSettings)
end)

registerForEvent("onOverlayOpen", function() overlayOpen = true end)
registerForEvent("onOverlayClose", function() overlayOpen = false end)

registerHotkey("heckler_roast", "Roast me now", function() emit("roast_request", {}) end)
registerHotkey("heckler_mute", "Toggle mute", function() setMuted(not settings.muted) end)
registerHotkey("heckler_voice", "Toggle voice", function() setVoice(not settings.voice) end)
registerHotkey("heckler_replay", "Replay last quip", function() if lastQuip then showQuip(lastQuip) end end)

-- exposed for other mods / the CET console: GetMod("heckler").say("text")
Heckler.say = showQuip
Heckler.emit = emit
return Heckler
