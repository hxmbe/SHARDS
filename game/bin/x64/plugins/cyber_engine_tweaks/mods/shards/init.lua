-- SHARDS: in-game side of the SHARDS music player (the 100.7 SHARDS station + the SHARDS tab).
--   * Shows the song that's playing ("Artist - Title") in the radio list and the song-change popup.
--   * Picking 100.7 SHARDS again while it's playing skips to the next song.
--   * Feeds the SHARDS tab (r6/scripts/VRadioShards) with what's playing and the song lists,
--     and passes its button presses to the SHARDS helper.
--   * In menus / quickhacking / scanning, SHARDS keeps playing, quieter and muffled.
--   * "Headphones": once you turn SHARDS on it keeps playing through scenes, car rides, clubs and
--     places where the game normally cuts the radio. It dips smoothly whenever someone talks
--     (dialogue, calls), a little for background chatter, and sits under the music in clubs.
--     Turn it off the normal way (radio list, or the radio key). Levels: SHARDS -> Settings tab.
--   * Talks to the SHARDS helper through small files in this folder:
--       state.json  (helper -> game)   what's playing
--       view.json   (helper -> game)   the list SHARDS is showing
--       cmd.json    (game -> helper)   button presses
-- Needs RadioExt. Does nothing at all if RadioExt or the SHARDS station is missing.

local VR = {
    station = "100.7 SHARDS",   -- must match radios/SHARDS/metadata.json "displayName"
    epoch = 0,
    n = 0,
    cmds = {},
    stateSeq = -1,
    state = nil,
    stateAt = 0,        -- VR.clock when the engine last wrote state.json (it beats every ~3 s)
    downShown = false,  -- "engine isn't running" message is on screen
    viewSeq = -1,
    view = nil,
    viewKind = "",
    lastOpen = "liked",
    popupOpen = false,
    popupOpenedAt = 0,
    cooldown = 0,
    clock = 0,
    lastActive = -100,
    activeWhenOpened = false,
    muffled = false,
    patched = false,
    t = 0,
    -- headphones
    want = false,       -- the player has SHARDS on; we keep it on
    recheck = -1,       -- seconds until we re-read "want" after a radio key press
    reviveAt = 0,
    level = 1.0,        -- current (smoothed) volume level
    target = 1.0,
    holdUntil = 0,
    volT = 0,
    lastVol = -1,
    why = "",
    userUntil = 0,
    tapAt = -1,         -- when Z was tapped (from the script side)
    vanillaTapAt = -100, -- when the game itself handled a Z tap      -- a short window after the player's own radio action (then RadioExt may stop us)
    callUntil = 0,
    raceUntil = 0,      -- race / combat music stay "on" a moment after the signal (no flicker)
    combatUntil = 0,      -- "on a call" stays true this long after the last call signal (no flicker)
    pausedForCall = false,
    onSettings = false, -- SHARDS is showing the Settings tab
    lastStation = nil,  -- name of the SHARDS station last played (main one or a playlist station)
    nameWhenOpened = nil, -- which SHARDS station was on when the radio list opened
    popKey = "",        -- last song the "now playing" popup was shown for
    copiedAt = -100,    -- when "Copy debug info" was pressed
}

-- Tunable levels (saved to settings.json). Volumes are fractions of your radio volume.
VR.cfg = {
    headphones = true,  -- keep SHARDS playing where the game cuts the radio
    volume = 1.0,       -- SHARDS's own volume (SHARDS [-]/[=]), on top of the game's radio volume
    talk = 0.3,         -- someone talking to you / phone call (low enough for every word, still the vibe)
    chatter = 0.6,      -- background chatter nearby (multiplies)
    scene = 0.45,       -- cinematic scenes, scripted rides (when nobody is talking)
    club = 0.7,         -- clubs and bars with their own music (Afterlife etc.)
    menu = 0.6,         -- menus / scanner / quickhacks (also muffled)
    hold = 5.0,         -- seconds to stay down after a line ends (no pumping between lines)
    calls = "dip",      -- on a phone call: "dip" (stay low the whole call), "pause", or "none"
    chatterOn = true,   -- small dip for crowd chatter
    race = 0.15,        -- during street races (the game's race music)
    combat = 0.5,       -- in combat (the game's combat music)
    nomusic = false,    -- mute the game's own music while SHARDS plays
    unlock = true,      -- the radio (Z) works everywhere: missions, scenes, races and rides can't lock it
    popup = true,       -- show "Now playing" on screen when the song changes
    ver = 2,            -- settings version (2: softer dialogue dip, longer hold)
}

-- The Settings tab in SHARDS (F cycles the choice on the selected row).
local SETTINGS = {
    { key = "headphones", name = "Headphones", page = "Keep playing everywhere", desc = "Keep playing in missions and scenes",
      group = "play", long = "Music keeps playing everywhere: missions, scenes, clubs, menus. It just gets quieter or muffled. Turn off to let the game cut it like a normal radio.",
      opts = { { true, "ON" }, { false, "OFF" } } },
    { key = "popup", name = "Song popup", page = "Now playing popup", desc = "Show the song when it changes",
      group = "play", long = "Shows the song name and artist on screen for a few seconds when a new song starts.",
      opts = { { true, "ON" }, { false, "OFF" } } },
    { key = "calls", name = "Phone calls", desc = "What music does on a call",
      group = "talk", long = "During holocalls: stay quietly underneath (Dip), pause until the call ends (Pause), or do nothing (Ignore).",
      opts = { { "dip", "DIP" }, { "pause", "PAUSE" }, { "none", "IGNORE" } } },
    { key = "talk", name = "When people talk", desc = "How low it dips under dialogue",
      group = "talk", long = "How quiet the music gets while someone talks to you. SOFT keeps every word clear and still lets you feel the music; LOW and MUTE go further.",
      opts = { { 0.0, "MUTE" }, { 0.12, "LOW" }, { 0.3, "SOFT" }, { 0.45, "VIBE" }, { 1.0, "NO DIP" } } },
    { key = "chatterOn", name = "Crowd chatter", desc = "Small dip for chatter nearby",
      group = "talk", long = "Dips a little when people nearby are chatting (not talking to you).",
      opts = { { true, "ON" }, { false, "OFF" } } },
    { key = "scene", name = "Scenes & rides", desc = "Cutscenes and scripted rides",
      group = "world", long = "Volume during cinematic moments and scripted rides when nobody is talking.",
      opts = { { 0.3, "30%" }, { 0.45, "45%" }, { 0.7, "70%" }, { 1.0, "FULL" } } },
    { key = "club", name = "Clubs & bars", desc = "Over the club's own music",
      group = "world", long = "Volume inside clubs and bars that play their own music (Afterlife, Lizzie's...).",
      opts = { { 0.5, "50%" }, { 0.7, "70%" }, { 1.0, "FULL" } } },
    { key = "nomusic", name = "Mute game music", desc = "Only your music while it plays",
      group = "game", long = "Turns the game's own music (combat, races, missions) off while SHARDS is playing, so the two never overlap. It comes back when you pause or turn SHARDS off. Voices and sound effects stay.",
      opts = { { true, "ON" }, { false, "OFF" } } },
    { key = "race", name = "Races", desc = "Under the race's own music",
      group = "game", long = "Street races play their own music. SHARDS fades down so the two don't clash. Mute to hear only the race music.",
      opts = { { 0.0, "MUTE" }, { 0.15, "LOW" }, { 0.35, "35%" }, { 1.0, "FULL" } } },
    { key = "combat", name = "Combat", desc = "Under the combat music",
      group = "game", long = "Fights start the game's combat music. SHARDS fades down until the fight is over, then comes back.",
      opts = { { 0.0, "MUTE" }, { 0.25, "25%" }, { 0.5, "50%" }, { 1.0, "FULL" } } },
    { key = "menu", name = "In menus", desc = "Map, inventory, scanner (muffled)",
      group = "world", long = "Volume in the map, inventory, scanner and quickhacks. The music also sounds muffled, like through a wall.",
      opts = { { 0.4, "40%" }, { 0.6, "60%" }, { 0.8, "80%" }, { 1.0, "FULL" } } },
}

-- Option labels for the game's Settings page ("NO DIP" -> "No dip").
local function nice(label)
    return label:sub(1, 1):upper() .. label:sub(2):lower()
end

local function readJson(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    if not s or s == "" then return nil end
    local ok, data = pcall(json.decode, s)
    if ok then return data end
    return nil
end

-- state.json / view.json are checked 10 times a second on the game's thread. Their first field is
-- "seq", so peek at it and only parse the whole file (slow in Lua) when the engine wrote something new.
local function readJsonNew(path, lastSeq)
    local f = io.open(path, "r")
    if not f then return nil end
    local head = f:read(48)
    if not head then f:close(); return nil end
    local seq = tonumber(head:match('^{"seq":%s*(%-?%d+)'))
    if seq ~= nil and seq == lastSeq then f:close(); return nil end
    local rest = f:read("*a") or ""
    f:close()
    local ok, data = pcall(json.decode, head .. rest)
    if ok then return data end
    return nil
end

-- ------------------------------------------------------------------ settings
local function loadSettings()
    local s = readJson("settings.json")
    if type(s) ~= "table" then return end
    if (tonumber(s.ver) or 1) < 2 then s.talk, s.hold, s.ver = nil, nil, nil end
    for k, v in pairs(VR.cfg) do
        if type(s[k]) == type(v) then VR.cfg[k] = s[k] end
    end
end

local function saveSettings()
    local f = io.open("settings.json", "w")
    if f then f:write(json.encode(VR.cfg)); f:close() end
end

function VR.send(op, args)
    VR.n = VR.n + 1
    local c = args or {}
    c.n = VR.n
    c.op = op
    table.insert(VR.cmds, c)
    while #VR.cmds > 10 do table.remove(VR.cmds, 1) end
    local f = io.open("cmd.json", "w")
    if f then
        f:write(json.encode({ epoch = VR.epoch, cmds = VR.cmds }))
        f:close()
    end
end

local function radioExt()
    local rx = GetMod("radioExt")
    if rx and rx.radioManager then return rx end
    return nil
end

-- Why there's no SHARDS station in the radio list, when we can tell. RadioExt quietly loads no
-- custom stations at all when its RED4ext part (RadioExt.dll) is missing or older than it needs.
function VR.radioProblem()
    if VR.clock - (VR.rxCheckAt or -10) < 2 then return VR.rxWhy end
    VR.rxCheckAt = VR.clock
    local why = nil
    local mod = GetMod("radioExt")
    if not mod then
        why = "RadioExt isn't installed (or CET didn't load it). SHARDS plays through RadioExt: install it from Nexus, then restart the game."
    elseif not mod.radioManager then
        local ok, v = pcall(function() return tostring(RadioExt.GetVersion()) end)
        if RadioExt == nil or not ok then
            why = "RadioExt is only half installed: its RED4ext part (red4ext\\plugins\\RadioExt with RadioExt.dll) is missing, so it loads no stations. Reinstall RadioExt from Nexus (the whole zip), then restart the game."
        else
            why = "RadioExt's two parts don't match (RED4ext part is " .. v .. "), so it loads no stations. Reinstall the latest RadioExt from Nexus (the whole zip), then restart the game."
        end
    elseif not mod.radioManager:getRadioByName(VR.station) then
        why = "RadioExt is running but didn't load the SHARDS station. Make sure the folder ...\\mods\\radioExt\\radios\\SHARDS has its metadata.json, then restart the game (RadioExt only reads stations at startup)."
    end
    VR.rxWhy = why
    return why
end

-- Why the SHARDS tab isn't on the radio screen, when we can tell. The screen is redscript and needs
-- Codeware; without it SHARDS switches that part off (after a game patch Codeware or RED4ext is
-- often the one that hasn't been updated yet). Only checked in a loaded save: menus have no bridge.
function VR.screenProblem()
    if VR.clock - (VR.scCheckAt or -10) < 2 then return VR.scWhy end
    VR.scCheckAt = VR.clock
    local why = nil
    local ok, player = pcall(function() return Game.GetPlayer() end)
    if ok and player and not VR.bridge() then
        if Codeware == nil then
            why = "Codeware isn't loaded. Update RED4ext and Codeware to the versions made for your game version, then restart the game."
        else
            why = "The SHARDS script (r6\\scripts\\SHARDS\\Shards.reds) isn't loaded. Update redscript, make sure that file is there, then restart the game. Details are in r6\\logs\\redscript_rCURRENT.log."
        end
    end
    VR.scWhy = why
    return why
end

-- SHARDS stations: the main one, plus one per playlist (RadioExt folders the engine names SHARDS_1, SHARDS_2...).
local function isOurRadio(r)
    return r ~= nil and (r.name == VR.station or (type(r.path) == "string" and r.path:sub(1, 7) == "SHARDS_"))
end

function VR.isOurs(name)
    if name == VR.station then return true end
    local rx = radioExt()
    if not rx then return false end
    return isOurRadio(rx.radioManager:getRadioByName(name))
end

local function activeOurs()
    local rx = radioExt()
    if not rx then return nil end
    for _, r in pairs(rx.radioManager.radios or {}) do
        if isOurRadio(r) and r.channels ~= nil and r.channels[-1] == true then return r end
    end
    return nil
end

-- The SHARDS station that's on, else the one played last, else 100.7 SHARDS.
function VR.ourStation()
    local rx = radioExt()
    if not rx then return nil end
    local r = activeOurs()
    if r then return r end
    if VR.lastStation then
        r = rx.radioManager:getRadioByName(VR.lastStation)
        if isOurRadio(r) then return r end
    end
    return rx.radioManager:getRadioByName(VR.station)
end

function VR.ourStationActive()
    return activeOurs() ~= nil
end

-- Tune the car radio / Radioport to SHARDS (same steps as picking it in the radio list).
function VR.ensureStation()
    VR.want = true                     -- the player asked for music: keep it on from here
    if VR.ourStationActive() then return end
    local rx, r = radioExt(), VR.ourStation()
    if not rx or not r then return end
    pcall(function()
        rx.radioManager.managerV:switchToRadio(r)
        GetPlayer():GetQuickSlotsManager():SendRadioEvent(true, true, r.index)
    end)
    -- In missions and scenes the game ignores radio requests; start SHARDS directly instead.
    if not VR.ourStationActive() then
        local ok, blocked = pcall(function() return GetPlayer():GetPocketRadio():IsRestricted() end)
        if not ok or blocked then
            pcall(function() r:activate(-1, false) end)
            VR.lastVol = -1
            VR.reviveAt = VR.clock + 2.0
        end
    end
end

-- Open the radio on the SHARDS tab, anywhere (also used by the CET hotkey).
function VR.open()
    local b = VR.bridge()
    if not b then return false end
    local ok, opened = pcall(function() return b:OpenRadio() end)
    return ok and opened
end

local function applyLabel(text)
    local r = VR.ourStation()
    if not r or not text or text == "" then return end
    if r.currentSong and r.currentSong.path == text then return end
    r.currentSong = { path = text, length = 0 }
    pcall(function() r:tryUpdateUI() end)   -- refreshes the radio list text + song-change popup
end

-- ------------------------------------------------------------------ SHARDS bridge
function VR.bridge()
    local ok, b = pcall(function() return Game.GetScriptableSystemsContainer():Get("ShardsBridge") end)
    if ok and b then return b end
    return nil
end

local function fmtTime(sec)
    sec = math.floor(tonumber(sec) or 0)
    if sec <= 0 then return "" end
    return string.format("%d:%02d", math.floor(sec / 60), sec % 60)
end

local function pushNow(s)
    local b = VR.bridge()
    if not b or not s then return end
    local t = s.track or {}
    pcall(function()
        b:SetNow(t.title or "", t.artist or "", s.context or "", s.status or "",
            tonumber(s.position) or 0, tonumber(t.duration) or 0,
            s.playing == true, s.loading == true, s["repeat"] == true, s.saved == true, s.live == true,
            s.shuffle == true)
        local nxt = (s.up_next or {})[1]
        b:SetExtra(t.album or "", nxt and ((nxt.title or "") .. "  -  " .. (nxt.artist or "")) or "")
    end)
    -- Cover art: a 32x32 colour grid the helper writes to art.json when the song changes.
    if s.artkey and s.artkey ~= VR.artKey then
        local a = readJson("art.json")
        if a and a.key == s.artkey then
            VR.artKey = s.artkey
            pcall(function() b:SetArt(a.key, a.px or "", tonumber(a.n) or 32) end)
        end
    end
end

-- The engine rewrites state.json at least every 3 s. Give it time to start with the game, then
-- if it's gone quiet for 15 s it isn't running (blocked, missing files, mod manager trouble).
function VR.engineDown()
    return VR.clock > 45 and VR.clock - VR.stateAt > 15
end

local function pushView(v)
    local b = VR.bridge()
    if not b or not v then return end
    if VR.onSettings then return end     -- Settings tab is showing; the list comes back when you leave it
    local kind = v.kind or ""
    if kind == "info" then kind = VR.lastOpen end   -- e.g. "connect Spotify" message for Liked / Playlists
    VR.viewKind = kind
    pcall(function()
        b:BeginList(kind, v.title or "", v.message or "", tonumber(v.offset) or 0, tonumber(v.total) or 0)
        for _, it in ipairs(v.items or {}) do
            if kind == "playlists" then
                local n = tonumber(it.count) or 0
                local by = (it.owner and it.owner ~= "") and ("Playlist  -  " .. it.owner) or "Playlist"
                b:AddRow(it.name or "", by, tostring(n) .. (n == 1 and " song" or " songs"))
                pcall(function() b:AddRowExtra("", it.thumb or "") end)
            else
                b:AddRow(it.title or "", it.artist or "", fmtTime(it.duration))
                pcall(function() b:AddRowExtra(it.album or "", it.thumb or "") end)
            end
        end
        b:EndList()
    end)
end

local function optIndex(def)
    local v = VR.cfg[def.key]
    for i, o in ipairs(def.opts) do
        if type(v) == "number" and type(o[1]) == "number" then
            if math.abs(v - o[1]) < 0.005 then return i end
        elseif v == o[1] then
            return i
        end
    end
    return 0   -- a value not in the list (older settings file)
end

local function pushSettings()
    local b = VR.bridge()
    if not b then return end
    pcall(function()
        b:BeginList("settings", "Settings", "", 0, #SETTINGS)
        for _, def in ipairs(SETTINGS) do
            -- like the game's own settings: only the current choice, between arrows
            local cur = optIndex(def)
            local label = cur > 0 and def.opts[cur][2] or "CUSTOM"
            b:AddRow(def.name, def.desc, "")
            b:AddRowExtra("<   " .. label .. "   >", "")
        end
        b:EndList()
    end)
end

VR.ns = {}   -- option widgets on the game's Settings page, by setting key

local function syncNative(key)
    local ns, o = GetMod("nativeSettings"), VR.ns[key]
    if not (ns and o) then return end
    local v = VR.cfg[key]
    pcall(function()
        if o.type == "switch" then ns.setOption(o, v == true)
        elseif o.type == "rangeInt" then ns.setOption(o, math.floor(v * 100 + 0.5))
        elseif o.type == "rangeFloat" then ns.setOption(o, v)
        elseif o.type == "selectorString" then
            for i, def in ipairs(SETTINGS) do
                if def.key == key then
                    local idx = optIndex(def)
                    if idx > 0 then ns.setOption(o, idx) end
                end
            end
        end
    end)
end

local function cycleSetting(index)
    local def = SETTINGS[index + 1]
    if not def then return end
    local nextI = optIndex(def) % #def.opts + 1
    VR.cfg[def.key] = def.opts[nextI][1]
    syncNative(def.key)
    saveSettings()
    VR.lastVol = -1
    if def.key == "calls" and VR.pausedForCall and VR.cfg.calls ~= "pause" then
        VR.pausedForCall = false
        VR.send("resume")
    end
    pushSettings()
end

local function onShardsSend(op, arg, index)
    index = tonumber(index) or 0
    if op == "radiotap" then          -- Z tapped; acted on in onUpdate only if the game ignored it
        VR.tapAt = VR.clock
        return
    end
    if op == "open" and arg == "settings" then
        VR.onSettings = true
        pushSettings()
        return
    end
    if op == "setting" then
        cycleSetting(index)
        return
    end
    if op == "open" or op == "search" then VR.onSettings = false end
    if op == "open" then
        VR.lastOpen = arg
        VR.send("open", { what = arg })
    elseif op == "search" then
        VR.lastOpen = "search"
        VR.send("open", { what = "search", q = arg })
    elseif op == "pick" then
        if VR.viewKind ~= "playlists" then VR.ensureStation() end
        VR.send("pick", { index = index })
    elseif op == "page" then
        VR.send("page", { offset = index })
    elseif op == "save" then
        if index >= 0 then VR.send("save", { index = index }) else VR.send("save") end
    elseif op == "toggle" then
        if VR.ourStationActive() then VR.send("toggle") else VR.ensureStation() end  -- tuning in resumes by itself
    elseif op == "next" or op == "prev" then
        VR.ensureStation()
        VR.send(op)
    elseif op == "repeat" or op == "shuffle" then
        VR.send(op)
    elseif op == "volume" then
        VR.cfg.volume = math.max(0, math.min(100, index)) / 100
        syncNative("volume")
        saveSettings()
        VR.lastVol = -1
    end
end

-- ------------------------------------------------------------------ menus: keep playing, muffled
local function radioVolumeMult()
    local ok, v = pcall(function()
        local name = GetMountedVehicle(GetPlayer()) and "CarRadioVolume" or "RadioportVolume"
        return Game.GetSettingsSystem():GetVar("/audio/volume", name):GetValue()
    end)
    if ok and type(v) == "number" then return v / 100 end
    return 1
end

local function wantMuffle()
    if VR.popupOpen then return false end   -- the radio / SHARDS window itself: play clearly
    local rx = radioExt()
    if rx and rx.runtimeData and rx.runtimeData.inMenu then return true end
    local ok, res = pcall(function()
        local hud = Game.GetScriptableSystemsContainer():Get("HUDManager")
        if not hud then return false end
        if hud:IsQuickHackPanelOpened() or hud:IsHackingMinigameActive() then return true end
        return EnumInt(hud:GetActiveMode()) == 4   -- scanner
    end)
    return ok and res == true
end

local function patchMenuHandling()
    if VR.patched then return end
    local rx = radioExt()
    if not rx or not rx.radioManager.managerV then return end
    local rm = rx.radioManager
    local original = rm.handleMenu
    rm.handleMenu = function(self)
        -- RadioExt stops custom stations in menus; keep SHARDS on (it gets muffled instead).
        local ok, active = pcall(VR.ourStationActive)
        if ok and active then return end
        return original(self)
    end
    -- The game sends "radio off" again every time something nearby changes while the Radioport is
    -- blocked (calls, scenes, even V's pose), and RadioExt then stops every custom station. With
    -- headphones on, ignore those: only the player's own radio actions may stop SHARDS.
    local mv = rm.managerV
    local originalDisable = mv.disableCustomRadio
    mv.disableCustomRadio = function(self)
        local keep = VR.cfg.headphones and VR.want and VR.clock >= VR.userUntil and VR.ourStationActive()
        if keep then
            local ours = VR.ourStation()
            for _, radio in pairs(self.manager.radios) do
                if radio ~= ours then pcall(function() radio:deactivate(-1) end) end
            end
            return
        end
        return originalDisable(self)
    end
    VR.patched = true
end

local function updateMuffle()
    local want = VR.ourStationActive() and wantMuffle()
    if want == VR.muffled then return end
    VR.muffled = want
    VR.send("muffle", { on = want })
end

-- ------------------------------------------------------------------ headphones: keep playing + duck
local function player()
    local ok, p = pcall(Game.GetPlayer)
    if ok and p then return p end
    return nil
end

local function inGame()
    local p = player()
    if not p then return false end
    local ok, pre = pcall(function() return Game.GetSystemRequestsHandler():IsPreGame() end)
    if ok and pre then return false end
    return true
end

-- "Mute game music": the game's own Music volume goes to 0 while SHARDS plays. The player's level is
-- written to gamemusic.json first, so a crash or quitting mid-song can't leave their music at 0:
-- the next start puts it back.
VR.musicWas = nil       -- the player's Music volume while we hold it at 0
VR.musicOffAt = -100    -- last moment muting was wanted
VR.inSettings = false   -- the game's Settings screen is open (show and save the real level there)

local function rememberMusic(v)
    local f = io.open("gamemusic.json", "w")
    if not f then return false end
    f:write(json.encode({ restore = v or 0 }))
    f:close()
    VR.musicWas = v
    return true
end

local function loadMusicWas()
    local v = tonumber((readJson("gamemusic.json") or {}).restore)
    if v and v > 0 then VR.musicWas = v end
end

local function musicVar()
    return Game.GetSettingsSystem():GetVar("/audio/volume", "MusicVolume")
end

function VR.restoreGameMusic()
    if not VR.musicWas then return end
    local var = musicVar()
    if var:GetValue() == 0 then var:SetValue(math.floor(VR.musicWas)) end
    if var:GetValue() ~= 0 then rememberMusic(nil) end   -- only forget it once it's really back
end

function VR.updateGameMusic()
    local s = VR.state or {}
    local want = VR.cfg.nomusic and VR.cfg.volume > 0 and s.playing == true and not VR.engineDown()
        and VR.ourStationActive() and inGame()
    if want then VR.musicOffAt = VR.clock end
    if VR.cfg.nomusic and not VR.inSettings and VR.clock - VR.musicOffAt < 1.5 and inGame() then   -- short gaps don't count
        local var = musicVar()
        local v = var:GetValue()
        if v > 0 and rememberMusic(v) then var:SetValue(0) end
    else
        VR.restoreGameMusic()
    end
end

-- The level SHARDS should sit at right now (before smoothing), and a short reason for the overlay.
local function duckTarget()
    local c = VR.cfg
    local lvl, why = 1.0, "normal"
    local b = VR.bridge()
    if not b then return lvl, why end
    local function ask(fn)
        local ok, v = pcall(fn)
        if ok then return v end
        return nil
    end
    if ask(function() return b:InClub() end) == true then lvl, why = c.club, "club" end
    if ask(function() return b:InScene() end) == true and c.scene < lvl then lvl, why = c.scene, "scene" end
    -- The game's own music: races and combat. SHARDS steps back under it.
    if c.race < 1 and ask(function() return b:InRace() end) == true then VR.raceUntil = VR.clock + 2.0 end
    local muted = VR.musicWas ~= nil        -- "Mute game music": nothing to step back for
    if not muted and VR.clock < VR.raceUntil and c.race < lvl then lvl, why = c.race, "race" end
    if c.combat < 1 and ask(function() return b:InCombat() end) == true then VR.combatUntil = VR.clock + 4.0 end
    if not muted and VR.clock < VR.combatUntil and c.combat < lvl then lvl, why = c.combat, "combat" end
    local talk = tonumber(ask(function() return b:TalkLevel() end)) or 0

    -- phone call: sticky for a few seconds so it doesn't flicker between lines
    if talk == 3 or ask(function() return b:OnCall() end) == true then VR.callUntil = VR.clock + 3.0 end
    local onCall = VR.clock < VR.callUntil and c.calls ~= "none"
    if onCall then
        if c.talk < lvl then lvl, why = c.talk, "call" end
        if c.calls == "pause" and not VR.pausedForCall and (VR.state or {}).playing then
            VR.pausedForCall = true
            VR.send("pause")
        end
    elseif VR.pausedForCall then
        VR.pausedForCall = false
        VR.send("resume")
    end

    if not onCall then
        if talk == 2 or (talk == 3 and c.calls ~= "none") then
            VR.holdUntil = VR.clock + c.hold
            VR.lastLine = VR.clock
        end
        -- in a dialogue scene, stay down for the whole conversation, not just between close lines
        if VR.clock - (VR.lastLine or -99) < 20 and ask(function() return b:InScene() end) == true then
            VR.holdUntil = math.max(VR.holdUntil, VR.clock + 0.5)
        end
        if VR.clock < VR.holdUntil then
            if c.talk < lvl then lvl, why = c.talk, "talking" end
        elseif talk == 1 and c.chatterOn then
            lvl, why = lvl * c.chatter, why .. "+chatter"
        end
    end
    if VR.muffled then lvl, why = lvl * c.menu, why .. "+menu" end
    return lvl, why
end

local function applyVolume(force)
    local r = VR.ourStation()
    if not r or not VR.ourStationActive() then VR.lastVol = -1; return end
    local vol = (r.volume or 1) * radioVolumeMult() * 0.4 * VR.level * VR.cfg.volume
    if force or math.abs(vol - VR.lastVol) > 0.002 then
        VR.lastVol = vol
        pcall(function() RadioExt.SetVolume(-1, vol) end)
    end
end

-- Smooth the level: dips fast (~0.15 s) so the first words are clear, comes back slowly (~1.2 s).
local function smoothLevel(dt)
    -- under game music, fade like a DJ (~0.8 s) instead of the quick dip used for dialogue
    local gameMusic = VR.why == "race" or VR.why == "combat"
    local talking = VR.why == "talking" or VR.why == "call"
    local tc
    if VR.target < VR.level then
        tc = gameMusic and 0.8 or (talking and 0.3 or 0.15)   -- talk: a quick but soft dip
    else
        tc = 2.0                                               -- swell back up gently
    end
    local k = 1 - math.exp(-dt / tc)
    VR.level = VR.level + (VR.target - VR.level) * k
end

-- Keep SHARDS on where the game would cut it (scenes, clubs, riding as a passenger...).
local function keepAlive()
    if VR.recheck >= 0 then return end
    if VR.ourStationActive() then
        VR.want = true
        return
    end
    if not (VR.cfg.headphones and VR.want and inGame()) then return end
    if VR.clock < VR.reviveAt then return end
    VR.reviveAt = VR.clock + 2.0
    local r = VR.ourStation()
    if r then
        pcall(function() r:activate(-1, false) end)
        VR.lastVol = -1
    end
end

local function stopHeadphones()
    VR.want = false
    local rx = radioExt()
    if rx then pcall(function() rx.radioManager.managerV:disableCustomRadio() end) end
end

-- ------------------------------------------------------------------ radio list window
local function popupClosed()
    VR.popupOpen = false
end

registerForEvent("onInit", function()
    VR.epoch = os.time()
    loadSettings()
    loadMusicWas()
    pcall(function() Observe("SettingsMainGameController", "OnInitialize", function() VR.inSettings = true; pcall(VR.restoreGameMusic) end) end)
    pcall(function() Observe("SettingsMainGameController", "OnUninitialize", function() VR.inSettings = false; VR.musicOffAt = -100 end) end)

    -- The radio key: if the game has the Radioport blocked, the key does nothing in vanilla, so here
    -- it turns our "headphones" off. Otherwise just re-read what the player ended up with.
    pcall(function()
        Observe("PocketRadio", "HandleRadioToggleEvent", function(this)
            local ok, restricted = pcall(function() return this:IsRestricted() end)
            VR.vanillaTapAt = VR.clock
            if ok and restricted and VR.want then stopHeadphones()
            else VR.userUntil = VR.clock + 0.6; VR.recheck = 0.4 end
        end)
    end)
    pcall(function()
        Observe("VehicleComponent", "OnRadioToggleEvent", function() VR.vanillaTapAt = VR.clock; VR.userUntil = VR.clock + 0.6; VR.recheck = 0.4 end)
    end)

    pcall(function()
        ObserveAfter("VehicleRadioPopupGameController", "SetupData", function(this)
            VR.popupOpen = true
            VR.popupOpenedAt = VR.clock
            VR.activeWhenOpened = VR.ourStationActive() or (VR.clock - VR.lastActive) < 1.0
            local r = activeOurs()
            VR.nameWhenOpened = r and r.name or (VR.activeWhenOpened and VR.lastStation) or nil
        end)
    end)
    pcall(function() Observe("VehicleRadioPopupGameController", "OnClose", popupClosed) end)
    pcall(function() Observe("VehicleRadioPopupGameController", "OnUninitialize", popupClosed) end)

    -- Picking 100.7 SHARDS again while it's already playing = next song.
    -- Runs just before RadioExt switches stations, so "already playing" is the state before this pick.
    -- Never skips while a song is still loading or just started (that made it look silent).
    pcall(function()
        Observe("VehicleRadioPopupGameController", "Activate", function(this)
            if not IsDefined(this.selectedItem) then return end
            local ok, name = pcall(function() return this.selectedItem:GetStationData().record:DisplayName() end)
            if not ok then return end
            if not VR.isOurs(name) then         -- switched away (or "no station"): headphones off
                VR.activeWhenOpened = false
                VR.want = false
                return
            end
            VR.want = true
            local before = activeOurs()
            local beforeName = before and before.name or VR.nameWhenOpened
            VR.lastStation = name
            if beforeName ~= name then return end   -- another SHARDS station: the engine switches playlists
            local s = VR.state or {}
            local wasPlaying = VR.ourStationActive() or VR.activeWhenOpened
            if wasPlaying and VR.cooldown <= 0 and not s.loading and (tonumber(s.position) or 0) >= 3 then
                VR.cooldown = 2.0
                VR.send("next")
            end
        end)
    end)

    -- SHARDS tab -> helper.
    pcall(function()
        Observe("ShardsBridge", "Send", function(_, op, arg, index)
            local ok, err = pcall(onShardsSend, op, arg, index)
            if not ok then spdlog.info("[SHARDS] shards command failed: " .. tostring(err)) end
        end)
    end)

    pcall(VR.buildNativeSettings)
    print("[SHARDS] loaded")
end)

-- ------------------------------------------------------------------ game Settings page (Mods tab)
local function setAndSave(key, transform)
    return function(v)
        if transform then v = transform(v) end
        if VR.cfg[key] == v then return end
        VR.cfg[key] = v
        saveSettings()
        VR.lastVol = -1
        if key == "calls" and VR.pausedForCall and v ~= "pause" then
            VR.pausedForCall = false
            VR.send("resume")
        end
        if key == "headphones" and not v then VR.want = VR.ourStationActive() end
        if VR.onSettings then pushSettings() end
        local b = VR.bridge()
        if key == "volume" and b then pcall(function() b:SetVolume(math.floor(v * 100 + 0.5)) end) end
    end
end

local DEFAULTS = {}
for k, v in pairs(VR.cfg) do DEFAULTS[k] = v end

local function defIndex(def)
    for i, o in ipairs(def.opts) do
        local d = DEFAULTS[def.key]
        if (type(d) == "number" and type(o[1]) == "number" and math.abs(d - o[1]) < 0.005) or d == o[1] then return i end
    end
    return 1
end

local function addSetting(ns, path, def)
    if type(def.opts[1][1]) == "boolean" then
        VR.ns[def.key] = ns.addSwitch(path, def.page or def.name, def.long, VR.cfg[def.key] == true, DEFAULTS[def.key], setAndSave(def.key))
        return
    end
    local labels = {}
    for i, o in ipairs(def.opts) do labels[i] = nice(o[2]) end
    local cur = optIndex(def)
    if cur == 0 then cur = defIndex(def) end
    VR.ns[def.key] = ns.addSelectorString(path, def.page or def.name, def.long, labels, cur, defIndex(def),
        setAndSave(def.key, function(i) return def.opts[i][1] end))
end

function VR.buildNativeSettings()
    local ns = GetMod("nativeSettings")
    if not ns then return false end
    local tab = "/shards"
    if ns.pathExists(tab) then return true end
    ns.addTab(tab, "SHARDS")
    local function group(name) local t = {} for _, d in ipairs(SETTINGS) do if d.group == name then t[#t + 1] = d end end return t end

    ns.addSubcategory(tab .. "/play", "Playback")
    for _, d in ipairs(group("play")) do addSetting(ns, tab .. "/play", d) end
    VR.ns.unlock = ns.addSwitch(tab .. "/play", "Radio works everywhere",
        "The radio (Z) always works: missions, scenes, races and rides can't lock it. Tap Z to turn music on or off, hold Z to open SHARDS. Off = the game's normal radio locks.",
        VR.cfg.unlock, DEFAULTS.unlock, setAndSave("unlock"))
    VR.ns.volume = ns.addRangeInt(tab .. "/play", "Volume", "SHARDS's own volume, on top of the game's radio volume. Same as - / = inside SHARDS.",
        0, 100, 5, math.floor(VR.cfg.volume * 100 + 0.5), math.floor(DEFAULTS.volume * 100 + 0.5),
        setAndSave("volume", function(v) return v / 100 end))

    ns.addSubcategory(tab .. "/talk", "Dialogue & calls")
    for _, d in ipairs(group("talk")) do addSetting(ns, tab .. "/talk", d) end
    VR.ns.hold = ns.addRangeFloat(tab .. "/talk", "Stay down between lines",
        "Seconds the music waits after someone stops talking before it comes back up. In dialogue scenes it also stays down through longer pauses. Longer = no pumping.",
        1.0, 10.0, 0.5, "%.1f s", VR.cfg.hold, DEFAULTS.hold, setAndSave("hold"))

    ns.addSubcategory(tab .. "/world", "World")
    for _, d in ipairs(group("world")) do addSetting(ns, tab .. "/world", d) end

    ns.addSubcategory(tab .. "/game", "Game music")
    for _, d in ipairs(group("game")) do addSetting(ns, tab .. "/game", d) end
    return true
end

-- ------------------------------------------------------------------ "Now playing" popup
local function screenMessage(text, secs)
    local ok = pcall(function()
        local msg = SimpleScreenMessage.new()
        msg.message = text
        msg.duration = secs
        msg.isShown = true
        pcall(function() msg.type = SimpleMessageType.Neutral end)
        local defs = GetAllBlackboardDefs().UI_Notifications
        Game.GetBlackboardSystem():Get(defs):SetVariant(defs.OnscreenMessage, ToVariant(msg), true)
    end)
    return ok
end

local function songPopup(s)
    local t = (s and s.track) or {}
    local title = t.title or ""
    if title == "" or not s.playing or s.loading then return end
    local key = title .. "|" .. (t.artist or "")
    if key == VR.popKey then return end
    VR.popKey = key                      -- once per song, even if it can't be shown right now
    if not VR.cfg.popup or VR.popupOpen or not VR.ourStationActive() then return end
    local ok, playing = pcall(inGame)
    if not ok or not playing then return end
    local artist = t.artist or ""
    screenMessage("Now playing: " .. title .. (artist ~= "" and ("  -  " .. artist) or ""), 4.0)
end

-- ------------------------------------------------------------------ debug info for bug reports
local function debugInfo()
    local L = {}
    local function add(k, v) L[#L + 1] = k .. ": " .. tostring(v) end
    L[1] = "SHARDS debug info"
    pcall(function() add("CET", GetVersion()) end)
    pcall(function() add("Game", Game.GetSystemRequestsHandler():GetGameVersion()) end)
    add("RadioExt", radioExt() and "found" or "NOT FOUND")
    pcall(function() add("RadioExt RED4ext part", RadioExt and tostring(RadioExt.GetVersion()) or "MISSING") end)
    add("Radio problem", VR.radioProblem() or "none")
    add("SHARDS bridge (redscript)", VR.bridge() and "found" or "NOT FOUND")
    add("Codeware", Codeware ~= nil and "found" or "NOT FOUND")
    add("Native Settings", GetMod("nativeSettings") and "found" or "not installed")
    add("Engine running", VR.engineDown() and "NO" or "yes")
    add("Seconds since engine update", string.format("%.0f", VR.clock - VR.stateAt))
    local names = {}
    local rx = radioExt()
    if rx then for _, r in pairs(rx.radioManager.radios or {}) do if isOurRadio(r) then names[#names + 1] = r.name end end end
    add("SHARDS stations", #names > 0 and table.concat(names, ", ") or "none")
    add("Station on", (activeOurs() or {}).name or "none")
    local s = VR.state or {}
    add("Playing", tostring(s.playing) .. " / loading " .. tostring(s.loading) .. " / " .. tostring(s.label or "-"))
    add("Status", s.status or "")
    add("Spotify login", s.connected and "yes" or "no")
    add("Links", #(s.links or {}))
    local f = io.open("debug.txt", "r")
    if f then
        L[#L + 1] = "----- engine -----"
        L[#L + 1] = f:read("*a") or ""
        f:close()
    else
        L[#L + 1] = "(no debug.txt from the engine: it has never started from this folder)"
    end
    return table.concat(L, "\n")
end

-- Why the engine is off, when it said so itself (port taken, startup error): first line of debug.txt.
local function offReason()
    if VR.clock - (VR.offReadAt or -10) > 2 then
        VR.offReadAt = VR.clock
        VR.offWhy = nil
        local f = io.open("debug.txt", "r")
        if f then
            local l = f:read("*l")
            f:close()
            if l and l:sub(1, 11) == "ENGINE OFF:" then VR.offWhy = l:sub(13) end
        end
    end
    return VR.offWhy
end

local function copyDebug()
    local ok = pcall(function() ImGui.SetClipboardText(debugInfo()) end)
    VR.copiedAt = ok and VR.clock or -100
end

-- ------------------------------------------------------------------ CET overlay window
VR.overlay = false
registerForEvent("onShutdown", function() pcall(VR.restoreGameMusic) end)
registerForEvent("onOverlayOpen", function() VR.overlay = true end)
registerForEvent("onOverlayClose", function() VR.overlay = false end)

registerHotkey("shards_open", "Open SHARDS (works anywhere)", function() VR.open() end)

registerForEvent("onDraw", function()
    if not VR.overlay then return end
    if ImGui.Begin("SHARDS") then
        local s = VR.state or {}
        if VR.engineDown() then
            ImGui.TextColored(1, 0.35, 0.35, 1, "The SHARDS music engine isn't running.")
            local why = offReason()
            if why then ImGui.TextWrapped("Reason: " .. why) end
            ImGui.TextWrapped("Check that red4ext\\plugins\\SHARDS is in your game folder and that your antivirus didn't remove anything. Details are in %LOCALAPPDATA%\\SHARDS\\shards.log and engine_output.txt.")
            if ImGui.Button("Copy debug info##down") then copyDebug() end
            ImGui.SameLine()
            ImGui.TextDisabled("then paste it in a comment on the Nexus page")
        end
        local rxWhy = VR.radioProblem()
        if rxWhy then
            ImGui.TextColored(1, 0.35, 0.35, 1, "No SHARDS station in the radio list:")
            ImGui.TextWrapped(rxWhy)
            if ImGui.Button("Copy debug info##radio") then copyDebug() end
            ImGui.Separator()
        end
        local scWhy = VR.screenProblem()
        if scWhy then
            ImGui.TextColored(1, 0.35, 0.35, 1, "No SHARDS tab on the radio screen:")
            ImGui.TextWrapped(scWhy)
            if ImGui.Button("Copy debug info##screen") then copyDebug() end
            ImGui.Separator()
        end
        ImGui.Text((s.playing and "Playing: " or "Paused: ") .. tostring(s.label or "-"))
        if ImGui.Button("Open SHARDS") then VR.open() end
        ImGui.SameLine()
        if ImGui.Button(s.playing and "Pause" or "Play") then onShardsSend("toggle", "", 0) end
        ImGui.SameLine()
        if ImGui.Button("Next") then onShardsSend("next", "", 0) end
        ImGui.Separator()
        -- Playlists by link or music folders on this PC: no login, no account needed
        ImGui.Text("Add music: paste a playlist link or a folder on your PC (no login)")
        VR.linkInput = VR.linkInput or ""
        local lt, lchg = ImGui.InputText("##shardslink", VR.linkInput, 512)
        if lchg then VR.linkInput = lt end
        ImGui.SameLine()
        if ImGui.Button("Add") and VR.linkInput ~= "" then
            VR.send("add_link", { url = VR.linkInput }); VR.linkInput = ""
        end
        ImGui.SameLine()
        if ImGui.Button("Add my Music folder") then VR.send("add_link", { url = "~\\Music" }) end
        ImGui.TextDisabled("Links: Spotify, YouTube Music, SoundCloud, Apple Music, Deezer (Share > Copy link, must be public).")
        ImGui.TextDisabled("Folders: copy the path from File Explorer's address bar, e.g. D:\\Music\\Bandcamp")
        if s.status and s.status ~= "" then ImGui.TextWrapped(s.status) end
        local KIND = { spotify = "Spotify", spotify_album = "Spotify", youtube = "YouTube", soundcloud = "SoundCloud",
                       apple = "Apple Music", deezer = "Deezer", folder = "Folder" }
        for _, l in ipairs(s.links or {}) do
            ImGui.Text("  " .. tostring(l.name) .. "  (" .. tostring(l.count) .. ", " .. (KIND[l.kind] or "link") .. ")")
            ImGui.SameLine()
            if ImGui.SmallButton("Remove##" .. tostring(l.id)) then VR.send("remove_link", { id = l.id }) end
        end
        -- Advanced: full Spotify login (liked songs, private playlists). Optional, most people skip it.
        if ImGui.CollapsingHeader("Advanced: Spotify login (optional)") then
            if s.connected then
                ImGui.Text("Spotify: connected")
                ImGui.SameLine()
                if ImGui.Button("Reload library") then VR.send("open", { what = "refresh" }) end
                ImGui.SameLine()
                if ImGui.Button("Disconnect") then VR.send("disconnect") end
            else
                ImGui.TextWrapped("Only needed for Liked Songs and private playlists. Needs a Spotify Premium account.")
                ImGui.TextWrapped("1. Go to developer.spotify.com/dashboard, log in, Create app (any name). Tick Web API.")
                ImGui.TextWrapped("2. Add this Redirect URI to the app and save:")
                local uri = s.redirect or "http://127.0.0.1:43829/callback"
                ImGui.Text("   " .. uri)
                ImGui.SameLine()
                if ImGui.Button("Copy") then pcall(function() ImGui.SetClipboardText(uri) end) end
                ImGui.TextWrapped("3. Copy the app's Client ID, paste it here (Ctrl+V), then Connect. Log in in the browser that opens (alt-tab).")
                VR.clientIdInput = VR.clientIdInput or ""
                local txt, chg = ImGui.InputText("Client ID", VR.clientIdInput, 64)
                if chg then VR.clientIdInput = txt end
                if ImGui.Button("Connect Spotify") then
                    if VR.clientIdInput ~= "" then VR.send("client_id", { id = VR.clientIdInput }) end
                    VR.send("connect")
                end
            end
        end
        ImGui.Separator()
        local v, ch = ImGui.SliderInt("Volume", math.floor(VR.cfg.volume * 100 + 0.5), 0, 100, "%d%%")
        if ch then VR.cfg.volume = v / 100; syncNative("volume"); saveSettings(); VR.lastVol = -1
            local b = VR.bridge(); if b then pcall(function() b:SetVolume(v) end) end end
        local on, ch2 = ImGui.Checkbox("Radio works everywhere", VR.cfg.unlock)
        if ch2 then VR.cfg.unlock = on; syncNative("unlock"); saveSettings() end
        for _, def in ipairs(SETTINGS) do
            local labels = {}
            for i, o in ipairs(def.opts) do labels[i] = nice(o[2]) end
            local cur = math.max(optIndex(def), 1) - 1
            local nv, ch3 = ImGui.Combo(def.name, cur, labels, #labels)
            if ch3 and nv ~= cur then
                VR.cfg[def.key] = def.opts[nv + 1][1]
                syncNative(def.key); saveSettings(); VR.lastVol = -1
                if VR.onSettings then pushSettings() end
            end
        end
        local h, ch4 = ImGui.SliderFloat("Stay down between lines", VR.cfg.hold, 1.0, 10.0, "%.1f s")
        if ch4 then VR.cfg.hold = h; syncNative("hold"); saveSettings() end
        ImGui.TextDisabled("Also in Esc > Settings > Mods > SHARDS")
        ImGui.Separator()
        if ImGui.Button("Copy debug info") then copyDebug() end
        ImGui.SameLine()
        if VR.clock - VR.copiedAt < 3 then
            ImGui.Text("Copied. Paste it (Ctrl+V) in your bug report.")
        else
            ImGui.TextDisabled("For bug reports: versions, folders and the engine log")
        end
    end
    ImGui.End()
end)

registerForEvent("onUpdate", function(dt)
    VR.clock = VR.clock + dt
    if VR.cooldown > 0 then VR.cooldown = VR.cooldown - dt end
    if VR.recheck >= 0 then
        VR.recheck = VR.recheck - dt
        if VR.recheck < 0 then VR.want = VR.ourStationActive() end
    end
    smoothLevel(dt)
    VR.volT = VR.volT + dt
    if VR.volT >= 0.05 then
        local periodic = VR.volT > 0 and (VR.clock % 0.5) < 0.05   -- re-assert now and then (RadioExt resets it)
        VR.volT = 0
        pcall(applyVolume, periodic)
    end
    if VR.popupOpen and VR.clock - VR.popupOpenedAt > 120 then VR.popupOpen = false end
    -- Z tapped where the game ignores it (locked car radio, scripted rides): on/off for SHARDS.
    if VR.tapAt >= 0 and VR.clock - VR.tapAt > 0.3 then
        local tapped = VR.tapAt
        VR.tapAt = -1
        if VR.cfg.unlock and VR.vanillaTapAt < tapped - 0.1 then
            if VR.ourStationActive() then
                stopHeadphones()
            else
                VR.ensureStation()
            end
        end
    end

    VR.t = VR.t + dt
    if VR.t < 0.1 then return end
    VR.t = 0

    patchMenuHandling()
    pcall(updateMuffle)
    pcall(keepAlive)
    pcall(VR.updateGameMusic)
    local ok, lvl, why = pcall(duckTarget)
    if ok then VR.target, VR.why = lvl, why end
    if not VR.popupOpen and VR.ourStationActive() then VR.lastActive = VR.clock end
    local on = activeOurs()
    if on then VR.lastStation = on.name end

    local s = readJsonNew("state.json", VR.stateSeq)
    if s and s.seq ~= VR.stateSeq then
        VR.stateAt = VR.clock
        if VR.downShown then VR.downShown = false; VR.viewSeq = -1 end   -- engine is back: show the real list again
        VR.stateSeq = s.seq
        VR.state = s
        applyLabel(s.label)
        pushNow(s)
        songPopup(s)
    end
    if VR.engineDown() and not VR.downShown and VR.bridge() then
        VR.downShown = true   -- instead of "Loading..." forever, say what's wrong
        pushView({ kind = "info", message = "The SHARDS music engine isn't running. Open the CET overlay (~) for details." })
    end
    local v = (not VR.downShown) and readJsonNew("view.json", VR.viewSeq) or nil
    if v and v.seq ~= VR.viewSeq and not VR.downShown then
        VR.viewSeq = v.seq
        VR.view = v
        pushView(v)
    end
    -- New game session: the SHARDS bridge starts empty, so give it what we already know.
    local b = VR.bridge()
    if b then
        pcall(function() b.unlockOff = not VR.cfg.unlock end)
        local ok, fresh = pcall(function() return b.nowSeq == 0 end)
        if ok and fresh then
            pcall(function() b:SetVolume(math.floor(VR.cfg.volume * 100 + 0.5)) end)
            if VR.state then VR.artKey = nil; pushNow(VR.state); pushView(VR.view) end
        end
    end
end)

return VR
