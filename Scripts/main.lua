-- MecchaGunfight v3: camouflage gunfight for private lobbies (everyone installs the pack).
--   Match (Play -> map -> Start Game) or host F7 in the lobby:
--     HIDE   - everybody in their normal body (picked size), nobody sees anybody, paint yourself (F)
--     FIGHT  - every body becomes a gun body (Hunter) in place, first person; the paint goes along
--              (the old body stays hidden and lends its paint textures); F is locked
--     END    - the last one standing wins (time up: most kills)
--   Hits splash the shooter's paint colour: hit 1 splats, hit 2 kills and paints the whole body; the dead
--   are out for the round and watch the others (the game's spectator).
--   E = random pose 1 s (dodge, camera behind, no shooting), then 0.5 s lock.
--   Hold R (hiding) = pose wheel, held into the fight until the first shot.
--   Host F9 = add 2 bots (practice targets).
-- Phases reach every machine through a Hunter's SpawnShotEffect(Client) multicast with a magic
-- Seed; the carrier is made always-relevant first (a hidden temporary one when nobody holds a gun).

local GF = rawget(_G, "GF") or {}
_G.GF = GF

local DEFAULTS = {
    enabled = false,     -- host: damage on/off (driven by the phase)
    maxHp = 100,
    damage = 50,         -- 2 hits to die
    outSec = 3,           -- dead: this long on the ground, then watching the others (no respawn)
    bloodScale = 1.0,
    poseSec = 1.0,
    poseLockSec = 0.5,
    forceTps = false,    -- first person (the game's paint mode still shows your body)
    hideSec = 30,
    fightSec = 300,
    endSec = 10,
}
GF.cfg = GF.cfg or {}
for k, v in pairs(DEFAULTS) do if GF.cfg[k] == nil then GF.cfg[k] = v end end
GF.cfg.damage = DEFAULTS.damage
GF.cfg.enabled = false
GF.hp = GF.hp or {}
GF.dead = GF.dead or {}
GF.armFail = GF.armFail or {}      -- [controller address] = no new gun body before this time (possess failed)
GF.corpses = GF.corpses or {}      -- bodies shot dead this round (host), cleared when it is over
GF.hits = GF.hits or {}
GF.hooks = GF.hooks or {}
GF.kills = GF.kills or {}       -- every machine: [player name] = kills this round
GF.phase = GF.phase or 0        -- 0 idle, 1 hide, 2 fight, 3 end
GF.phaseEnd = GF.phaseEnd or 0  -- os.time() when the phase ends
GF.bots = GF.bots or {}
-- mod mode: the host picks "Gunfight" as Game Mode on the PLAY board. Clients turn on when any round message
-- arrives and off on the host's "mod off" message, so a normal game is left completely alone.
if GF.modeOn == nil then GF.modeOn = false end

local IDLE, HIDE, FIGHT, ENDP, MODEOFF = 0, 1, 2, 3, 4
local MAGIC = 917000000
local HITBASE = 930000000     -- + n hits * 1e6 + shooter key * 1000 + victim key (the game's seeds are 0-9999)
local WINBASE = 940000000     -- + kind * 1e6 + kills * 1000 + winner key (kind 1 last alive, 2 kills, 3 team, 4 draw)
local BOMBBASE = 950000000    -- Paint Bomb: + what * 1e6 + tenths of a second left * 1000 + holder key (1 holds, 2 went off, 3 next one soon)
local TEAMBASE = 960000000    -- Color War: + team * 1e6 + painted over now (0/1) * 1000 + player key
local COUNTBASE = 970000000   -- Color War: + red * 1000 + blue
-- the mod's modes (board entries 5, 6, 7). The phase message carries it, so every machine knows.
local KIND_GUN, KIND_BOMB, KIND_TEAM = 0, 1, 2
local KIND_NAMES = {[0] = "GUNFIGHT", [1] = "PAINT BOMB", [2] = "COLOR WAR"}
if GF.kind == nil then GF.kind = KIND_GUN end
local TEAM_COLORS = {{R = 1.00, G = 0.05, B = 0.05}, {R = 0.05, G = 0.35, B = 1.00}}
local TEAM_NAMES = {"RED", "BLUE"}
local BOMB_COLOR = {R = 1.00, G = 0.45, B = 0.00}

local function log(s)
    print("[Gunfight] " .. s .. "\n")
    if GF.labLog then
        local f = io.open(GF.labLog, "a"); if f then f:write(os.date("%H:%M:%S ") .. s .. "\n"); f:close() end
    end
end
GF.log = log

local HUNTER = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C"
local HUNTER_SHORT = "BP_FirstPersonCharacter_cLeon_Character_Hunter_C"
local CLEON_CHAR = "BP_FirstPersonCharacter_cLeon_Character_C"
local GAMESTATE = "/Game/BluePrints/cLeon/BP_GameState_cLeon.BP_GameState_cLeon_C"
local PAINT_COMP = "/Script/PenguinHotel.RuntimePaintableComponent"
local ANIM = "/Game/3Dmodel/cLeon/charactor/paintman/makeanimation/Animation/"

-- delayed call, run on the game thread (same pattern as v1, which was tested in play)
local function later(ms, fn) ExecuteWithDelay(ms, function() ExecuteInGameThread(fn) end) end

-- files next to this mod: Mods/MecchaGunfight/
GF.dir = GF.dir or (debug.getinfo(1, "S").source:gsub("^@", ""):gsub("[\\/]Scripts[\\/][^\\/]*$", "") .. "/")
-- test switches: words in gf_flags.txt (notick, nohud, nohooks, nokeys)
GF.flags = {}
pcall(function()
    local f = io.open(GF.dir .. "gf_flags.txt", "r")
    if f then for w in f:read("a"):gmatch("%a+") do GF.flags[w] = true end; f:close() end
end)
GF.debug = GF.flags.debug or false
-- the version this code is (read at load, before the updater may write a newer number)
GF.version = GF.version or 0
pcall(function()
    local f = io.open(GF.dir .. "version.txt", "r")
    if f then GF.version = tonumber((f:read("a") or ""):match("%d+")) or 0; f:close() end
end)
-- the host's board choice is remembered in mode.txt; a fresh install starts OFF (normal game)
local function savedMode()
    local on, kind = false, KIND_GUN
    pcall(function()
        local f = io.open(GF.dir .. "mode.txt", "r")
        if f then
            local w = (f:read("a") or ""):match("%a+") or ""; f:close()
            if w == "on" then on = true elseif w == "bomb" then on, kind = true, KIND_BOMB elseif w == "team" then on, kind = true, KIND_TEAM end
        end
    end)
    return on, kind
end
local function saveMode(on, kind)
    local w = (not on and "off") or (kind == KIND_BOMB and "bomb") or (kind == KIND_TEAM and "team") or "on"
    pcall(function() local f = io.open(GF.dir .. "mode.txt", "w"); if f then f:write(w); f:close() end end)
end

local function valid(o) return o ~= nil and o.IsValid ~= nil and o:IsValid() end
local function addr(o) return o:GetAddress() end
-- any hunter body: our gun body and the game's own hunters (Hunter_Cube, Hunter_Default, ... are subclasses)
local HUNTER_PREFIX = "BP_FirstPersonCharacter_cLeon_Character_Hunter"
local function isHunterName(n) return n:sub(1, #HUNTER_PREFIX) == HUNTER_PREFIX end
local function isHunter(o) return valid(o) and isHunterName(o:GetClass():GetFName():ToString()) end
-- only the gun body this mod spawns
local function isGunBody(o) return valid(o) and o:GetClass():GetFName():ToString() == HUNTER_SHORT end
-- wall clock in ms (os.time() only counts whole seconds)
local function msNow() return math.floor(os.clock() * 1000) end

local function isServer(actor)
    local ok, r = pcall(function() return actor:HasAuthority() end)
    return ok and r
end

local function hunterClass()
    local cls = StaticFindObject(HUNTER)
    if not valid(cls) then pcall(function() LoadAsset(HUNTER:gsub("_C$", "")) end); cls = StaticFindObject(HUNTER) end
    return cls
end

local function localPC()
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local ok, r = pcall(function() return pc:IsLocalController() end)
        if ok and r then return pc end
    end
end

local function gameMode() local gm = FindFirstOf("BP_GameMode_cLeon_C"); return valid(gm) and gm or nil end
local function gameState() local gs = FindFirstOf("BP_GameState_cLeon_C"); return valid(gs) and gs or nil end
local function nameOf(ps)
    local n = "?"
    if not valid(ps) then return n end
    pcall(function() n = ps:GetPlayerName():ToString() end)
    return n
end
-- a short number for a player, the same on every machine (0 = nobody: a bot)
local function keyOf(ps)
    local k = 0
    if valid(ps) then pcall(function() k = (ps:GetPlayerId() % 999) + 1 end) end
    return k
end
local function psByKey(key)
    if not key or key <= 0 then return nil end
    local found
    pcall(function()
        gameState().PlayerArray:ForEach(function(_, e)
            local ok, ps = pcall(function() return e:get() end)
            if not found and ok and valid(ps) and keyOf(ps) == key then found = ps end
        end)
    end)
    return found
end
local function keyOfName(name)
    local key = 0
    pcall(function()
        gameState().PlayerArray:ForEach(function(_, e)
            local ok, ps = pcall(function() return e:get() end)
            if key == 0 and ok and valid(ps) and nameOf(ps) == name then key = keyOf(ps) end
        end)
    end)
    return key
end

local function rng(seed)
    local s = (math.floor(seed) % 2147483647); if s <= 0 then s = s + 2147483646 end
    return function() s = (s * 48271) % 2147483647; return s / 2147483647 end
end

-- ---------- blood ----------
local bloodSys, NFL
local function spawnBlood(worldCtx, loc)
    if not valid(bloodSys) then
        pcall(function() LoadAsset("/Game/VFX/BattleEffects/PurpleBlood/N_Blood.N_Blood") end)
        bloodSys = StaticFindObject("/Game/VFX/BattleEffects/PurpleBlood/N_Blood.N_Blood")
    end
    if not valid(bloodSys) then return end
    NFL = NFL or StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary")
    local s = GF.cfg.bloodScale
    pcall(function()
        NFL:SpawnSystemAtLocation(worldCtx, bloodSys, loc, {Pitch = 0, Yaw = 0, Roll = 0}, {X = s, Y = s, Z = s}, true, true, 0, true)
    end)
end

-- ---------- paint ----------
local PALETTE = {
    {R = 1.00, G = 0.05, B = 0.05}, {R = 0.05, G = 0.35, B = 1.00}, {R = 1.00, G = 0.85, B = 0.00},
    {R = 0.10, G = 0.90, B = 0.20}, {R = 1.00, G = 0.20, B = 0.70}, {R = 1.00, G = 0.45, B = 0.00},
    {R = 0.55, G = 0.15, B = 1.00}, {R = 0.00, G = 0.90, B = 0.90},
}
local function channel(c) return {AlbedoColor = {R = c.R, G = c.G, B = c.B, A = 1.0}, Metallic = 0.0, Roughness = 0.5, Height = 0.0, EmissiveColor = 0.0, ApplyMode = 0} end
local function colorOf(shooter)
    local id = 0
    pcall(function() local ps = shooter.PlayerState; if valid(ps) then id = ps:GetPlayerId() end end)
    if id == 0 and valid(shooter) then id = addr(shooter) // 64 end
    return channel(PALETTE[(id % #PALETTE) + 1])
end
local function colorOfPS(ps)
    local id = 0
    if valid(ps) then pcall(function() id = ps:GetPlayerId() end) end
    return channel(PALETTE[(id % #PALETTE) + 1])
end

local paintCls
local function ownPaintComp(ch)
    paintCls = valid(paintCls) and paintCls or StaticFindObject(PAINT_COMP)
    local c = ch:GetComponentByClass(paintCls)
    if valid(c) then return c end
end
-- a gun body shows the paint textures of the hidden body it came from (GF.linked): hits paint there
GF.linked = GF.linked or {}     -- [gun body address] = {husk = old body, ha = its address}
local function paintComp(ch)
    local l = GF.linked[addr(ch)]
    if l and valid(l.husk) then
        local c = ownPaintComp(l.husk)
        if c then return c end
    end
    return ownPaintComp(ch)
end

local function paintAll(victim, cd)
    local comp = paintComp(victim); if not comp then return end
    pcall(function()
        comp:SetBrushOpacity(1.0); comp:SetBrushHardness(0.8); comp:SetBrushRadius(0.08)
        for u = 0.05, 0.96, 0.1 do for v = 0.05, 0.96, 0.1 do comp:PaintAtUV({X = u, Y = v}, cd, 0) end end
    end)
end

local function paintStage(victim, shooter, stage, seed, cd)
    cd = cd or colorOf(shooter)
    if stage >= 3 then return paintAll(victim, cd) end
    local comp = paintComp(victim); if not comp then return end
    pcall(function()
        comp:SetBrushOpacity(1.0); comp:SetBrushHardness(0.8); comp:SetBrushRadius(0.07)
        local r = rng(seed + stage * 7919)
        for _ = 1, 14 do comp:PaintAtUV({X = r(), Y = r()}, cd, 0) end
    end)
end

-- ---------- hit test (mesh trace: poses really dodge) ----------
local function sub(a, b) return {X = a.X - b.X, Y = a.Y - b.Y, Z = a.Z - b.Z} end

local function muzzleOf(shooter)
    local ok, loc = pcall(function() return shooter.SpringArm:K2_GetComponentLocation() end)
    if ok and loc then return {X = loc.X, Y = loc.Y, Z = loc.Z} end
    local p = shooter:K2_GetActorLocation()
    return {X = p.X, Y = p.Y, Z = p.Z + 60}
end

local function allChars()
    local out, seen = {}, {}
    for _, cn in ipairs({CLEON_CHAR, HUNTER_SHORT}) do
        for _, c in ipairs(FindAllOf(cn) or {}) do
            if valid(c) and not seen[addr(c)] then seen[addr(c)] = true; out[#out + 1] = c end
        end
    end
    return out
end

-- Only gun bodies still in the fight: never the hidden old body behind one (it stays where the
-- fight began and could take the hit), the anchor or the dead. shift(c) moves the ray for body c.
GF.track = GF.track or {}          -- host: [gun body address] = {l, t, v} (velocity from the last ticks)
local function traceBodies(shooter, m, e, shift)
    local best, bestD, bestP
    local me = valid(shooter) and addr(shooter)
    for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
        local a = valid(c) and addr(c)
        local hidden = false
        if a then pcall(function() hidden = c.bHidden == true end) end
        -- (hidden: a destroyed anchor stays listed until the engine clears it, and is no longer a relay)
        if a and a ~= me and not hidden and not GF.dead[a] and not GF.relays[a] then
            local o = shift and shift(c) or nil
            if not shift or o then
                local m2, e2 = m, e
                if o then m2 = {X = m.X + o.X, Y = m.Y + o.Y, Z = m.Z + o.Z}; e2 = {X = e.X + o.X, Y = e.Y + o.Y, Z = e.Z + o.Z} end
                local mesh; pcall(function() mesh = c.Mesh end)
                if valid(mesh) then
                    local hl, hn, bn, oh = {}, {}, {}, {}
                    local ok, hit = pcall(function() return mesh:K2_LineTraceComponent(m2, e2, true, false, false, hl, hn, bn, oh) end)
                    if ok and hit and hl.X then
                        local v = sub(hl, m2)
                        local dist = v.X * v.X + v.Y * v.Y + v.Z * v.Z
                        if not bestD or dist < bestD then best, bestD, bestP = c, dist, {X = hl.X, Y = hl.Y, Z = hl.Z} end
                    end
                end
            end
        end
    end
    return best, bestP
end
-- how far behind the shooter saw the others: its ping plus the smoothing of other players' moves
local function lagOf(shooter)
    local ms = 0
    pcall(function() local ps = shooter.PlayerState; if valid(ps) then ms = ps:GetPingInMilliseconds() end end)
    return math.min(0.35, (tonumber(ms) or 0) / 1000 + 0.1)
end
local function findVictim(shooter, ep, lagged)
    local m = muzzleOf(shooter)
    local d = sub(ep, m)
    local e = {X = ep.X + d.X * 0.1, Y = ep.Y + d.Y * 0.1, Z = ep.Z + d.Z * 0.1}
    local best, bp = traceBodies(shooter, m, e, nil)
    if best or not lagged then return best, bp end
    -- host only: a running target the shooter clearly hit is a little further on here. Try the ray
    -- where the body was (shift the ray by velocity x lag), full and half: a pose still dodges.
    local dt = lagOf(shooter)
    for _, f in ipairs({1, 0.5}) do
        best, bp = traceBodies(shooter, m, e, function(c)
            local tr = GF.track[addr(c)]
            local v = tr and tr.v
            if not v then return nil end
            return {X = v.X * dt * f, Y = v.Y * dt * f, Z = v.Z * dt * f}
        end)
        if best then
            if GF.debug then log("hit on the lag check x" .. f) end
            return best, bp
        end
    end
    return nil
end

-- old bodies kept hidden behind a gun body (no player) and temporary message carriers are not players
GF.relays = GF.relays or {}
local function hasPS(c) local ps; pcall(function() ps = c.PlayerState end); return valid(ps) end
-- the game's spectator (a found hider in the normal game; here: a player shot dead, out for the round)
local SPECTATOR = "BP_SpectatePawn_cLeon_C"
local function isSpectator(p) return valid(p) and p:GetClass():GetFName():ToString() == SPECTATOR end
-- a gun body still in the fight, as every machine sees it (the ragdoll multicast clears IsLiveSelf;
-- the anchor is hidden)
local function liveGunBody(c)
    if not (valid(c) and c:GetClass():GetFName():ToString() == "BP_FirstPersonCharacter_cLeon_Character_Hunter_C") then return false end
    local live, hidden = true, false
    pcall(function() live = c.IsLiveSelf ~= false end)
    pcall(function() hidden = c.bHidden == true end)
    -- a friend's machine does not know the host's anchor (a hidden gun body without a player): players only
    return live and not hidden and not GF.dead[addr(c)] and not (GF.relays or {})[addr(c)] and (GF.amServer or hasPS(c))
end
local function isHusk(c) return not isHunter(c) and not hasPS(c) end
-- every body that belongs to a player or a bot
function GF.players()
    local out = {}
    for _, c in ipairs(allChars()) do
        if not GF.relays[addr(c)] and not isHusk(c) then out[#out + 1] = c end
    end
    return out
end

-- ---------- size ----------
-- A gun body is exactly as big as the body its player was hiding in. The game's bodies (measured):
-- {mesh scale, capsule half height, capsule radius}; the mesh sits at minus the half height (feet on
-- the floor). Lobby round = the lobby body; match = the size picked on the board.
local SHAPES = {["0point5"] = {0.30, 19.5, 2.6}, ["1point0"] = {0.60, 39.0, 5.1}, ["1point4"] = {0.84, 54.6, 7.0}, ["1point7"] = {1.05, 66.3, 10.0}}
local LOBBY_SHAPE = {1.10, 75.0, 25.0}
local function sizeKey(ps)
    local key
    pcall(function()
        local cls = ps.CurrentBodyClass
        if not valid(cls) then return end
        local n = cls:GetFName():ToString()
        for k in pairs(SHAPES) do if n:find(k, 1, true) then key = k end end
    end)
    return key
end
-- the shape of any body as it is now
local function shapeOfBody(b)
    local s
    pcall(function()
        local root, mesh = b.RootComponent, b.Mesh
        if valid(root) and valid(mesh) then
            s = {mesh.RelativeScale3D.X, root:GetUnscaledCapsuleHalfHeight(), root:GetUnscaledCapsuleRadius()}
        end
    end)
    if s and (s[1] <= 0.05 or s[2] <= 1) then s = nil end
    return s
end
GF.shapes = GF.shapes or {}       -- [gun body address] = the shape it must have
local function shapeOf(ch)
    local a = addr(ch)
    if GF.shapes[a] then return GF.shapes[a] end
    local l = (GF.linked or {})[a]            -- every machine: the hidden old body tells the size exactly
    if l and valid(l.husk) then
        local s = shapeOfBody(l.husk)
        if s then GF.shapes[a] = s; return s end
    end
    if not GF.matchClock then return LOBBY_SHAPE end
    local ps; pcall(function() ps = ch.PlayerState end)
    local k = valid(ps) and sizeKey(ps)
    return k and SHAPES[k] or SHAPES["1point0"]
end
local MoverCls
local function moverOf(ch)
    local m; pcall(function() m = ch:GetMoverComponent() end)
    if valid(m) then return m end
    MoverCls = valid(MoverCls) and MoverCls or StaticFindObject("/Script/Mover.MoverComponent")
    pcall(function() m = ch:GetComponentByClass(MoverCls) end)
    return valid(m) and m or nil
end
-- every machine, every tick: the gun body's mesh is drawn as big as the hiding body was. Only the
-- mesh: its pivot is at the feet, so it stays on the floor, the camera (on the mesh) comes down with
-- it, and hits are traced against the mesh. The capsule is left alone: the game puts it back to
-- its own size for seconds after a possess, and every resize pushed the body up into the air.
local function applySize(ch)
    if not isGunBody(ch) then return end
    local ms = shapeOf(ch)[1]
    pcall(function() if math.abs(ch:GetActorScale3D().X - 1) > 0.01 then ch:SetActorScale3D({X = 1, Y = 1, Z = 1}) end end)
    local mesh = ch.Mesh
    if not valid(mesh) then return end
    local cur = 0; pcall(function() cur = mesh.RelativeScale3D.X end)
    if math.abs(cur - ms) > 0.01 then
        pcall(function() mesh:SetRelativeScale3D({X = ms, Y = ms, Z = ms}) end)
        -- the mover re-applies the visual mesh transform it saw last: show it the new one
        pcall(function() moverOf(ch):SetPrimaryVisualComponent(mesh) end)
        GF.sizeFixes = (GF.sizeFixes or 0) + 1
    end
end

-- ---------- spawns (server) ----------
local function livingPawns(except)
    local out = {}
    for _, h in ipairs(GF.players()) do
        if valid(h) and not GF.dead[addr(h)] and (not except or addr(h) ~= except) then
            local ok, l = pcall(function() return h:K2_GetActorLocation() end)
            if ok and l then out[#out + 1] = l end
        end
    end
    return out
end
-- spawn candidates: lobby = PlayerStarts; on a match map = that map's teleport points + spots
-- players actually stood on this round ("crumbs", recorded by the host every 3 s)
GF.crumbs = GF.crumbs or {}
local function d2(a, b) local x, y = a.X - b.X, a.Y - b.Y; return x * x + y * y end
local function locOf(o) local ok, l = pcall(function() return o:K2_GetActorLocation() end); if ok and l then return {X = l.X, Y = l.Y, Z = l.Z} end end
local function nearOrigin(l) return math.abs(l.X) < 300 and math.abs(l.Y) < 300 end

local function pointsCache()
    local c = GF.ptCache
    if c and c.w == GF.worldAddr and msNow() < c.exp then return c end
    c = {w = GF.worldAddr, exp = msNow() + 2000, starts = {}, tps = {}}
    for _, s in ipairs(FindAllOf("PlayerStart") or {}) do local l = locOf(s); if l then c.starts[#c.starts + 1] = l end end
    for _, t in ipairs(FindAllOf("BP_TeleportPoints_C") or {}) do local l = locOf(t); if l then c.tps[#c.tps + 1] = {l = l, a = t} end end
    GF.ptCache = c
    return c
end

local function hostCenter()
    local pc = localPC(); local me = pc and pc.Pawn
    return valid(me) and locOf(me) or nil
end

function GF.InLobby(c)
    c = c or hostCenter(); if not c then return true end
    local pts = pointsCache()
    local ps, tp = 1e18, 1e18
    for _, l in ipairs(pts.starts) do ps = math.min(ps, d2(l, c)) end
    for _, t in ipairs(pts.tps) do tp = math.min(tp, d2(t.l, c)) end
    return ps <= tp
end

-- where the match is played: the first player who is not standing in the lobby
local function mapCenter()
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local l = valid(pc.Pawn) and locOf(pc.Pawn)
        if l and not GF.InLobby(l) then return l end
    end
    return nil
end

local function candidates()
    local out = {}
    local c = GF.matchRound and mapCenter() or hostCenter()
    local pts = pointsCache()
    if not c or GF.InLobby(c) then
        for _, l in ipairs(pts.starts) do out[#out + 1] = {X = l.X, Y = l.Y, Z = l.Z} end
        return out
    end
    local nearest, nd = nil, 1e18
    for _, tp in ipairs(pts.tps) do if d2(tp.l, c) < nd then nearest, nd = tp.l, d2(tp.l, c) end end
    local minZ
    for _, tp in ipairs(pts.tps) do
        local l, t = tp.l, tp.a
        if nearest and d2(l, nearest) < 2500 * 2500 and valid(t) then
            pcall(function()
                local n = #t.SpawnTransforms
                for i = 1, n, 9 do
                    local tl = t.SpawnTransforms[i].Translation
                    out[#out + 1] = {X = tl.X, Y = tl.Y, Z = tl.Z}
                    minZ = math.min(minZ or tl.Z, tl.Z)
                end
            end)
        end
    end
    -- crumbs: never a body that was falling under the map (they are the furthest from everybody)
    for _, cr in ipairs(GF.crumbs) do
        if not nearOrigin(cr) and (not minZ or cr.Z > minZ - 1000) then out[#out + 1] = cr end
    end
    return out
end

local function recordCrumbs()
    for _, h in ipairs(GF.players()) do
        if valid(h) and not GF.dead[addr(h)] and not GF.botSet[addr(h)] then
            local l = locOf(h)
            if l and not nearOrigin(l) then
                local fresh = true
                for _, cr in ipairs(GF.crumbs) do if d2(cr, l) < 500 * 500 and math.abs(cr.Z - l.Z) < 150 then fresh = false; break end end
                if fresh and #GF.crumbs < 300 then GF.crumbs[#GF.crumbs + 1] = l end
            end
        end
    end
end

-- returns {X,Y,Z,yaw} furthest from everybody (ties broken randomly)
local function pickSpawn(taken, exceptAddr)
    local cands = candidates()
    if #cands == 0 then return nil end
    local others = livingPawns(exceptAddr)
    for _, t in ipairs(taken or {}) do others[#others + 1] = t end
    local best, bestScore
    for _, p in ipairs(cands) do
        local minD = 1e12
        for _, o in ipairs(others) do
            local v = sub(p, o); minD = math.min(minD, v.X * v.X + v.Y * v.Y + v.Z * v.Z)
        end
        local score = minD + math.random() * 1000
        if not bestScore or score > bestScore then best, bestScore = p, score end
    end
    return {X = best.X, Y = best.Y, Z = best.Z, yaw = math.random() * 360}
end

-- start = a spawn point: drop in from a little above it. Otherwise take the old body's place: the
-- gun body (capsule half height 90) stands on the floor the old body stood on.
local function spawnHunterAt(world, start, fallbackLoc, fallbackRot, shape)
    local loc, rot, z
    if start then loc, rot, z = start, {Yaw = start.yaw or 0}, start.Z + 60
    else      -- same feet height as the old body: its centre was its half height above the floor
        loc, rot = fallbackLoc, fallbackRot
        z = fallbackLoc.Z - ((shape and shape[2]) or 90) + 92
    end
    local h = world:SpawnActor(hunterClass(), {X = loc.X, Y = loc.Y, Z = z}, {Pitch = 0, Yaw = rot.Yaw, Roll = 0})
    if valid(h) then
        GF.hp[addr(h)] = GF.cfg.maxHp
        GF.dead[addr(h)] = nil
        if shape then GF.shapes[addr(h)] = shape end
        applySize(h)
    end
    return h
end

-- A body the host put somewhere must stay there. Seen with a friend (11:38): right after the possess the
-- host had the respawned body at 0,0,0, it fell for 6 s until the game put it back on the map.
-- Check a few times and log it; redo (a fresh body at the same place) once. Moving it is no use: the
-- Mover puts a body back where its own state says (measured: K2_SetActorLocation reverted at once).
-- The game's own order is followed too (old body away, spawn, possess, FlushNetDormancy: the game's
-- bodies are dormant and replicate only when flushed).
local function watchBody(nb, want, who, redo)
    if not want then return end
    local done = false
    for _, ms in ipairs({300, 1000, 2000, 3500}) do
        later(ms, function()
            if done then return end
            pcall(function()
                if not valid(nb) or GF.dead[addr(nb)] then done = true; return end
                local l = locOf(nb); if not l then return end
                local dx, dy = l.X - want.X, l.Y - want.Y
                if dx * dx + dy * dy > 4000 * 4000 or l.Z < want.Z - 800 then
                    done = true
                    log(string.format("%s: body at %.0f,%.0f,%.0f, was put at %.0f,%.0f,%.0f%s", who, l.X, l.Y, l.Z, want.X, want.Y, want.Z, redo and ": again" or ""))
                    if redo then redo() end
                end
            end)
        end)
    end
end
GF.watchBody = watchBody

-- ---------- hide phase: no gun, no shooting, third person; fight: first person with the gun ----------
GF.gunHidden = GF.gunHidden or {}     -- [pawnAddress] = {components we hid}
GF.ammoSaved = GF.ammoSaved or {}     -- [pawnAddress] = bullets before the hide phase
local MeshCompCls
local GUNWORDS = {"gun", "shot", "rifle", "weapon", "barrel", "muzzle"}
local function isGunComp(pawn, c)
    local n = c:GetFName():ToString():lower()
    if n == "mesh" or n:find("paint") then return false end
    for _, w in ipairs(GUNWORDS) do if n:find(w, 1, true) then return true end end
    if n == "localviewbody" then return true end                -- first person: the arms with the gun
    local parent; pcall(function() parent = c:GetAttachParent() end)
    if valid(parent) and parent:GetFName():ToString() == "LocalViewBody" then return true end   -- ...and the gun in them
    return valid(parent) and addr(parent) == addr(pawn.Mesh)   -- props held in the body's hands
end

-- GF.gunHidden[body address] = {name = the body's object name, set = {[component name] = true}}.
-- Only names are kept, never the components: a component wrapper kept past its body's end points at
-- freed memory, and GetFName on it crashed the game (v16 test, FName lookup on a garbage index).
-- The body's name guards against a new body at a reused address.
local function isFirstPerson(c)
    local n = c:GetFName():ToString()
    if n == "LocalViewBody" then return true end
    local p = c:GetAttachParent()
    return valid(p) and p:GetFName():ToString() == "LocalViewBody"
end
local function setGunVisible(pawn, on)
    if not valid(pawn) then return end
    local a = addr(pawn)
    local pname = pawn:GetFName():ToString()
    local rec = GF.gunHidden[a]
    if rec and rec.name ~= pname then rec = nil; GF.gunHidden[a] = nil end
    MeshCompCls = valid(MeshCompCls) and MeshCompCls or StaticFindObject("/Script/Engine.MeshComponent")
    if on then
        if not rec then return end
        -- only the parts of the view the camera is in: the first-person arms with their gun while the
        -- camera is first person (the game hides them in third person). My own body in first person
        -- also keeps its third-person gun (Gun1, on the body's hands) hidden: the game hides it there,
        -- and showing it gave two guns on screen (v17: the Paint Bomb came to me in first person).
        -- Other bodies are seen from outside: their third-person gun shows whatever their view.
        -- Skipped parts stay listed; the tick shows them once the view fits.
        local fps = true
        pcall(function() fps = pawn.CurrentViewMode:ToString() == "FPS" end)
        local mine = false
        pcall(function() local me = localPC(); me = me and me.Pawn; mine = valid(me) and addr(me) == a end)
        local keep = {}
        pcall(function()
            for _, c in ipairs(pawn:K2_GetComponentsByClass(MeshCompCls)) do
                c = c:get()
                local n = valid(c) and c:GetFName():ToString()
                if n and rec.set[n] then
                    local fp = isFirstPerson(c)
                    local fits = (fp and fps) or (not fp and not (fps and mine))
                    if not fits then keep[n] = true
                    elseif not c:IsVisible() then c:SetVisibility(true, false) end
                end
            end
        end)
        GF.gunHidden[a] = next(keep) and {name = pname, set = keep} or nil
        return
    end
    rec = rec or {name = pname, set = {}}
    pcall(function()
        for _, c in ipairs(pawn:K2_GetComponentsByClass(MeshCompCls)) do
            c = c:get()
            if valid(c) and c:IsVisible() and isGunComp(pawn, c) then
                c:SetVisibility(false, false)
                local n = c:GetFName():ToString()
                rec.set[n] = true
                if GF.debug then log("hid " .. n) end
            end
        end
    end)
    GF.gunHidden[a] = rec
end

local function setAmmo(pawn, canShoot)
    local a = addr(pawn)
    pcall(function()
        if not canShoot then
            local cur = pawn.CurrentBullet
            if cur ~= 0 then GF.ammoSaved[a] = cur; pawn.CurrentBullet = 0 end
        elseif GF.ammoSaved[a] ~= nil then
            pawn.CurrentBullet = GF.ammoSaved[a]; GF.ammoSaved[a] = nil
        end
    end)
end

local function setView(pawn, mode)
    pcall(function()
        if pawn.CurrentViewMode:ToString() ~= mode then pawn:ChangeViewMode(FName(mode), false) end
    end)
end

-- ---------- phases ----------
local function now() return os.time() end

local function setPhaseLocal(p, secs, kind)
    if kind and p ~= MODEOFF then GF.kind = kind end
    if p == MODEOFF then GF.modeOn = false; p = IDLE else GF.modeOn = true end
    GF.phase = p
    GF.phaseEnd = now() + (secs or 0)
    if p == HIDE then
        GF.kills = {}; GF.hits = {}; GF.shapes = {}    -- addresses get reused by new bodies
        GF.teams = {}; GF.teamCount = nil; GF.teamMarked = {}; GF.teamFlash = nil
        GF.bombState = 0; GF.bombKey = 0; GF.boom = nil
    end
    if p == FIGHT then GF.fightAt = msNow() end
    GF.matchClock = false
    pcall(function() GF.matchClock = p ~= IDLE and gameState().MainGamePhase ~= 0 end)
    local pc = localPC(); local me = pc and pc.Pawn
    if isHunter(me) then
        if p == HIDE then setView(me, "TPS")
        elseif p == FIGHT then
            if GF.kind ~= KIND_BOMB then setGunVisible(me, true); setAmmo(me, true) end   -- bomb: only its holder
            setView(me, "FPS")
        end
    end
    GF.viewUntil = msNow() + 1500; GF.posing = nil
    if p ~= FIGHT then GF.dance = nil end
    if p == ENDP then
        -- the last one standing wins; time up with several left: most kills. Every machine works it out
        -- (a fallback); the host's answer follows right behind and is what shows (GF.winSeed).
        local lastPS, n = nil, 0
        for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
            if liveGunBody(c) then
                n = n + 1
                local ps; pcall(function() ps = c.PlayerState end)
                lastPS = valid(ps) and ps or nil
            end
        end
        local kind, kills, key = 0, 0, 0
        if GF.kind == KIND_TEAM then
            -- Color War: the colour with more players (all of them, or most when the time ran out)
            local c = (GF.amServer and GF.teamCounts and GF.teamCounts()) or GF.teamCount or {0, 0}
            if c[1] ~= c[2] then
                local t = c[1] > c[2] and 1 or 2
                GF.winner = TEAM_NAMES[t] .. " TEAM  " .. c[t] .. " PLAYERS"
                kind, kills, key = 3, math.min(c[t], 999), t
            else
                GF.winner = "DRAW  " .. c[1] .. " - " .. c[2]
                kind, kills = 4, math.min(c[1], 999)
            end
        elseif n == 1 then
            GF.winner = (lastPS and nameOf(lastPS) or "BOT") .. "  LAST ALIVE"
            kind, key = 1, keyOf(lastPS)
        else
            local best, bestN = nil, -1
            for nm, k in pairs(GF.kills) do if k > bestN then best, bestN = nm, k end end
            GF.winner = best and (best .. "  " .. bestN .. " KILLS") or "NO KILLS"
            if best then kind, kills, key = 2, math.min(bestN, 999), keyOfName(best) end
        end
        GF.winSeed = WINBASE + kind * 1000000 + kills * 1000 + key
        log("round over, winner " .. GF.winner)
    end
    if GF.debug then log("phase " .. p .. " for " .. tostring(secs)) end
end

-- host: tell every machine (multicast with a magic seed; also runs locally).
-- A multicast only reaches machines that already have the actor, so the carrier is made
-- always-relevant and used 1.5 s later; with no gun body anywhere a hidden one is spawned under the host.
GF.loud = GF.loud or {}        -- [address] = time it was made always-relevant
local function sendPhase(carrier, p, secs)
    local m = muzzleOf(carrier)
    GF.winSeed = nil
    local ok, e = pcall(function()
        carrier["SpawnShotEffect(Client)"](carrier, m, false, {Pitch = 0, Yaw = 0, Roll = 0}, MAGIC + p * 100000 + (GF.kind or 0) * 10000 + math.min(secs, 9999))
    end)
    if not ok then log("broadcast failed " .. tostring(e)); setPhaseLocal(p, secs) end
    -- the round is over: the host's winner to everybody (a friend may have missed the last kill)
    if ok and p == ENDP and GF.winSeed then
        local w = GF.winSeed
        pcall(function() carrier["SpawnShotEffect(Client)"](carrier, m, false, {Pitch = 0, Yaw = 0, Roll = 0}, w) end)
    end
end
local function makeLoud(h)
    pcall(function() h.bAlwaysRelevant = true end)
    GF.loud[addr(h)] = now()
end
local function isLoud(h)
    local t = GF.loud[addr(h)]
    local ok, on = pcall(function() return h.bAlwaysRelevant end)
    return t and ok and on and now() - t >= 2
end
-- The anchor: a hidden gun body far under the host, frozen, always relevant, for the whole round.
-- It carries the phase messages, and it keeps the game's own end check quiet (the game ends a match
-- when no gun body exists or every gun body has 0 bullets: a skip vote or a leaver would end it).
local function spawnAnchor()
    local pc = localPC(); if not valid(pc) then return nil end
    local me = pc.Pawn
    local l = valid(me) and locOf(me) or nil
    local home
    if l then home = {X = l.X, Y = l.Y, Z = l.Z - 6000} elseif GF.anchorHome then home = GF.anchorHome else return nil end
    local a
    pcall(function() a = pc:GetWorld():SpawnActor(hunterClass(), {X = home.X, Y = home.Y, Z = home.Z}, {Pitch = 0, Yaw = 0, Roll = 0}) end)
    if not valid(a) then log("anchor spawn failed") return nil end
    GF.relays[addr(a)] = true
    pcall(function() a:SetActorHiddenInGame(true); a:SetActorEnableCollision(false); a.CustomTimeDilation = 0 end)
    pcall(function() a.CurrentBullet = 99 end)
    makeLoud(a)
    return a, home
end
local function ensureAnchor()
    if valid(GF.anchor) then return GF.anchor end
    local a, home = spawnAnchor()
    if a then GF.anchor = a; GF.anchorHome = home end
    return a
end
GF.ensureAnchor = ensureAnchor
-- it keeps falling (a Mover body ignores both the frozen time and a move): a new one takes over once
-- the old one is far down, after the new one is known to every machine (no message lost meanwhile)
local function renewAnchor()
    if not (valid(GF.anchor) and GF.anchorHome) then return end
    local z = locOf(GF.anchor)
    if z and z.Z < GF.anchorHome.Z - 30000 and not valid(GF.nextAnchor) then
        local a, home = spawnAnchor()
        if a then GF.nextAnchor = a; GF.nextHome = home end
    end
    if valid(GF.nextAnchor) and isLoud(GF.nextAnchor) and not GF.sending then
        local old = GF.anchor
        GF.anchor, GF.anchorHome = GF.nextAnchor, GF.nextHome
        GF.nextAnchor = nil
        GF.relays[addr(old)] = nil
        pcall(function() old:K2_DestroyActor() end)
        log("anchor renewed")
    end
end
function GF.DropAnchor()
    for _, a in ipairs({GF.anchor or false, GF.nextAnchor or false}) do
        if a and valid(a) then
            GF.relays[addr(a)] = nil
            pcall(function() a:K2_DestroyActor() end)
        end
    end
    GF.anchor = nil; GF.nextAnchor = nil
end
local function broadcastPhase(p, secs)
    local carrier = ensureAnchor()
    if not valid(carrier) then
        local pc = localPC(); local me = pc and pc.Pawn
        carrier = isHunter(me) and me or (FindAllOf(HUNTER_SHORT) or {})[1]
        if not valid(carrier) then setPhaseLocal(p, secs); return end
        if not GF.loud[addr(carrier)] then makeLoud(carrier) end
    end
    if isLoud(carrier) then sendPhase(carrier, p, secs); return end
    local token = {}
    GF.sending = {p = p, token = token}
    local c = carrier
    local r, w = GF.round, GF.worldAddr
    later(1500, function()
        if GF.sending and GF.sending.token == token then GF.sending = nil end
        if GF.round ~= r or GF.worldAddr ~= w then return end      -- another round or room by now
        if valid(c) then sendPhase(c, p, secs) else setPhaseLocal(p, secs) end
    end)
end

local function addKill(name)
    if GF.phase ~= FIGHT then return end
    GF.kills[name] = (GF.kills[name] or 0) + 1
end

-- ---------- death / respawn (server) ----------
local function kill(victim, shooter)
    local a = addr(victim)
    GF.dead[a] = true
    log("KILL " .. victim:GetFName():ToString() .. " by " .. shooter:GetFName():ToString())
    -- who to respawn: read before the ragdoll, which lets go of the controller
    local ctrl, vps0; pcall(function() ctrl = victim.Controller end)
    pcall(function() vps0 = victim.PlayerState end)
    if not valid(vps0) then pcall(function() vps0 = victim.LastMyPlayerState end) end
    if not valid(ctrl) and valid(vps0) then pcall(function() ctrl = vps0:GetOwner() end) end
    local shape = GF.shapes[a] or shapeOf(victim)
    pcall(function() victim:Ragdoll() end)
    pcall(function() victim:SpawnDeathSplash() end)
    local logged = addr(shooter) == a        -- went off by itself (a bomb nobody passed): no kill to count
    if not logged then pcall(function()
        local gs = FindFirstOf("BP_GameState_cLeon_C")
        local sps, vps = shooter.PlayerState, victim.PlayerState
        if not valid(vps) then pcall(function() vps = victim.LastMyPlayerState end) end
        if valid(gs) and valid(sps) and valid(vps) then gs:KillLog(sps, vps); logged = true end   -- kill feed + score on every machine
    end) end
    if not logged then pcall(function() addKill(hasPS(shooter) and nameOf(shooter.PlayerState) or "BOT") end) end   -- bots: counted on the host only
    -- out for the rest of the round (no respawn): a moment on the ground, then the game's own spectator
    -- watching the others (as a found hider in the normal game: click = next player). The body stays,
    -- the game hides it 4 s after the ragdoll; bodies are cleared when the round is over.
    local bt = GF.botSet[a]
    GF.corpses[#GF.corpses + 1] = victim
    if bt then
        GF.botSet[a] = nil
        for i, x in ipairs(GF.bots) do if x == bt then table.remove(GF.bots, i) break end end
        return
    end
    local who = nameOf(vps0)
    local round = GF.round
    later(GF.cfg.outSec * 1000, function()
        if GF.round ~= round or not valid(victim) or GF.phase == IDLE then return end   -- over already: the round end gives a body
        if not valid(ctrl) and valid(vps0) then pcall(function() ctrl = vps0:GetOwner() end) end
        pcall(function() if not valid(victim.LastMyPlayerState) and valid(vps0) then victim.LastMyPlayerState = vps0 end end)
        pcall(function() victim:GoToSpectate(false) end)
        local p; pcall(function() p = ctrl.Pawn end)
        if isSpectator(p) then log("out: " .. who .. " watches the others")
        else log("out: " .. who .. " - the game's spectator did not start") end
    end)
end

local function applyHit(shooter, victim)
    local a = addr(victim)
    local hp = (GF.hp[a] or GF.cfg.maxHp) - GF.cfg.damage
    GF.hp[a] = hp
    if GF.debug then log(string.format("HIT %s -> %s hp=%d", shooter:GetFName():ToString(), victim:GetFName():ToString(), hp)) end
    -- every machine (this one too) counts and paints from this message, so all screens agree
    local vps, sps; pcall(function() vps = victim.PlayerState end); pcall(function() sps = shooter.PlayerState end)
    local vk, an = keyOf(vps), GF.anchor
    if vk > 0 and valid(an) then
        local n = math.max(1, math.min(9, math.floor((GF.cfg.maxHp - hp) / GF.cfg.damage + 0.5)))
        local sd = HITBASE + n * 1000000 + keyOf(sps) * 1000 + vk
        pcall(function() an["SpawnShotEffect(Client)"](an, muzzleOf(an), false, {Pitch = 0, Yaw = 0, Roll = 0}, sd) end)
    end
    if hp <= 0 then kill(victim, shooter) end
end

-- ---------- Paint Bomb and Color War (v14) ----------
-- Same round as Gunfight (hide, fight, end); the fight differs. The host runs it and tells every
-- machine on the anchor (BOMBBASE / TEAMBASE / COUNTBASE messages, also run on the host itself).
-- used further down (one local statement); the helpers stay inside the do block below
local myKey, bombHolds, canShootNow, beep, bombTick, onBombMsg, teamOf, teamCounts, teamAssign, teamTick, onTeamMsg, onCountMsg, teamMarks, shotHit, testSelf, testPass
do
GF.bombState = GF.bombState or 0     -- every machine: 0 none, 1 somebody holds it, 3 the next one comes soon
GF.bombKey = GF.bombKey or 0         -- every machine: the holder's player key (0 = a bot)
GF.teams = GF.teams or {}            -- every machine, from the host: [player key] = 1 red / 2 blue
GF.hostTeams = GF.hostTeams or {}    -- host: the real teams [player key]
GF.botTeam = GF.botTeam or {}        -- host: [bot body address] = team
GF.teamMarked = GF.teamMarked or {}  -- every machine: [body address] = the team colour painted on it here
GF.gunVis = GF.gunVis or {}          -- every machine: [body address] = false while its gun is hidden here
GF.npHidden = GF.npHidden or {}      -- every machine: [body address] = first seen without a player (ms) / true = tag hidden

local function bodyKey(h) local ps; pcall(function() ps = h.PlayerState end); return keyOf(ps) end
function myKey() local pc = localPC(); local k = 0; if valid(pc) then pcall(function() k = keyOf(pc.PlayerState) end) end; return k end
-- a player's gun body, as this machine sees it
local function bodyOfKey(key)
    if not key or key <= 0 then return nil end
    for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
        if valid(c) and not GF.relays[addr(c)] then
            local ps; pcall(function() ps = c.PlayerState end)
            if valid(ps) and keyOf(ps) == key then return c end
        end
    end
end
-- host: a message to every machine (this one too) on the anchor, once every machine knows it
local function anchorMsg(sd)
    local an = GF.anchor
    if not (valid(an) and isLoud(an)) then return false end
    local ok = pcall(function() an["SpawnShotEffect(Client)"](an, muzzleOf(an), false, {Pitch = 0, Yaw = 0, Roll = 0}, sd) end)
    return ok
end

-- does this body hold the bomb? host: exactly; friends: by player key (a bot holding it: any bot)
function bombHolds(h)
    if GF.kind ~= KIND_BOMB or GF.phase ~= FIGHT or not valid(h) then return false end
    local b = GF.bomb
    if GF.amServer and b then return valid(b.h) and addr(b.h) == addr(h) end
    if GF.bombState ~= 1 then return false end
    local k = bodyKey(h)
    if k > 0 then return k == GF.bombKey end
    if GF.bombKey ~= 0 or GF.dead[addr(h)] then return false end
    local hidden = false
    pcall(function() hidden = h.bHidden == true end)
    return not hidden
end
-- may this gun body shoot now? (hide: nobody; Paint Bomb fight: the holder only)
function canShootNow(h)
    if GF.phase == HIDE then return false end
    if GF.kind == KIND_BOMB and GF.phase == FIGHT then return bombHolds(h) end
    return true
end

-- Paint Bomb sounds, every machine (v19, user: no clock on screen, the sound is the warning): the
-- game's short electronic beep as the bomb's clock, faster and higher as the fuse runs down; the
-- game's explosion when it goes off. Looked up by path every time (a kept object could be freed by then);
-- GameplayStatics' default object lives as long as the game.
local SND = {
    tick = "/Game/audios/cLeon/game/Science_Fiction_Sci-Fi_Electronic_Ascending_Beep_Short_57.Science_Fiction_Sci-Fi_Electronic_Ascending_Beep_Short_57",   -- user's pick of 3
    boom = "/Game/VFX/Explotion/MiniExplosion/Explosion_Large_Bright_02_Cue.Explosion_Large_Bright_02_Cue",
}
local GPS
function beep(which, vol, pitch)
    if GF.flags.nosound then return end
    local path = SND[which] or SND.tick
    local snd = StaticFindObject(path)
    if not valid(snd) then
        pcall(function() LoadAsset((path:gsub("%.[^/]*$", ""))) end)
        snd = StaticFindObject(path)
    end
    GPS = valid(GPS) and GPS or StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local pc = localPC()
    if valid(snd) and valid(GPS) and valid(pc) then
        local ok = pcall(function() GPS:PlaySound2D(pc, snd, vol or 1.0, pitch or 1.0, 0.0, nil, nil, true) end)
        if GF.debug and (which == "boom" or not ok) then log("sound " .. which .. (ok and " played" or " failed")) end
    elseif not (GF.soundMissing or {})[which] then
        GF.soundMissing = GF.soundMissing or {}; GF.soundMissing[which] = true
        log("sound " .. which .. " not found")
    end
end
-- the clock of the bomb, from the game tick (every 300 ms, game thread): a beep 0.9 s apart when the
-- bomb is new, every tick at the end, higher and higher. (v19 test: a separate 40 ms LoopAsync for it
-- crashed the game inside UE4SS on the game thread after ~12 s of fast beeps - no extra loops.)
function GF.bombClock(me)
    local t = msNow()
    local left = (GF.bombEnd or t) - t
    if left <= 0 or t < (GF.nextClick or 0) then return end
    local f = math.min(1, left / math.max(5000, (GF.bombTotal or 140) * 100))
    GF.nextClick = t + 250 + math.floor(650 * f ^ 1.3)
    beep("tick", bombHolds(me) and 1.5 or 0.8, 1.0 + (1 - f) * 0.5)    -- the holder hears it loudest
    GF.clicks = (GF.clicks or 0) + 1
end
-- the game's fire-and-sparks explosion (Niagara) on a body that went off, local to this machine
function GF.boomFx(body)
    local l = valid(body) and locOf(body); if not l then return end
    local path = "/Game/VFX/Explotion/MiniExplosion/N_MiniExplosion.N_MiniExplosion"
    local sys = StaticFindObject(path)
    if not valid(sys) then pcall(function() LoadAsset("/Game/VFX/Explotion/MiniExplosion/N_MiniExplosion") end); sys = StaticFindObject(path) end
    local nfl = StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary")
    local pc = localPC()
    if valid(sys) and valid(nfl) and valid(pc) then
        pcall(function() nfl:SpawnSystemAtLocation(pc, sys, {X = l.X, Y = l.Y, Z = l.Z + 40}, {Pitch = 0, Yaw = 0, Roll = 0}, {X = 1, Y = 1, Z = 1}, true, true, 0, true) end)
    elseif not GF.fxMissing then GF.fxMissing = true; log("explosion effect not found") end
end

-- ----- Paint Bomb (host) -----
-- One player holds the bomb (the only gun that fires). Shooting somebody passes it on (not straight
-- back within 2 s). The fuse keeps running across passes; when it runs out the holder goes off and is
-- out (the one who passed it gets the kill). A new bomb 3 s later. Last one left wins.
local function bombAlive()
    local out = {}
    for _, c in ipairs(FindAllOf("PlayerController") or {}) do
        local p; pcall(function() p = c.Pawn end)
        if isGunBody(p) and not GF.dead[addr(p)] then out[#out + 1] = p end
    end
    for _, bt in ipairs(GF.bots) do if valid(bt.pawn) and not GF.dead[addr(bt.pawn)] then out[#out + 1] = bt.pawn end end
    return out
end
local function bombSend(what, key)
    local b = GF.bomb; if not b then return end
    local ms = (what == 3 and (b.nextMs or 0) or (b.endMs or 0)) - msNow()
    local ds = math.max(0, math.min(999, math.ceil(ms / 100)))
    if anchorMsg(BOMBBASE + what * 1000000 + ds * 1000 + (key or 0)) then b.sentAt = msNow() end
end
local function bombGive(h, from)
    local b = GF.bomb
    if not b.endMs then                                   -- a new bomb: a new fuse, 13 to 15 s (user), random
        b.endMs = msNow() + math.random(13000, 15000)
    end
    b.h, b.key = h, bodyKey(h)
    b.passer = from
    b.from = from and addr(from) or nil
    b.fromUntil = msNow() + 2000
    bombSend(1, b.key)
    log("bomb: " .. (b.key > 0 and nameOf(psByKey(b.key)) or "BOT") .. (from and " (passed)" or " (new bomb)"))
end
local function bombExplode()
    local b = GF.bomb
    local h, key, passer = b.h, b.key or 0, b.passer
    b.h = nil; b.endMs = nil; b.passer = nil; b.from = nil; b.nextMs = msNow() + 3000
    bombSend(2, key)
    if not (valid(h) and not GF.dead[addr(h)]) then return end
    log("bomb: BOOM " .. (key > 0 and nameOf(psByKey(key)) or "BOT"))
    -- a paint burst where it went off: the game's own shot effect, on every machine
    pcall(function()
        local l = locOf(h)
        if l then h["SpawnShotEffect(Client)"](h, {X = l.X, Y = l.Y, Z = l.Z + 30}, false, {Pitch = 0, Yaw = 0, Roll = 0}, math.random(0, 9999)) end
    end)
    if key == 0 then paintAll(h, channel(BOMB_COLOR)); pcall(GF.boomFx, h) end     -- a bot (players: every machine paints from the message)
    kill(h, valid(passer) and passer or h)
end
function bombTick()
    local b = GF.bomb
    if not b then GF.bomb = {nextMs = msNow() + 3000}; return end
    local t = msNow()
    if b.h ~= nil then
        local lost = not valid(b.h) or GF.dead[addr(b.h)] or isSpectator(b.h)
        local moved = not lost and (b.key or 0) > 0 and bodyKey(b.h) ~= b.key   -- old body left behind empty
        if lost or moved then
            -- the holder got a new body, or left: find them again, else a new bomb soon
            local nb = bodyOfKey(b.key)
            if nb and not GF.dead[addr(nb)] then b.h = nb
            elseif moved then -- not found yet (body swap in progress): look again next tick
            else
                b.h = nil; b.endMs = nil; b.passer = nil; b.from = nil; b.nextMs = t + 1500
                bombSend(3, 0)
                return
            end
        end
        if t >= b.endMs then bombExplode(); return end
        if t - (b.sentAt or 0) >= 2000 then bombSend(1, b.key) end      -- again now and then (late joiners)
    elseif t >= (b.nextMs or 0) then
        local list = bombAlive()
        if #list >= 2 then bombGive(list[math.random(#list)], nil) end   -- one left: the round ends by itself
    elseif t - (b.sentAt or 0) >= 2000 then bombSend(3, 0) end
end
local function bombHit(shooter, victim)
    local b = GF.bomb
    if not (b and valid(b.h) and addr(b.h) == addr(shooter)) then return end
    if GF.dead[addr(victim)] or not isGunBody(victim) then return end
    if b.from == addr(victim) and msNow() < (b.fromUntil or 0) then return end    -- not straight back
    bombGive(victim, shooter)
end
-- every machine
function onBombMsg(v)
    local what, ds, key = v // 1000000, (v // 1000) % 1000, v % 1000
    local t = msNow()
    if what == 1 then
        local changed = GF.bombState ~= 1 or GF.bombKey ~= key
        if GF.bombState ~= 1 then GF.bombTotal = math.max(ds, 10) end
        GF.bombState, GF.bombKey = 1, key
        local e = t + ds * 100
        if changed or not GF.bombEnd or math.abs(e - GF.bombEnd) > 700 then GF.bombEnd = e end
        if changed and key > 0 then
            local body = bodyOfKey(key)                   -- the new holder gets a splash of bomb paint
            if body then paintStage(body, nil, 1, v, channel(BOMB_COLOR)) end
        end
    elseif what == 2 then
        GF.bombState, GF.bombKey = 3, 0
        GF.bombNext = t + 3000
        GF.boom = {name = key > 0 and nameOf(psByKey(key)) or "BOT", untilMs = t + 3000}
        pcall(beep, "boom", 1.3, 1.0)
        if GF.debug then log("bomb clock: " .. (GF.clicks or 0) .. " clicks") end
        GF.clicks = 0
        local body = bodyOfKey(key)
        if body then paintAll(body, channel(BOMB_COLOR)); pcall(GF.boomFx, body) end
    elseif what == 3 then
        GF.bombState, GF.bombKey = 3, 0
        GF.bombNext = t + ds * 100
    end
end

-- ----- Color War (host) -----
-- Two colours. Everybody shoots; no friendly fire. Two hits on an enemy paint them over: they join
-- the shooter's colour with full health (nobody is ever out). One colour with everybody wins; time up:
-- the bigger colour.
local function hostTeamOf(h)
    local k = bodyKey(h)
    if k > 0 then return GF.hostTeams[k] end
    return valid(h) and GF.botTeam[addr(h)] or nil
end
-- as this machine knows it (bots: the host only)
function teamOf(h)
    local k = bodyKey(h)
    if k > 0 then return GF.teams[k] end
    return valid(h) and GF.botTeam[addr(h)] or nil
end
local function teamMembers()
    local out = {}
    pcall(function()
        gameState().PlayerArray:ForEach(function(_, e)
            local ok, ps = pcall(function() return e:get() end)
            if ok and valid(ps) then out[#out + 1] = {key = keyOf(ps)} end
        end)
    end)
    for _, bt in ipairs(GF.bots) do if valid(bt.pawn) then out[#out + 1] = {bot = addr(bt.pawn)} end end
    return out
end
function teamCounts()
    local c = {0, 0}
    for _, m in ipairs(teamMembers()) do
        local t
        if m.key then t = GF.hostTeams[m.key] else t = GF.botTeam[m.bot] end
        if t then c[t] = c[t] + 1 end
    end
    return c
end
GF.teamCounts = teamCounts
function teamAssign()
    GF.hostTeams = {}; GF.botTeam = {}
    local list = teamMembers()
    for i = #list, 2, -1 do local j = math.random(i); list[i], list[j] = list[j], list[i] end
    for i, m in ipairs(list) do
        local t = ((i - 1) % 2) + 1
        if m.key then GF.hostTeams[m.key] = t else GF.botTeam[m.bot] = t end
    end
    GF.teamRR = 0
    local c = teamCounts()
    log("teams: red " .. c[1] .. ", blue " .. c[2])
end
-- conv: nil/false = just the colour; true = switched (no point); a key = painted over by that player (a point)
local function teamSend(key, conv)
    local t = GF.hostTeams[key]
    local c = conv == true and key or (type(conv) == "number" and conv or 0)
    if t then anchorMsg(TEAMBASE + t * 1000000 + c * 1000 + key) end
end
local function countSend() local c = teamCounts(); anchorMsg(COUNTBASE + math.min(c[1], 999) * 1000 + math.min(c[2], 999)) end
-- host, every tick of a Color War round: a newcomer joins the smaller colour; one player's colour and
-- the counts go out again in turn (a friend who joined late or missed one catches up)
function teamTick()
    local list = teamMembers()
    for _, m in ipairs(list) do
        if (m.key and not GF.hostTeams[m.key]) or (m.bot and not GF.botTeam[m.bot]) then
            local c = teamCounts()
            local t = c[1] <= c[2] and 1 or 2
            if m.key then GF.hostTeams[m.key] = t else GF.botTeam[m.bot] = t end
        end
    end
    GF.teamRR = (GF.teamRR or 0) + 1
    local keys = {}
    for _, m in ipairs(list) do if m.key then keys[#keys + 1] = m.key end end
    if #keys > 0 then teamSend(keys[(GF.teamRR % #keys) + 1], false) end
    if GF.teamRR % 6 == 0 then countSend() end
end
local function teamHit(shooter, victim)
    local st, vt = hostTeamOf(shooter), hostTeamOf(victim)
    if not st or not vt or st == vt then return end              -- no friendly fire
    local a = addr(victim)
    local hp = (GF.hp[a] or GF.cfg.maxHp) - GF.cfg.damage
    local vk, sk = bodyKey(victim), bodyKey(shooter)
    if vk > 0 then
        local n = math.max(1, math.min(9, math.floor((GF.cfg.maxHp - hp) / GF.cfg.damage + 0.5)))
        anchorMsg(HITBASE + n * 1000000 + sk * 1000 + vk)          -- every machine paints it in the shooter's colour
    else
        paintStage(victim, nil, hp <= 0 and 3 or 1, msNow(), channel(TEAM_COLORS[st]))   -- a bot: the host only
    end
    if hp > 0 then GF.hp[a] = hp; return end
    -- painted over: the shooter's colour now, full health again
    GF.hp[a] = nil
    if vk > 0 then GF.hostTeams[vk] = st else GF.botTeam[a] = st; GF.teamMarked[a] = tostring(st) end
    -- no game KillLog here: the victim stays in the round (KillLog belongs to the game's "found")
    if vk > 0 and sk > 0 then teamSend(vk, sk)                       -- every machine: a point for the shooter
    else
        pcall(function() addKill(hasPS(shooter) and nameOf(shooter.PlayerState) or "BOT") end)    -- a bot in it: the host's board only
        if vk > 0 then teamSend(vk, true) end
    end
    countSend()
    log("painted over: " .. (vk > 0 and nameOf(psByKey(vk)) or "BOT") .. " is " .. TEAM_NAMES[st] .. " now")
end
-- every machine
function onTeamMsg(v)
    local team, conv, key = v // 1000000, (v // 1000) % 1000, v % 1000
    if key <= 0 or (team ~= 1 and team ~= 2) then return end
    GF.teams[key] = team
    if conv > 0 then
        if conv ~= key then pcall(function() addKill(nameOf(psByKey(conv))) end) end
        local body = bodyOfKey(key)
        if body then
            local a = addr(body)
            paintAll(body, channel(TEAM_COLORS[team]))
            GF.teamMarked[a] = team .. (GF.linked[a] and "L" or "")
            GF.hits[a] = 0
        end
        if key == myKey() then GF.teamFlash = msNow() + 3000 end
    end
end
function onCountMsg(v) GF.teamCount = {v // 1000, v % 1000} end
-- every machine: every body wears its colour, whole - red team all red, blue team all blue, me too
-- (user: "อยู่สีแดงก็เป็นสีแดงทั้งตัว"). Painted once the gun body shows its hiding paint (linked: that
-- texture is the one it wears), or after 4 s without one; bots at once. A new colour (painted over)
-- repaints it; hits in between leave the shooter's splashes on it.
function teamMarks(myPawn)
    local late = GF.fightAt and msNow() - GF.fightAt > 4000
    for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
        local a = valid(c) and addr(c)
        local t = a and not GF.relays[a] and teamOf(c)
        if t == 1 or t == 2 then
            local linked = GF.linked[a] ~= nil
            local tag = t .. (linked and "L" or "")
            if GF.teamMarked[a] ~= tag and (linked or late or not hasPS(c)) then
                paintAll(c, channel(TEAM_COLORS[t]))
                GF.teamMarked[a] = tag
            end
        end
    end
end

-- host: a shot that hit a body, by mode
function shotHit(shooter, victim)
    if GF.kind == KIND_BOMB then bombHit(shooter, victim)
    elseif GF.kind == KIND_TEAM then teamHit(shooter, victim)
    else applyHit(shooter, victim) end
end
-- test keys (host, "test" in gf_flags.txt). F6: Gunfight = I take a hit; Paint Bomb = it goes off now;
-- Color War = I am painted over to the other colour. F5 (Paint Bomb): the holder passes to the nearest.
function testSelf(p)
    if GF.kind == KIND_BOMB then
        local b = GF.bomb
        if b and b.endMs then b.endMs = msNow() end
    elseif GF.kind == KIND_TEAM then
        local k = bodyKey(p)
        local t = GF.hostTeams[k]
        if t then GF.hostTeams[k] = 3 - t; teamSend(k, true); countSend() end
    else applyHit(p, p) end
end
function testPass()
    local b = GF.bomb
    local h = b and b.h
    if not valid(h) then return end
    local l, best, bd = locOf(h), nil, nil
    for _, c in ipairs(bombAlive()) do
        local cl = addr(c) ~= addr(h) and locOf(c)
        if cl and l and (not bd or d2(cl, l) < bd) then best, bd = c, d2(cl, l) end
    end
    if best then b.fromUntil = 0; bombHit(h, best) end
end
end


-- ---------- hooks ----------
local function unhook(name)
    local h = GF.hooks[name]
    if h then pcall(function() UnregisterHook(name, h[1], h[2]) end) end
    GF.hooks[name] = nil
end
-- Blueprint classes (Hunter, GameState) are not loaded at the title screen: keep failed hooks pending
-- and retry from the tick until the class exists.
-- Hooks are never attached at load. Attaching to a Blueprint function while its class is still
-- streaming in (title screen) crashed the game half a second later, so the tick attaches them only
-- once the player stands in a settled world and the function has existed for 2 s in a row.
GF.pending = {}
GF.seen = {}
local function hook(name, fn)
    if GF.flags.nohooks then return end
    unhook(name)
    GF.pending[name] = fn; GF.seen[name] = nil
end
local function retryHooks()
    local names = {}
    for n in pairs(GF.pending) do names[#names + 1] = n end
    for _, n in ipairs(names) do
        local f; pcall(function() f = StaticFindObject(n) end)
        if not valid(f) then GF.seen[n] = nil
        else
            GF.seen[n] = (GF.seen[n] or 0) + 1
            if GF.seen[n] >= 7 then
                local fn = GF.pending[n]
                local ok, pre, post = pcall(RegisterHook, n, fn)
                if ok then GF.hooks[n] = {pre, post}; GF.pending[n] = nil; log("hooked " .. n:match("[^:]+$"))
                else GF.seen[n] = -20 end
            end
        end
    end
end
GF.retryHooks = retryHooks

hook(HUNTER .. ":SpawnShotEffect(Server)", function(ctx, endpoint, isHit)
    if not GF.cfg.enabled or GF.phase ~= FIGHT then return end
    local shooter = ctx:get()
    if not valid(shooter) or not isServer(shooter) or not isHit:get() then return end
    if GF.kind == KIND_BOMB and not bombHolds(shooter) then return end      -- Paint Bomb: only the bomb fires
    local victim = findVictim(shooter, endpoint:get(), true)
    if victim then shotHit(shooter, victim) end
end)

-- a hit the host counted: n hits on the player with key vk, shot by key sk
local function onHitMsg(v)
    if GF.phase ~= FIGHT and GF.phase ~= ENDP then return end
    local n, sk, vk = v // 1000000, (v // 1000) % 1000, v % 1000
    local victim
    for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
        if not victim and valid(c) then
            local ps; pcall(function() ps = c.PlayerState end)
            if not valid(ps) then pcall(function() ps = c.LastMyPlayerState end) end
            if valid(ps) and keyOf(ps) == vk then victim = c end
        end
    end
    if not victim then return end
    local a = addr(victim)
    local prev = GF.hits[a] or 0
    if n <= prev then return end
    GF.hits[a] = n
    local killAt = math.ceil(GF.cfg.maxHp / GF.cfg.damage)          -- the killing hit paints the whole body
    local cd = colorOfPS(psByKey(sk))
    if GF.kind == KIND_TEAM and GF.teams[sk] then cd = channel(TEAM_COLORS[GF.teams[sk]]) end
    for st = prev + 1, math.min(n, killAt) do paintStage(victim, nil, st >= killAt and 3 or st, v + st, cd) end
end
local function onWinMsg(v)
    local kind, kills, key = v // 1000000, (v // 1000) % 1000, v % 1000
    local name = key > 0 and nameOf(psByKey(key)) or "BOT"
    if kind == 1 then GF.winner = name .. "  LAST ALIVE"
    elseif kind == 2 then GF.winner = name .. "  " .. kills .. " KILLS"
    elseif kind == 3 then GF.winner = (TEAM_NAMES[key] or "?") .. " TEAM  " .. kills .. " PLAYERS"
    elseif kind == 4 then GF.winner = "DRAW  " .. kills .. " - " .. kills
    else GF.winner = "NO KILLS" end
end

hook(HUNTER .. ":SpawnShotEffect(Client)", function(ctx, endpoint, isHit, hitRot, seed)
    local sd = 1; pcall(function() sd = seed:get() end)
    if sd >= MAGIC and sd < MAGIC + 1000000 then          -- phase message from the host
        local p = (sd - MAGIC) // 100000
        local rest = (sd - MAGIC) % 100000
        setPhaseLocal(p, rest % 10000, rest // 10000)
        return
    end
    if sd >= HITBASE and sd < HITBASE + 10000000 then onHitMsg(sd - HITBASE); return end
    if sd >= WINBASE and sd < WINBASE + 10000000 then onWinMsg(sd - WINBASE); return end
    if sd >= BOMBBASE and sd < BOMBBASE + 10000000 then onBombMsg(sd - BOMBBASE); return end
    if sd >= TEAMBASE and sd < TEAMBASE + 10000000 then onTeamMsg(sd - TEAMBASE); return end
    if sd >= COUNTBASE and sd < COUNTBASE + 1000000 then onCountMsg(sd - COUNTBASE); return end
    local shooter = ctx:get()
    if not valid(shooter) then return end
    -- any shot by me cancels my dance
    pcall(function() local pc = localPC(); local p = pc and pc.Pawn; if valid(p) and addr(p) == addr(shooter) then GF.StopDance() end end)
    if GF.phase ~= FIGHT or not isHit:get() then return end
    if GF.kind ~= KIND_GUN then return end        -- the other modes: no blood, the host's messages paint
    local victim, hp = findVictim(shooter, endpoint:get())
    if not (victim and hp) then return end
    spawnBlood(shooter, hp)                       -- blood where this machine saw the hit, at once
    if hasPS(victim) then return end              -- players: counted and painted from the host's message
    local a = addr(victim)                        -- bots (no player to name in a message): counted here
    local n = (GF.hits[a] or 0) + 1
    GF.hits[a] = n
    local killAt = math.ceil(GF.cfg.maxHp / GF.cfg.damage)
    if n <= killAt then paintStage(victim, shooter, n >= killAt and 3 or n, sd) end
end)

hook(GAMESTATE .. ":KillLog", function(ctx, sps)
    pcall(function() addKill(nameOf(sps:get())) end)
end)

-- ---------- visibility (every machine, local only) ----------
local WCls
local function setNameplates(ch, on)
    WCls = valid(WCls) and WCls or StaticFindObject("/Script/UMG.WidgetComponent")
    pcall(function()
        for _, c in ipairs(ch:K2_GetComponentsByClass(WCls)) do
            c = c:get()
            local hidden = c.bHiddenInGame
            if hidden ~= (not on) then c:SetHiddenInGame(not on, false) end
        end
    end)
end

local function updateVisibility(myPawn)
    if GF.phase == IDLE and not GF.visDirty then return end
    GF.visDirty = GF.phase ~= IDLE
    local me = valid(myPawn) and addr(myPawn) or nil
    local mt = GF.kind == KIND_TEAM and GF.phase == FIGHT and GF.teams[myKey()] or nil
    for _, h in ipairs(GF.players()) do
        if valid(h) and (GF.amServer or hasPS(h)) then
            local mine = addr(h) == me
            local hide = GF.phase == HIDE and not mine
            local ok, cur = pcall(function() return h.bHidden end)
            if ok and cur ~= hide then pcall(function() h:SetActorHiddenInGame(hide) end) end
            -- a body without a player (a bot) never shows the game's tag: it reads "sample nameplate"
            if not mine then setNameplates(h, hasPS(h) and (GF.phase == IDLE or (mt ~= nil and teamOf(h) == mt))) end
        end
    end
end

-- every machine: a gun body wears the paint textures of the hidden body it replaced.
-- The host marks that body with Owner = the gun body (Owner replicates).
local RT_PARAMS = {
    {"AlbedoRenderTarget", "AlbedoParameterName"},
    {"MaterialPropertiesRenderTarget", "MaterialPropertiesParameterName"},
    {"MetallicRenderTarget", "MetallicParameterName"},
    {"RoughnessRenderTarget", "RoughnessParameterName"},
    {"HeightRenderTarget", "HeightParameterName"},
    {"EmissiveRenderTarget", "EmissiveParameterName"},
}
local function wearPaint(h, husk)
    local hc, sc = ownPaintComp(h), ownPaintComp(husk)
    if not (hc and sc) then return false end
    local ready = false
    pcall(function() ready = hc:IsInitialized() and sc:IsInitialized() end)
    if not ready then return false end
    local dmi; pcall(function() dmi = hc.DynamicMaterialInstance end)
    if not valid(dmi) then return false end
    local n = 0
    for _, pr in ipairs(RT_PARAMS) do
        pcall(function()
            local rt = sc[pr[1]]
            if valid(rt) then dmi:SetTextureParameterValue(hc[pr[2]], rt); n = n + 1 end
        end)
    end
    return n > 0
end
local function linkHusks()
    for _, c in ipairs(FindAllOf(CLEON_CHAR) or {}) do
        if valid(c) and isHusk(c) then
            local o; pcall(function() o = c:GetOwner() end)
            if isHunter(o) then
                local l = GF.linked[addr(o)]
                if not (l and l.ha == addr(c)) then
                    pcall(function() c:SetActorHiddenInGame(true); c:SetActorEnableCollision(false); c.CustomTimeDilation = 0 end)
                    if wearPaint(o, c) then
                        GF.linked[addr(o)] = {husk = c, ha = addr(c)}
                        if GF.debug then log("paint linked " .. o:GetFName():ToString()) end
                    end
                end
            end
        end
    end
    for a, l in pairs(GF.linked) do if not valid(l.husk) then GF.linked[a] = nil end end
end

-- ---------- HUD ----------
local function setFontSize(tb, size)
    pcall(function() local f = tb.Font; f.Size = size; tb:SetFont(f) end)
end
-- the game's UI font with its black outline (the game's big texts: MainFont, outline 3), so the mod's
-- texts look like the game's own; stays Roboto if the font is not loaded
local GAME_FONT = "/Game/UI/NotoFonts/MainFont.MainFont"
local function gameFont(tb, size, outline)
    local font = StaticFindObject(GAME_FONT)
    if not valid(font) then setFontSize(tb, size); return false end
    local ok = pcall(function()
        local f = tb.Font
        f.FontObject = font
        f.TypefaceFontName = FName("Default")
        f.Size = size
        f.OutlineSettings.OutlineSize = outline
        f.OutlineSettings.OutlineColor = {R = 0, G = 0, B = 0, A = 1}
        tb:SetFont(f)
    end)
    if not ok then setFontSize(tb, size) end
    return ok
end

local ROWS = 11      -- scoreboard rows (top right): the 11th ends above the game's chat icon
local function makeHud()
    local UW, WT = StaticFindObject("/Script/UMG.UserWidget"), StaticFindObject("/Script/UMG.WidgetTree")
    local CP, TB, PB = StaticFindObject("/Script/UMG.CanvasPanel"), StaticFindObject("/Script/UMG.TextBlock"), StaticFindObject("/Script/UMG.ProgressBar")
    local gi = FindFirstOf("GameInstance")
    GF.hudSerial = (GF.hudSerial or 0) + 1
    local w = StaticConstructObject(UW, gi, FName(string.format("GF_HUD_%d_%d", os.time() % 100000, GF.hudSerial)))
    w.WidgetTree = StaticConstructObject(WT, w, FName("GF_WT2"))
    local cv = StaticConstructObject(CP, w.WidgetTree, FName("GF_Root2"))
    w.WidgetTree.RootWidget = cv
    local function text(name, x, y, size, outline)
        local t = StaticConstructObject(TB, w.WidgetTree, FName(name))
        local s = cv:AddChildToCanvas(t); s:SetAutoSize(true); s:SetPosition({X = x, Y = y})
        if size and not gameFont(t, size, outline or 2) then
            -- Roboto: a drop shadow instead of the outline
            pcall(function() t:SetShadowOffset({X = 1.5, Y = 1.5}); t:SetShadowColorAndOpacity({R = 0, G = 0, B = 0, A = 0.85}) end)
        end
        return t, s
    end
    local bar = StaticConstructObject(PB, w.WidgetTree, FName("GF_HPBar2"))
    bar:SetFillColorAndOpacity({R = 0.9, G = 0.1, B = 0.1, A = 1.0})
    -- a dark see-through track instead of the engine's plain grey one
    pcall(function() bar.WidgetStyle.BackgroundImage.TintColor = {SpecifiedColor = {R = 0, G = 0, B = 0, A = 0.45}, ColorUseRule = 0} end)
    local s1 = cv:AddChildToCanvas(bar); s1:SetPosition({X = 60, Y = 972}); s1:SetSize({X = 420, Y = 26})
    local hpText = text("GF_HPText2", 64, 934, 24, 2)
    local hint = text("GF_Hint2", 60, 1004, 17, 2)
    hint:SetText(FText("[E] DODGE POSE"))
    local ver = text("GF_Ver", 12, 1052, 14, 1)
    pcall(function() ver:SetColorAndOpacity({SpecifiedColor = {R = 0.85, G = 0.85, B = 0.85, A = 0.9}, ColorUseRule = 0}) end)
    local phase, ps = text("GF_Phase", 0, 212, 28, 3)
    pcall(function() ps:SetAnchors({Minimum = {X = 0.5, Y = 0}, Maximum = {X = 0.5, Y = 0}}); ps:SetAlignment({X = 0.5, Y = 0}) end)
    local rows = {}
    for i = 1, ROWS do
        local t, ts = text("GF_Row" .. i, -24, 16 + (i - 1) * 24, 18, 2)
        pcall(function() ts:SetAnchors({Minimum = {X = 1, Y = 0}, Maximum = {X = 1, Y = 0}}); ts:SetAlignment({X = 1, Y = 0}) end)
        rows[i] = t
    end
    local score = rows[1]
    w:AddToViewport(50)
    GF.hud = {w = w, bar = bar, hpText = hpText, hint = hint, ver = ver, phase = phase, score = score, rows = rows, rowColor = {}, last = {}, shown = true}
end

local function setText(key, tb, s)
    local h = GF.hud
    if h.last[key] ~= s then h.last[key] = s; pcall(function() tb:SetText(FText(s)) end) end
end

local HIDE_CHOICES = {15, 30, 45, 60, 90}
local FIGHT_CHOICES = {120, 180, 300, 420, 600}
local function cycle(list, cur)
    for i, v in ipairs(list) do if v == cur then return list[(i % #list) + 1] end end
    return list[1]
end
function GF.CycleHide() if GF.phase == IDLE then GF.cfg.hideSec = cycle(HIDE_CHOICES, GF.cfg.hideSec) end end
function GF.CycleFight() if GF.phase == IDLE then GF.cfg.fightSec = cycle(FIGHT_CHOICES, GF.cfg.fightSec) end end

local ROW_COLORS = {
    w = {R = 1, G = 1, B = 1, A = 1}, g = {R = 0.2, G = 1, B = 0.3, A = 1},
    r = {R = 1, G = 0.3, B = 0.3, A = 1}, b = {R = 0.4, G = 0.65, B = 1, A = 1}, o = {R = 1, G = 0.6, B = 0.1, A = 1},
}
local function clockOf(ms) local sec = math.max(0, math.ceil(ms / 1000)); return string.format("%d:%02d", sec // 60, sec % 60) end

local function updateHud(pawn, pc)
    local host = valid(pc) and isServer(pc) and valid(pawn) and pawn:GetClass():GetFName():ToString():find("cLeon_Character", 1, true) ~= nil
    local modeMsg = GF.modeMsgUntil and now() < GF.modeMsgUntil
    local on = not GF.flags.nohud and (GF.phase ~= IDLE or GF.modeOn or GF.updateMsg ~= nil or (host and modeMsg))
    -- the mod version (bottom left) shows in every room, so anybody can tell what they run
    if valid(pawn) then GF.inRoom = pawn:GetClass():GetFName():ToString():find("cLeon", 1, true) ~= nil end
    local show = not GF.flags.nohud and (on or GF.inRoom == true)
    if show and not (GF.hud and valid(GF.hud.w)) then
        local ok, e = pcall(makeHud); if not ok then log("hud error " .. tostring(e)); return end
    end
    local h = GF.hud
    if not (h and valid(h.w)) then return end
    if h.shown ~= show then pcall(function() h.w:SetVisibility(show and 4 or 1) end); h.shown = show end
    if not show then return end
    local vt = "MOD v" .. GF.version
    if GF.updateReady then vt = vt .. "  -  v" .. GF.updateReady .. " READY, RESTART THE GAME" end
    if h.ver then setText("ver", h.ver, vt) end
    local kind = GF.kind or KIND_GUN
    local t = msNow()
    local armed = isHunter(pawn) and GF.phase ~= IDLE
    local holder = kind == KIND_BOMB and bombHolds(pawn)
    -- the bar: health (Gunfight, Color War); Paint Bomb has none (no clock for the fuse: the sound tells)
    local barOn = armed and kind ~= KIND_BOMB
    if h.barOn ~= barOn then
        h.barOn = barOn
        pcall(function() h.bar:SetVisibility(barOn and 4 or 1) end)
        pcall(function() h.hpText:SetVisibility(barOn and 4 or 1) end)
    end
    if h.armed ~= armed then h.armed = armed; pcall(function() h.hint:SetVisibility(armed and 4 or 1) end) end
    if h.barBomb ~= holder then
        h.barBomb = holder
        local c = holder and {R = 1.0, G = 0.45, B = 0.0, A = 1.0} or {R = 0.9, G = 0.1, B = 0.1, A = 1.0}
        pcall(function() h.bar:SetFillColorAndOpacity(c) end)
    end
    if barOn then
        local hp = isHunter(pawn) and math.max(0, GF.cfg.maxHp - GF.cfg.damage * (GF.hits[addr(pawn)] or 0)) or 0
        if h.last.hp ~= hp then h.last.hp = hp; pcall(function() h.bar:SetPercent(hp / GF.cfg.maxHp) end) end
        setText("hpText", h.hpText, "HP " .. hp)
    end
    local mt = GF.teams[myKey()]
    local left = math.max(0, GF.phaseEnd - now())
    local clock = string.format("  %d:%02d", left // 60, left % 60)
    local phaseText = ""
    if GF.phase == HIDE then
        if kind == KIND_BOMB then phaseText = "HIDE" .. clock .. "  -  HIDE NOW, A BOMB COMES NEXT"
        elseif kind == KIND_TEAM then phaseText = "HIDE" .. clock .. "  -  " .. (mt and ("YOU ARE " .. TEAM_NAMES[mt]) or "TEAMS...") .. "  -  PAINT YOURSELF (F)"
        else phaseText = "HIDE" .. clock .. "  -  RUN, HIDE, PAINT YOURSELF (F)" end
    elseif GF.phase == FIGHT then
        local out = isSpectator(pawn)
        if kind == KIND_BOMB then
            local b
            if GF.boom and t < GF.boom.untilMs then b = "BOOM!  " .. GF.boom.name .. " IS OUT"
            elseif GF.bombState == 1 and holder then b = "YOU HAVE THE BOMB  -  SHOOT SOMEONE!"
            elseif GF.bombState == 1 then b = "BOMB: " .. (GF.bombKey > 0 and nameOf(psByKey(GF.bombKey)) or "BOT") .. "  -  RUN!"
            elseif (GF.bombNext or t) - t > 0 then b = "NEXT BOMB IN " .. clockOf(GF.bombNext - t)
            else b = "NEXT BOMB SOON" end
            if out then b = b:gsub("  %-  RUN!$", ""); phaseText = "YOU ARE OUT  -  " .. b else phaseText = b end
        elseif kind == KIND_TEAM then
            local c = GF.teamCount or {0, 0}
            if GF.teamFlash and t < GF.teamFlash and mt then phaseText = "PAINTED OVER!  YOU ARE " .. TEAM_NAMES[mt] .. " NOW"
            else phaseText = "FIGHT" .. clock .. "  -  " .. (mt and ("YOU: " .. TEAM_NAMES[mt] .. "  -  ") or "") .. "RED " .. c[1] .. "  vs  BLUE " .. c[2] end
        elseif out then phaseText = "FIGHT" .. clock .. "  -  YOU ARE OUT, CLICK = NEXT PLAYER"
        else phaseText = "FIGHT" .. clock .. "  -  SHOOT!" end
    elseif GF.phase == ENDP then phaseText = "WINNER: " .. (GF.winner or "?")
    elseif GF.updateMsg then
        phaseText = GF.updateMsg
    end
    setText("phase", h.phase, phaseText)
    -- the game's mode name (bottom right) says the mod's mode while it is on; looked up again each
    -- time (a kept widget could outlive its screen), every 2 s
    if GF.inRoom and t >= (h.explainAt or 0) then
        h.explainAt = t + 2000
        local want = GF.modeOn and ({[0] = "Gunfight", [1] = "Paint Bomb", [2] = "Color War"})[kind] or nil
        if want or h.explainSet then
            for _, x in ipairs(FindAllOf("WBP_CompressTextBlock_C") or {}) do
                if valid(x) and x:GetFName():ToString():find("GameModeExplain", 1, true) then
                    pcall(function()
                        local tb = x.TextBlock
                        if not valid(tb) then return end
                        if want then
                            if tb:GetText():ToString() ~= want then tb:SetText(FText(want)) end
                        else x:UpdateTextIndex(x.CompressedTextIndex) end    -- the game's own name again
                    end)
                end
            end
            h.explainSet = want ~= nil
        end
    end
    -- scoreboard: Gunfight / Paint Bomb = kills, me in green, the bomb holder in orange;
    -- Color War = the two colours with their players
    local lines = {}
    if GF.phase ~= IDLE then
        local myName; pcall(function() myName = nameOf(pc.PlayerState) end)
        local list, seen = {}, {}
        -- a UE TArray is not a Lua table: ipairs never stops on it (hung the game). ForEach only.
        pcall(function()
            gameState().PlayerArray:ForEach(function(_, e)
                local ok, ps = pcall(function() return e:get() end)
                local n = ok and valid(ps) and nameOf(ps) or nil
                if n and not seen[n] then seen[n] = true; list[#list + 1] = {n = n, k = GF.kills[n] or 0, key = keyOf(ps)} end
            end)
        end)
        for n, k in pairs(GF.kills) do if not seen[n] then seen[n] = true; list[#list + 1] = {n = n, k = k, key = 0} end end
        table.sort(list, function(x, y) if x.k ~= y.k then return x.k > y.k end return x.n < y.n end)
        if kind == KIND_TEAM then
            local c = GF.teamCount or {0, 0}
            for tm = 1, 2 do
                local col = tm == 1 and "r" or "b"
                if #lines < ROWS then lines[#lines + 1] = {t = TEAM_NAMES[tm] .. "  " .. c[tm], c = col} end
                local shown = 0
                for _, e in ipairs(list) do
                    if GF.teams[e.key] == tm then
                        shown = shown + 1
                        if #lines < ROWS then lines[#lines + 1] = {t = e.n .. (e.n == myName and " (you)" or "") .. "   " .. e.k, c = col} end
                    end
                end
                local bots = (c[tm] or 0) - shown        -- the rest of the colour has no player: bots
                if bots > 0 and #lines < ROWS then lines[#lines + 1] = {t = bots == 1 and "BOT" or (bots .. " BOTS"), c = col} end
            end
        else
            lines[1] = {t = "KILLS", c = "w"}
            for i, e in ipairs(list) do
                if i > ROWS - 1 then break end
                local me = e.n == myName
                local bomb = kind == KIND_BOMB and GF.phase == FIGHT and GF.bombState == 1 and e.key > 0 and e.key == GF.bombKey
                lines[#lines + 1] = {t = e.n .. (me and " (you)" or "") .. "   " .. e.k .. (bomb and "   BOMB" or ""), c = bomb and "o" or (me and "g" or "w")}
            end
        end
    end
    for i, row in ipairs(h.rows) do
        local l = lines[i]
        setText("row" .. i, row, l and l.t or "")
        local c = l and l.c or "w"
        if h.rowColor[i] ~= c then
            h.rowColor[i] = c
            pcall(function() row:SetColorAndOpacity({SpecifiedColor = ROW_COLORS[c], ColorUseRule = 0}) end)
        end
    end
end

-- ---------- E pose / R dance ----------
local POSES = {"AM_cLeon_emote1", "AM_cLeon_emote2", "AM_cLeon_emote3", "AM_cLeon_emote4", "AM_cLeon_emote5"}
for i = 6, 35 do POSES[#POSES + 1] = "AM_emote" .. i end
local poseCache = {}
local function loadPose(n)
    if valid(poseCache[n]) then return poseCache[n] end
    local m
    pcall(function() m = LoadAsset(ANIM .. n .. "." .. n) end)
    if valid(m) then poseCache[n] = m end
    return m
end
local function randomPose()
    local m
    for _ = 1, 5 do m = loadPose(POSES[math.random(1, #POSES)]); if valid(m) then return m end end
end
local function playMontage(pawn, m)
    if not pcall(function() pawn.BPC_PlayMontageOnline:Play(pawn.Mesh, m, true, true) end) then
        pcall(function() pawn.Mesh:GetAnimInstance():Montage_Play(m, 1.0, 0, 0.0, true) end)
    end
end
local function stopMontage(pawn, m)
    if not pcall(function() pawn.BPC_PlayMontageOnline:Stop(pawn.Mesh, m, true) end) then
        pcall(function() local ai = pawn.Mesh:GetAnimInstance(); if valid(ai) then ai:Montage_Stop(0.1, m) end end)
    end
end
-- after an emote the arms hold the gun again (the game only replays this when crouching)
local GUN_POSE = "/Game/3Dmodel/cLeon/charactor/paintman/makeanimation/animation/AM_haveGun.AM_haveGun"
local function gunPose(pawn)
    if not isGunBody(pawn) then return end
    local m = StaticFindObject(GUN_POSE)
    if not valid(m) then pcall(function() m = LoadAsset(GUN_POSE) end) end
    if valid(m) then playMontage(pawn, m) end
end

-- camera for a pose, right after switching to third person: the game's third person sits on the
-- shoulder at 170 (its tick eases the arm to TPS_CameraDistance); pull back behind the body to see
-- the whole pose, scaled with its size. The next third-person switch sets 170 again; first person
-- puts the offset back to 0.
local function poseCamera(pawn)
    pcall(function()
        local ms = 1.1; pcall(function() ms = pawn.Mesh.RelativeScale3D.X end)
        pawn.TPS_CameraDistance = math.max(150, 300 * ms)
        local arm = pawn.SpringArm
        if valid(arm) then arm.SocketOffset = {X = 0, Y = 0, Z = 35 * ms} end
    end)
end

-- E (fight): a 1 s dodge pose. From first person the camera jumps behind the body for the pose and
-- comes back after it; the others see the pose. Locked by time, so nothing can leave it stuck.
GF.poseUntil = 0
function GF.Pose()
    if GF.phase ~= FIGHT and GF.phase ~= HIDE then return end
    if msNow() < (GF.poseUntil or 0) then return end
    local pc = localPC(); local pawn = pc and pc.Pawn
    if not isGunBody(pawn) or GF.dead[addr(pawn)] then return end
    if GF.dance then GF.StopDance() end
    local m = randomPose(); if not valid(m) then log("pose: animation missing"); return end
    local poseMs = math.floor(GF.cfg.poseSec * 1000)
    GF.poseUntil = msNow() + poseMs + math.floor(GF.cfg.poseLockSec * 1000)
    local wasFps = false
    pcall(function() wasFps = pawn.CurrentViewMode:ToString() == "FPS" end)
    GF.posing = {pawn = pawn, m = m}
    playMontage(pawn, m)
    if wasFps then
        setView(pawn, "TPS")
        poseCamera(pawn)
    end
    setGunVisible(pawn, false)            -- after the switch: going third person shows the gun again
    setAmmo(pawn, false)                  -- no shooting while posing
    later(poseMs, function()
        GF.posing = nil
        pcall(function()
            if valid(pawn) then
                stopMontage(pawn, m)
                if GF.phase ~= HIDE then
                    if canShootNow(pawn) then setGunVisible(pawn, true); setAmmo(pawn, true) end
                    gunPose(pawn)
                end
                -- back to first person (still this player's body, still fighting)
                local pc2 = localPC(); local now = pc2 and pc2.Pawn
                if wasFps and GF.phase == FIGHT and valid(now) and addr(now) == addr(pawn) then setView(pawn, "FPS") end
            end
        end)
    end)
end

-- Hold R: the game's emote wheel (WBP_EmoteMenu) filled with the same 35 emotes the normal body has,
-- 5 pages (mouse wheel or 1-5 to flip), release R to play the highlighted one.
local WHEEL_CLASS = "/Game/UI/LINK/WBP_EmoteMenu.WBP_EmoteMenu_C"
local ITEM_NAME = "ItemName_2_7BE19146430F8AE25F2ED089CC1B98E2"
local WHEEL_PAGES = {{0, 1, 2, 3, 4, 5, 6, 7, 8}, {9, 10, 11, 12, 13, 14, 15, 16}, {17, 18, 19, 20, 21, 22, 23, 24},
    {25, 26, 27, 28, 29, 30}, {31, 32, 33, 34, 35}}
local KEY_R, KEY_UP, KEY_DOWN = {KeyName = FName("R")}, {KeyName = FName("MouseScrollUp")}, {KeyName = FName("MouseScrollDown")}

local function fillWheel()
    local wh = GF.wheel; if not wh then return end
    local t = {}
    for _, n in ipairs(WHEEL_PAGES[wh.page]) do t[#t + 1] = {[ITEM_NAME] = FName(n == 0 and "Empty" or ("Emote_cLeon_" .. n))} end
    pcall(function() wh.w.CoreDatas = t end)
    pcall(function() wh.w.CentorText = FText(string.format("[%d/%d]", wh.page, #WHEEL_PAGES)) end)
    pcall(function() wh.w:ReUpdate() end)
end

function GF.WheelPage(d)
    local wh = GF.wheel; if not wh then return end
    local p = ((wh.page - 1 + d) % #WHEEL_PAGES) + 1
    if p ~= wh.page then wh.page = p; GF.wheelPage = p; fillWheel() end
end
function GF.WheelGoto(p) local wh = GF.wheel; if wh and WHEEL_PAGES[p] then GF.WheelPage(p - wh.page) end end

function GF.CloseWheel(play)
    local wh = GF.wheel; if not wh then return end
    GF.wheel = nil
    local idx
    if valid(wh.w) then
        pcall(function() local rm = wh.w.WBP_RadialMenue; if valid(rm) then idx = rm.CurrentSelectIndex end end)
        pcall(function() wh.w:RemoveFromParent() end)
    end
    if valid(wh.pc) then pcall(function() wh.pc:SetIgnoreLookInput(false) end) end
    local n = play and idx and idx >= 0 and WHEEL_PAGES[wh.page][idx + 1] or nil
end

function GF.WheelPoll()
    local wh = GF.wheel; if not wh then return end
    local pc = wh.pc
    if not valid(pc) then GF.wheel = nil; return end              -- left the room with it open
    local ok, down = pcall(function() return pc:IsInputKeyDown(KEY_R) end)
    local pawn = valid(pc) and pc.Pawn
    if not ok or not down or GF.phase == IDLE or not isHunter(pawn) or addr(pawn) ~= wh.pawn then
        GF.CloseWheel(ok and not down); return
    end
    pcall(function()
        if pc:WasInputKeyJustPressed(KEY_UP) then GF.WheelPage(-1) elseif pc:WasInputKeyJustPressed(KEY_DOWN) then GF.WheelPage(1) end
    end)
end

function GF.OpenWheel()
    if GF.wheel or GF.phase ~= HIDE then return end              -- R only while hiding, never in the fight
    local pc = localPC(); local pawn = pc and pc.Pawn
    if not isHunter(pawn) or GF.dead[addr(pawn)] then return end
    local cls = StaticFindObject(WHEEL_CLASS)
    if not valid(cls) then pcall(function() LoadAsset("/Game/UI/LINK/WBP_EmoteMenu") end); cls = StaticFindObject(WHEEL_CLASS) end
    if not valid(cls) then return end
    local w
    pcall(function() w = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(pawn, cls, pc) end)
    if not valid(w) then return end
    GF.wheel = {w = w, pc = pc, pawn = addr(pawn), page = GF.wheelPage or 1}
    fillWheel()
    pcall(function() w:AddToViewport(60) end)
    pcall(function() pc:SetIgnoreLookInput(true) end)
    LoopAsync(30, function()
        if not GF.wheel then return true end
        ExecuteInGameThread(function() pcall(GF.WheelPoll) end)
        return false
    end)
end

-- a pose held over from the hide phase ends with the first shot (left mouse); the camera, third
-- person while holding it, goes back to first person
function GF.StopDance()
    local d = GF.dance
    if not d then return end
    GF.dance = nil
    if valid(d.pawn) then pcall(function() stopMontage(d.pawn, d.m); gunPose(d.pawn) end) end
    if d.view and valid(d.pawn) and GF.phase == FIGHT then setView(d.pawn, "FPS") end
end

-- ---------- bots (host) ----------
-- Bots are unpossessed Hunter bodies: practice targets, they do not move or shoot.
GF.botSet = GF.botSet or {}
local function spawnBot(world, start)
    local b = spawnHunterAt(world, start, {X = 0, Y = 0, Z = 0}, {Pitch = 0, Yaw = 0, Roll = 0}, nil)
    if not valid(b) then return end
    local bt = {pawn = b}
    GF.bots[#GF.bots + 1] = bt
    GF.botSet[addr(b)] = bt
    setNameplates(b, false)     -- a bot has no player: the game's tag would read "sample nameplate"
    if GF.phase == HIDE then
        paintAll(b, channel({R = math.random() * 0.5, G = math.random() * 0.5, B = math.random() * 0.5}))
    end
    return b
end
GF.spawnBot = spawnBot   -- kill() is defined earlier and reaches it through GF

function GF.AddBots(n)
    if not GF.modeOn then return end
    local pc = localPC(); local me = pc and pc.Pawn
    if not (valid(me) and isServer(me)) then return end
    for _ = 1, n or 2 do
        local b = spawnBot(me:GetWorld(), pickSpawn())
        if b then log("bot added " .. b:GetFName():ToString()) end
    end
end

function GF.ClearBots()
    for _, bt in ipairs(GF.bots) do if valid(bt.pawn) then pcall(function() bt.pawn:K2_DestroyActor() end) end end
    GF.bots = {}; GF.botSet = {}
end

-- bots stand still (scripted moves on Mover bodies crashed the game) and strike a random pose now and then
local function tickBots()
    for _, bt in ipairs(GF.bots) do
        local b = bt.pawn
        if valid(b) and not GF.dead[addr(b)] then
            bt.t = (bt.t or math.random(5, 15)) - 1
            if bt.t <= 0 then
                bt.t = math.random(10, 25)
                local m = randomPose()
                if valid(m) then pcall(function()
                    local mesh = b.Mesh; local ai = valid(mesh) and mesh:GetAnimInstance()
                    if valid(ai) then ai:Montage_Play(m, 1.0, 0, 0.0, true) end
                end) end
            end
        end
    end
end

-- ---------- host controls ----------
local BODY = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character.BP_FirstPersonCharacter_cLeon_Character_C"
-- the body a player hides in. In a match the game spawns its own hiding class for the board's mode
-- and size (e.g. Survivor_Default_Cube_1point7): use the class of a hider already on the map with
-- the same size, then the picked class; a hunter's pick can be a hunter class, never use that.
local function bodyClass(ps)
    local main = 0; pcall(function() main = gameState().MainGamePhase end)
    if main == 0 then return StaticFindObject(BODY) end          -- lobby: everybody wears the lobby body
    local cls; pcall(function() cls = ps.CurrentBodyClass end)
    local pick = valid(cls) and cls:GetFName():ToString() or ""
    if isHunterName(pick) then pick = "" end
    local key = sizeKey(ps)
    local any
    for _, c in ipairs(FindAllOf(CLEON_CHAR) or {}) do
        if valid(c) and not isHunter(c) then
            local k = c:GetClass()
            local n = k:GetFName():ToString()
            if n:find("_Survivor_", 1, true) then
                if key and n:find(key, 1, true) then return k end
                any = any or k
            end
        end
    end
    if pick ~= "" then return cls end
    return any or StaticFindObject(BODY)
end
GF.bodyClass = bodyClass
-- a player's normal body (the size they picked) instead of their gun body
local function spawnBodyFor(pc, old, start, again)
    local l, r = locOf(old), {Yaw = 0}
    pcall(function() r = old:K2_GetActorRotation() end)
    if start then l, r = start, {Yaw = start.yaw or 0} end
    if not l then return end
    local b
    pcall(function() b = old:GetWorld():SpawnActor(bodyClass(pc.PlayerState), {X = l.X, Y = l.Y, Z = l.Z + 60}, {Pitch = 0, Yaw = r.Yaw, Roll = 0}) end)
    if not valid(b) then log("body spawn failed") return end
    local want = locOf(b)
    pcall(function() old:K2_DestroyActor() end)
    pcall(function() pc:Possess(b) end)
    pcall(function() b:FlushNetDormancy() end)
    if start then
        watchBody(b, want, "hiding body", (not again) and function()
            if valid(pc) and valid(b) and valid(pc.Pawn) and addr(pc.Pawn) == addr(b) and GF.phase == HIDE then spawnBodyFor(pc, b, start, true) end
        end or nil)
    end
    return b
end

-- hide phase: everybody in the normal body; gun bodies (the game's hunters in the lobby) get one on the map
local function bodyAll(spread)
    local taken = {}
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local pawn = pc.Pawn
        if valid(pawn) and not GF.dead[addr(pawn)] then
            local l = locOf(pawn)
            local s = (spread or isHunter(pawn) and l and GF.InLobby(l)) and pickSpawn(taken) or nil
            if isHunter(pawn) then
                spawnBodyFor(pc, pawn, s)
            elseif s then
                pcall(function() pawn:K2_SetActorLocation({X = s.X, Y = s.Y, Z = s.Z + 60}, false, {}, true) end)
            end
            if s then taken[#taken + 1] = s end
        end
    end
end
GF.bodyAll = bodyAll

-- fight phase: every normal body becomes a gun body where it stands. The old body stays, hidden
-- and frozen, owned by the gun body: every machine dresses the gun body in its paint textures.
GF.husks = GF.husks or {}
-- the emote a body is playing right now (R while hiding), with how far it got
local function activeEmote(pawn)
    local m, pos
    pcall(function()
        local mesh = pawn.Mesh
        if not valid(mesh) then return end
        local ai = mesh:GetAnimInstance()
        if not valid(ai) then return end
        m = ai:GetCurrentActiveMontage()
        if valid(m) then pos = ai:Montage_GetPosition(m) end
    end)
    if valid(m) and not m:GetFName():ToString():lower():find("gun", 1, true) then return m, pos end
end
local function armOne(pc, pawn)
    local ps; pcall(function() ps = pc.PlayerState end)
    local shape
    if isHunter(pawn) then                                -- a game hunter still in the lobby: the size it picked
        local k = valid(ps) and sizeKey(ps)
        shape = GF.matchRound and (k and SHAPES[k] or SHAPES["1point0"]) or LOBBY_SHAPE
    else shape = shapeOfBody(pawn) end
    local l = locOf(pawn)
    local s = (l and GF.matchRound and GF.InLobby(l)) and pickSpawn() or nil
    local r = {Yaw = 0}; pcall(function() r = pawn:K2_GetActorRotation() end)
    local em, emPos = activeEmote(pawn)
    pcall(function() pawn:SetActorEnableCollision(false) end)
    local h = spawnHunterAt(pawn:GetWorld(), s, l or {X = 0, Y = 0, Z = 0}, r, shape)
    if not valid(h) then pcall(function() pawn:SetActorEnableCollision(true) end); log("arm failed"); return end
    makeLoud(h)
    pcall(function() pc:Possess(h) end)
    local got = false
    pcall(function() local p2 = pc.Pawn; got = valid(p2) and addr(p2) == addr(h) end)
    if not got then
        log("arm: possess failed for " .. pc:GetFName():ToString())
        pcall(function() h:K2_DestroyActor() end)
        pcall(function() pawn:SetActorEnableCollision(true) end)
        GF.armFail[addr(pc)] = msNow() + 5000
        return nil
    end
    pcall(function() h:FlushNetDormancy() end)
    if s then watchBody(h, locOf(h), "gun body") end
    -- still holding a pose from the hide phase: keep holding it in the gun body until they shoot
    if em and not s then
        playMontage(h, em)
        if emPos then pcall(function() local ai = h.Mesh:GetAnimInstance(); if valid(ai) then ai:Montage_SetPosition(em, emPos) end end) end
        if GF.debug then log("pose kept " .. em:GetFName():ToString()) end
    end
    if s then
        pcall(function() pawn:K2_DestroyActor() end)        -- came from the lobby: nothing to keep
    else
        pcall(function()
            pawn:SetActorHiddenInGame(true); pawn.CustomTimeDilation = 0
            pawn.bAlwaysRelevant = true; pawn:SetOwner(h)
        end)
        GF.husks[#GF.husks + 1] = pawn
    end
    return h
end
function GF.ArmAll()
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local pawn = pc.Pawn
        if valid(pawn) and not isGunBody(pawn) and not isSpectator(pawn) then armOne(pc, pawn) end
    end
end
function GF.ClearHusks()
    for _, b in ipairs(GF.husks) do if valid(b) then pcall(function() b:K2_DestroyActor() end) end end
    GF.husks = {}
end

-- times come from the game's own board: Hunter Wait Time = hide, Search Time = fight
local function boardTimes(match)
    local gm = gameMode()
    pcall(function()
        -- match: what is left of the game's running hide count; lobby: the board's setting (the count a
        -- finished match left behind is not it)
        local hide = match and gm.HunterWaitTime or nil
        if not hide or hide <= 0 then hide = gm.HunterWaitTimeDefault end
        local fight = gm.TimerDefault
        if hide and hide > 0 then GF.cfg.hideSec = math.floor(hide) end
        if fight and fight > 0 then GF.cfg.fightSec = math.floor(fight) end
    end)
end

-- host, during a match round: the game's own clock shows our countdown and never runs out under us
local function driveGameClock()
    if not GF.matchRound or (GF.phase ~= HIDE and GF.phase ~= FIGHT) then return end
    local gm, gs = gameMode(), gameState()
    if not (gm and gs) then return end
    local left = math.max(0, math.ceil(GF.phaseEnd - now()))
    local total = GF.phase == HIDE and GF.cfg.hideSec or GF.cfg.fightSec
    -- the game counts its hide time in HunterWaitTime (phase 1) and the search in CurrentTimer (phase 2):
    -- hold whichever is running above zero so the game never moves on while our round is going
    pcall(function()
        local main = gs.MainGamePhase
        -- the game ended the match by itself (the hunter left, ...): end our round with it instead of
        -- holding its result screen open and re-arming the spectators it makes
        if (GF.phase == FIGHT or GF.phase == HIDE) and main ~= 1 and main ~= 2 then
            log("game ended the match (phase " .. tostring(main) .. "): round over")
            GF.held = nil
            GF.EndRound()
            return
        end
        local cur
        if main == 1 then cur = gm.HunterWaitTime elseif main == 2 then cur = gm.CurrentTimer elseif main == 3 then cur = gm.CheckAnswersTime end
        -- the game skipped ahead (everybody pressed Y): while hiding that starts the fight; while fighting it is ignored
        -- (the phase change only: a 2 s hitch lowers the count by itself and looked like a vote)
        if GF.held and main ~= GF.held.main and GF.phase == HIDE then
            GF.held = nil
            log("skip vote: fight now")
            GF.phaseEnd = now()
            GF.advanceRound()
            return
        end
        -- hold the running count at what is left (at least 1: below 0 the game ends its phase). The game
        -- shows it once a second with its own setter, which replicates (push model); a plain property
        -- write showed on the host only, so the friends' clock jumped between our time and the game's
        local v = math.max(left, 1)
        if main == 1 then gm.HunterWaitTime = v elseif main == 2 then gm.CurrentTimer = v elseif main == 3 then gm.CheckAnswersTime = v end
        GF.held = {main = main, v = v}
        -- fight inside the game's hide phase: its skip vote (Y) would start its search (fresh bodies,
        -- the dead back in the game): closed, as the game closes it itself (-1)
        if GF.phase == FIGHT and main == 1 and (gs.MOUEEYO or -1) >= 0 then gs.MOUEEYO = -1 end
        local key = GF.round .. ":" .. GF.phase
        if GF.clockMax ~= key then GF.clockMax = key; gs:SetMaxTimerTime(total) end
        if GF.clockLeft ~= left then GF.clockLeft = left; gs:SetTimerNumber(left) end
        -- fight while the game still counts its hide time: show the game's "Search Time" caption
        -- (the setter also refreshes the host's own screen; clients get it by replication)
        if GF.phase == FIGHT and main == 1 and GF.fightText ~= GF.round then
            gs:SetTimerTextIndex(GF.cfg.fightTextIndex or 2)
            GF.fightText = GF.round
        end
    end)
end

function GF.StartRound(match)
    GF.round = (GF.round or 0) + 1
    local r = GF.round
    GF.matchRound = match and true or false
    GF.crumbs = {}
    GF.maxAlive = 0
    pcall(function() GF.clearOut() end)              -- defined further down
    GF.hp = {}; GF.track = {}; GF.lowSince = nil
    GF.bomb = nil
    boardTimes(match)
    if not GF.matchRound then bodyAll(true)          -- lobby round: spread out; match: the game placed everybody
    else                                              -- except its hunter, still in the lobby: on the map now
        local taken = {}
        for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
            local p = pc.Pawn
            local l = valid(p) and not GF.dead[addr(p)] and isHunter(p) and locOf(p)
            if l and GF.InLobby(l) then
                local s = pickSpawn(taken)
                if s and spawnBodyFor(pc, p, s) then taken[#taken + 1] = s; log("body for " .. pc:GetFName():ToString() .. " (start)") end
            end
        end
    end
    GF.cfg.enabled = true
    if GF.kind == KIND_TEAM then teamAssign() end
    broadcastPhase(HIDE, GF.cfg.hideSec)
    log("round " .. r .. (match and " (match)" or " (lobby)") .. " " .. (KIND_NAMES[GF.kind] or "?") .. " start, hide " .. GF.cfg.hideSec .. " fight " .. GF.cfg.fightSec)
    GF.held = nil
end

-- host: move the round on when its time is up
local function advanceRound()
    if GF.sending then return end                     -- a phase message is on its way
    if GF.phase == HIDE and now() >= GF.phaseEnd then
        GF.ArmAll()
        GF.bomb = GF.kind == KIND_BOMB and {nextMs = msNow() + 4000} or nil     -- the first bomb a moment after the guns
        broadcastPhase(FIGHT, GF.cfg.fightSec)
    elseif GF.phase == FIGHT and now() >= GF.phaseEnd then GF.EndRound() end
end
GF.advanceRound = advanceRound
function GF.EndRound()
    local r = GF.round
    local endSec = GF.matchRound and 35 or GF.cfg.endSec
    broadcastPhase(ENDP, endSec)
    GF.cfg.enabled = false
    GF.held = nil
    GF.bomb = nil
    -- match: let the game's clock run out so the game finishes its own way (results, back to the lobby)
    if GF.matchRound then
        local gm, gs = gameMode(), gameState()
        pcall(function()
            local main = gs.MainGamePhase
            if main == 1 then gm.HunterWaitTime = 1 elseif main == 2 then gm.CurrentTimer = 1 elseif main == 3 then gm.CheckAnswersTime = 1 end
            gs:SetTimerNumber(0); GF.clockLeft = 0
        end)
    end
    later(endSec * 1000, function()
        if GF.round == r and (GF.phase == ENDP or GF.phase == IDLE) and not GF.matchRound then
            broadcastPhase(IDLE, 0)
            later(2500, function() if GF.round == r and GF.phase == IDLE then GF.DisarmAll() end end)
        end
    end)
end

local function amHost()
    local pc = localPC()
    return valid(pc) and isServer(pc)
end

function GF.Toggle()
    if not GF.modeOn or not amHost() then return end
    if GF.phase == IDLE then
        local main; pcall(function() main = gameState().MainGamePhase end)
        if main and main ~= 0 then return end          -- the game's match is on: it starts our round itself
        GF.StartRound(false)
    elseif GF.phase == HIDE or GF.phase == FIGHT then GF.EndRound() end
end

-- host: everybody back to the body they picked (normal game)
-- round over: players watching (or still lying dead) get their normal body back, the dead bodies go
local function clearOut()
    local taken = {}
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local pawn; pcall(function() pawn = pc.Pawn end)
        local dead = valid(pawn) and GF.dead[addr(pawn)]
        if isSpectator(pawn) or dead or not valid(pawn) then
            local s = pickSpawn(taken)
            local me = localPC()
            if s and valid(me) then
                local b
                pcall(function() b = me:GetWorld():SpawnActor(bodyClass(pc.PlayerState), {X = s.X, Y = s.Y, Z = s.Z + 60}, {Pitch = 0, Yaw = s.yaw or 0, Roll = 0}) end)
                if valid(b) then
                    taken[#taken + 1] = s
                    if valid(pawn) then pcall(function() pawn:K2_DestroyActor() end) end
                    pcall(function() pc:Possess(b) end)
                    pcall(function() b:FlushNetDormancy() end)
                    log("back in a body: " .. pc:GetFName():ToString())
                end
            end
        end
    end
    for _, c in ipairs(GF.corpses) do if valid(c) then pcall(function() c:K2_DestroyActor() end) end end
    GF.corpses = {}; GF.dead = {}; GF.hp = {}
end
GF.clearOut = clearOut

function GF.DisarmAll()
    if not amHost() then return end
    pcall(clearOut)
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        local pawn = pc.Pawn
        if isGunBody(pawn) then spawnBodyFor(pc, pawn, nil) end
    end
    GF.ClearHusks()
    GF.DropAnchor()
end

function GF.SetMode(on, kind)
    local pc = localPC()
    if not (valid(pc) and isServer(pc)) then return end
    kind = kind or GF.kind or KIND_GUN
    local was = GF.modeOn and true or false
    if (on and true or false) == was and (not on or kind == GF.kind) then return end
    GF.modeMsgUntil = now() + 4
    if not on then
        GF.round = (GF.round or 0) + 1          -- cancels pending round timers
        GF.cfg.enabled = false
        broadcastPhase(MODEOFF, 0)               -- the carrier must live until the message is out
        GF.modeOn = false; GF.phase = IDLE
        later(2500, function() if not GF.modeOn then GF.ClearBots(); GF.DisarmAll() end end)
        saveMode(false)
        log("mod OFF")
    else
        -- another mod mode while a round of the old one runs: that round is over first
        if was and (GF.phase == HIDE or GF.phase == FIGHT) then GF.EndRound() end
        GF.kind = kind
        GF.modeOn = true
        if GF.phase == IDLE then
            broadcastPhase(IDLE, 0)                  -- every machine shows the new mode
            later(4000, function() if GF.phase == IDLE then GF.DropAnchor() end end)
        end
        saveMode(true, kind)
        log("mod ON: " .. (KIND_NAMES[kind] or "?"))
    end
end

-- ---------- the PLAY board: "Gunfight" is a 6th Game Mode ----------
-- The game only knows modes 0-4, so underneath it stays Basic (1); the board shows Gunfight while
-- the mod is on. Picking any other mode turns the mod off (normal game).
local GUN_IDX = 5
-- ONE entry only: appending 3 entries (Gunfight, Paint Bomb, Color War) crashed the game ~1 s after
-- the board opened (v14 test, no dump). The entry is named after the mod's mode; the arrows step
-- through the three in place (right past the entry = the next mode, left = the one before), then on
-- to the game's own modes.
local MODE_NAMES = {"Gunfight", "Paint Bomb", "Color War"}
local function nameEntry(b, kind)
    if GF.entryKind == kind and GF.entryPanel == GF.panel then return end
    b.StringOptions[GUN_IDX + 1] = FText(MODE_NAMES[kind + 1] or "Gunfight")
    GF.entryKind, GF.entryPanel = kind, GF.panel
end
local MODE_FN = "BndEvt__WBP_cLeonGameSettings_WBP_NavOptionBox_GameMode_K2Node_ComponentBoundEvent_5_OnValueChangedEvent__DelegateSignature"
-- the open settings panel and its Game Mode box. Every opening builds a new panel; old ones stay
-- around hidden, so only the one in the viewport counts.
local function modeBox()
    for _, w in ipairs(FindAllOf("WBP_cLeonGameSettings_C") or {}) do
        local b, shown; pcall(function() b = w.WBP_NavOptionBox_GameMode; shown = w:IsInViewport() end)
        if shown and valid(w) and valid(b) then return w, b end
    end
    return nil
end
-- show the mod's mode with Basic's rows: run the game's own mode handler on Basic (rows + real mode
-- Basic), then put the box on the mod's entry without firing an event
local function showMode(w, b, runBasic)
    if runBasic then
        b.OptionIndex = 1
        w[MODE_FN](w)
    end
    b.OptionIndex = GUN_IDX
    b:Update(false)
    pcall(function() b:UpdateUnderBoxColor() end)   -- the dot under the mode name: the mod's one
end
-- Never touch CompressOptionTexts/UpdateOptions: rebuilding the box with 6 entries crashes the
-- game. Appending to StringOptions only is safe. A newly opened board is filled in by the game
-- (it restores the last pick, clamped to its 5 modes, and may switch the real mode with it), so
-- the mod waits for it to settle, then decides what shows; after that only a change of the box
-- value is a player's pick.
local function boardTick(host)
    if GF.flags.noboard then return end
    local w, b = modeBox()
    if not b then GF.panel = nil; return end
    local a = addr(w)
    if GF.panel ~= a then GF.panel = a; GF.panelWait = 3; GF.panelIdx = nil; return end
    if GF.panelWait > 0 then GF.panelWait = GF.panelWait - 1; return end   -- ~1 s (300 ms ticks)
    local n = #b.StringOptions
    if n == GUN_IDX then
        local k = GF.modeOn and (GF.kind or 0) or 0
        b.StringOptions[n + 1] = FText(MODE_NAMES[k + 1] or "Gunfight")
        GF.entryKind, GF.entryPanel = k, GF.panel
        -- the arrows go round (right past the last entry = the first): stepping through the mod's modes needs it
        pcall(function() if not b.bLoopOptions then b.bLoopOptions = true end end)
        -- one dot per entry under the name (the game's own AddUnderBars: rebuilds them from StringOptions)
        pcall(function() b:AddUnderBars() end)
    elseif n < GUN_IDX then return end
    local idx = b.OptionIndex
    if GF.panelIdx == nil then
        if GF.modeOn then showMode(w, b, host) end
        GF.panelIdx = b.OptionIndex
    elseif idx ~= GF.panelIdx then
        local prev = GF.panelIdx
        if host then
            local last = #MODE_NAMES - 1
            local k
            if idx == GUN_IDX then                        -- onto the entry: from the left = the first mode, round from Basic = the last
                if prev == 0 then k = last elseif prev == GUN_IDX - 1 then k = 0 else k = GF.kind or 0 end
            elseif prev == GUN_IDX and idx == 0 and GF.modeOn and (GF.kind or 0) < last then
                k = (GF.kind or 0) + 1                    -- right on a mod mode: the next one
            elseif prev == GUN_IDX and idx == GUN_IDX - 1 and GF.modeOn and (GF.kind or 0) > 0 then
                k = (GF.kind or 0) - 1                    -- left on a mod mode: the one before
            end
            if k then
                GF.SetMode(true, k)
                nameEntry(b, k)
                showMode(w, b, true)
            else GF.SetMode(false) end                                   -- the game already applied it
        end
        GF.panelIdx = b.OptionIndex
    end
    if host then
        local m; pcall(function() m = gameState().GameMode end)
        if m and m > 4 then pcall(function() gameMode():SetGameModeIndex(1) end) end
    end
end
GF.boardTick = boardTick

-- ---------- loop (every machine) ----------
-- host: start our round when the game's match starts (after Play -> map -> Start Game), clean up
-- when the game is back in the lobby
local function followMatch()
    local gs = gameState(); if not gs then return end
    local main; pcall(function() main = gs.MainGamePhase end)
    if main == nil then return end
    local prev = GF.lastMain
    GF.lastMain = main
    if main == 1 and prev ~= 1 and GF.modeOn and GF.phase ~= HIDE and GF.phase ~= FIGHT then   -- an old end banner may still show
        -- the game puts the hiders on the map a moment after the phase flips: start as soon as one is
        -- there (at most 6 s). The anchor now, so the hide message can go out at once.
        GF.matchPending = msNow() + 6000
        pcall(ensureAnchor)
    elseif main == 2 and GF.matchRound and GF.phase == ENDP and GF.searchSkipped ~= GF.round then
        -- our round is over: skip the search. Once only: writing 1 on every tick held the game's
        -- clock at 1 for the whole end screen (~36 s) before it moved on.
        GF.searchSkipped = GF.round
        pcall(function() local gm = gameMode(); if gm.CurrentTimer > 1 then gm.CurrentTimer = 1 end end)
    elseif main == 0 and prev and prev ~= 0 and GF.matchRound then
        if GF.phase == HIDE or GF.phase == FIGHT then GF.EndRound() end
        GF.matchRound = false
        local r = GF.round
        later(1500, function()
            if GF.round == r and GF.phase ~= HIDE and GF.phase ~= FIGHT then
                GF.ClearBots()
                broadcastPhase(IDLE, 0)                       -- end banner off on every machine
                later(2500, function() if GF.round == r and GF.phase ~= HIDE and GF.phase ~= FIGHT then GF.DisarmAll() end end)
            end
        end)
    end
end

local function startPendingMatch(main)
    if not GF.matchPending then return end
    if main ~= 1 or not GF.modeOn or GF.phase == HIDE or GF.phase == FIGHT then GF.matchPending = nil; return end
    if GF.sending then return end
    if mapCenter() or msNow() >= GF.matchPending then GF.matchPending = nil; GF.StartRound(true) end
end

function GF.Tick()
    local pc = localPC()
    GF.amServer = valid(pc) and isServer(pc) or false
    -- phase messages ride on a gun body; when none is left (back in the lobby) the end screen times out
    -- locally (the host later: its own end timer sends the lobby phase and gives the bodies back)
    if GF.phase == ENDP and now() > GF.phaseEnd + (GF.amServer and 8 or 1) then setPhaseLocal(IDLE, 0) end
    if (GF.phase == HIDE or GF.phase == FIGHT) and GF.amServer then pcall(GF.advanceRound) end
    local pawn = valid(pc) and pc.Pawn or nil
    if not valid(pawn) then pawn = nil end
    -- level travel: forget everything tied to the old world and wait ~3 s before touching the new one
    local world; pcall(function() world = addr(pc:GetWorld()) end)
    if not world then GF.settle = 0; return end
    -- no body in the same world (shot dead, a moment before watching): carry on, the host runs the round
    if not pawn and world ~= GF.worldAddr then GF.settle = 0; return end
    if world ~= GF.worldAddr then
        GF.worldAddr = world; GF.settle = 0
        GF.hud = nil; GF.lastPawn = nil; GF.gunHidden = {}; GF.ammoSaved = {}; GF.bots = {}; GF.botSet = {}
        GF.linked = {}; GF.husks = {}; GF.loud = {}; GF.relays = {}; GF.sending = nil; GF.anchor = nil; GF.shapes = {}
        -- a new world = joined or left a room (matches run in the lobby's world). Nothing from the old
        -- room may carry over: a client that left mid-round would keep hiding everybody, and someone
        -- who hosted Gunfight would show it in a friend's normal room. Clients turn on again from the
        -- host's messages; a host re-reads mode.txt.
        GF.round = (GF.round or 0) + 1            -- cancels pending round timers
        GF.phase = IDLE; GF.phaseEnd = 0; GF.matchClock = false; GF.kills = {}; GF.hits = {}
        GF.dead = {}; GF.corpses = {}; GF.hp = {}; GF.held = nil; GF.matchPending = nil; GF.wheel = nil
        GF.lowSince = nil; GF.maxAlive = 0; GF.track = {}; GF.armFail = {}; GF.ptCache = nil; GF.nextAnchor = nil
        GF.modeOn = false; GF.hostDecided = nil; GF.lastMain = nil; GF.panel = nil; GF.fightText = nil
        GF.bomb = nil; GF.bombState = 0; GF.bombKey = 0; GF.teams = {}; GF.hostTeams = {}; GF.botTeam = {}
        GF.teamMarked = {}; GF.teamCount = nil; GF.gunVis = {}; GF.npHidden = {}
        return
    end
    GF.settle = (GF.settle or 0) + 1
    if GF.settle < 10 then return end
    if GF.modeOn and isServer(pc) then
        pcall(followMatch)
        pcall(function() startPendingMatch(gameState().MainGamePhase) end)
        pcall(driveGameClock)
        if GF.phase ~= IDLE then pcall(renewAnchor) end
        if (GF.phase == HIDE or GF.phase == FIGHT) and not valid(GF.anchor) then ensureAnchor() end
    end
    if next(GF.pending) and pawn then
        local inRoom = false
        pcall(function() inRoom = pawn:GetClass():GetFName():ToString():find("cLeon", 1, true) ~= nil end)
        if inRoom then retryHooks() end
    end
    pcall(GF.boardTick, isServer(pc))
    GF.checkUpdate()
    -- the host (owns the server) starts with the remembered board choice
    if GF.hostDecided == nil and valid(pc) and isServer(pc) and valid(pawn)
        and pawn:GetClass():GetFName():ToString():find("cLeon_Character", 1, true) then
        GF.hostDecided = true; GF.modeOn, GF.kind = savedMode()
    end
    if isGunBody(pawn) and GF.lastPawn ~= addr(pawn) then
        GF.lastPawn = addr(pawn)
        GF.dance = nil; GF.posing = nil
        GF.viewUntil = msNow() + 1500          -- the game may flip the camera right after a spawn
        GF.adoptUntil = msNow() + 3000         -- a pose held over from hiding arrives a moment later
    elseif not isGunBody(pawn) then GF.lastPawn = nil end
    if isGunBody(pawn) then
        -- a gun body never paints (F flips the camera and the cursor): close it straight away
        if GF.phase ~= IDLE then pcall(function() if pawn.IsPaintMode then pawn:PaintModeCancel() end end) end
        -- a pose held over from the hide phase: keep holding it, third person, until the first shot
        if GF.phase == FIGHT and not GF.dance and not GF.posing and GF.adoptUntil and msNow() < GF.adoptUntil then
            local m = activeEmote(pawn)
            if m then GF.dance = {pawn = pawn, m = m, view = true}; GF.adoptUntil = nil; setView(pawn, "TPS"); poseCamera(pawn) end
        end
        -- the camera is set when the body or the phase changes; after that it is the player's
        -- (right mouse switches first/third person; forcing it every tick fought that)
        if GF.viewUntil and msNow() < GF.viewUntil and not (GF.dance and GF.dance.view) then
            if GF.phase == HIDE or GF.cfg.forceTps then setView(pawn, "TPS") elseif GF.phase == FIGHT then setView(pawn, "FPS") end
        end
        if not canShootNow(pawn) then setGunVisible(pawn, false); setAmmo(pawn, false)
        elseif not GF.posing and (GF.gunHidden[addr(pawn)] or GF.ammoSaved[addr(pawn)] ~= nil) then setGunVisible(pawn, true); setAmmo(pawn, true) end
    end
    -- host: nobody fires during the hide phase (Paint Bomb: nobody but the bomb holder)
    if GF.amServer and (GF.phase ~= IDLE or next(GF.ammoSaved)) then
        local myA = pawn and addr(pawn)
        local posingA = GF.posing and valid(GF.posing.pawn) and addr(GF.posing.pawn)
        for _, h in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
            local a = valid(h) and addr(h)
            if a and a ~= myA and not GF.relays[a] then
                if not canShootNow(h) then setAmmo(h, false)
                elseif GF.ammoSaved[a] ~= nil and a ~= posingA then setAmmo(h, true) end
            end
        end
    end
    local alive = {}
    local track = GF.amServer and GF.phase == FIGHT
    local t = msNow()
    for _, h in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
        if valid(h) then
            if GF.phase ~= IDLE then applySize(h) end
            local a = addr(h)
            alive[a] = true
            if GF.npHidden[a] ~= true then
                if hasPS(h) then GF.npHidden[a] = nil
                elseif not GF.npHidden[a] then GF.npHidden[a] = t
                elseif t - GF.npHidden[a] > 3000 then setNameplates(h, false); GF.npHidden[a] = true end
            end
            -- host: how fast each gun body moves (for the lag check of a hit); a jump (new body) is not a move
            if track then
                local l, tr = locOf(h), GF.track[a]
                if l then
                    local v
                    if tr and t > tr.t then
                        local k = 1000 / (t - tr.t)
                        v = {X = (l.X - tr.l.X) * k, Y = (l.Y - tr.l.Y) * k, Z = (l.Z - tr.l.Z) * k}
                        local sp = v.X * v.X + v.Y * v.Y + v.Z * v.Z
                        if sp > 1500 * 1500 or sp < 50 * 50 then v = nil end
                    end
                    GF.track[a] = {l = l, t = t, v = v}
                end
            end
        end
    end
    for a in pairs(GF.hits) do if not alive[a] then GF.hits[a] = nil end end
    for a in pairs(GF.track) do if not alive[a] then GF.track[a] = nil end end
    for a in pairs(GF.gunHidden) do if not alive[a] then GF.gunHidden[a] = nil end end
    for a in pairs(GF.npHidden) do if not alive[a] then GF.npHidden[a] = nil end end
    for a in pairs(GF.ammoSaved) do if not alive[a] then GF.ammoSaved[a] = nil end end
    -- Paint Bomb: only the holder's gun shows (every machine, the other bodies; mine is above)
    if GF.kind == KIND_BOMB or next(GF.gunVis) then
        local myA = pawn and addr(pawn)
        for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
            local a = valid(c) and addr(c)
            if a and a ~= myA and not GF.relays[a] then
                local show = not (GF.kind == KIND_BOMB and GF.phase == FIGHT) or bombHolds(c)
                if show then
                    if GF.gunVis[a] == false then setGunVisible(c, true); GF.gunVis[a] = nil end
                elseif GF.gunVis[a] ~= false then setGunVisible(c, false); GF.gunVis[a] = false end
            end
        end
        for a in pairs(GF.gunVis) do if not alive[a] then GF.gunVis[a] = nil end end
    end
    updateVisibility(pawn)
    if GF.phase == FIGHT or GF.phase == ENDP then linkHusks() elseif GF.phase == IDLE and next(GF.linked) then GF.linked = {} end
    updateHud(pawn, pc)
    -- every machine, mod rooms: back in a body (a match ended while I was watching) but the game's
    -- "Spectating" bar is still on screen: take it off (the game leaves it when its match ends early)
    if GF.modeOn and valid(pawn) and not isSpectator(pawn) and msNow() >= (GF.specUiAt or 0) then
        GF.specUiAt = msNow() + 1000
        for _, w in ipairs(FindAllOf("WBP_Spectate_cLeon_C") or {}) do
            if valid(w) then pcall(function() if w:IsInViewport() then w:RemoveFromParent(); log("spectate bar removed") end end) end
        end
    end
    if #GF.bots > 0 then tickBots() end
    GF.crumbTick = (GF.crumbTick or 0) + 1
    if GF.phase ~= IDLE and GF.crumbTick % 10 == 0 and GF.amServer then recordCrumbs() end
    -- host: the fight is over when one is left standing (counted once two or more were in it)
    if GF.cfg.enabled and GF.phase == FIGHT and not GF.sending and GF.amServer and GF.kind ~= KIND_TEAM then
        -- in = any player with a body that is not out (one still being armed counts too)
        local n = 0
        for _, c in ipairs(FindAllOf("PlayerController") or {}) do
            local p; pcall(function() p = c.Pawn end)
            if valid(p) and not isSpectator(p) and not GF.dead[addr(p)] then n = n + 1 end
        end
        for _, bt in ipairs(GF.bots) do if valid(bt.pawn) and not GF.dead[addr(bt.pawn)] then n = n + 1 end end
        GF.maxAlive = math.max(GF.maxAlive or 0, n)
        if GF.maxAlive >= 2 and n <= 1 then
            -- held for a second, so a body being swapped can never end the fight
            GF.lowSince = GF.lowSince or msNow()
            if msNow() - GF.lowSince >= 1000 then
                GF.lowSince = nil
                log("one left standing: fight over")
                GF.EndRound()
            end
        else GF.lowSince = nil end
    end
    -- host, Color War: over when one colour has everybody (nobody is ever out)
    if GF.cfg.enabled and GF.phase == FIGHT and not GF.sending and GF.amServer and GF.kind == KIND_TEAM then
        local c = teamCounts()
        if c[1] + c[2] >= 1 and (c[1] == 0 or c[2] == 0) then
            GF.lowSince = GF.lowSince or msNow()
            if msNow() - GF.lowSince >= 1000 then
                GF.lowSince = nil
                log("one colour has everybody: fight over")
                GF.EndRound()
            end
        else GF.lowSince = nil end
    end
    -- host: the bomb and the teams
    if GF.cfg.enabled and GF.amServer and not GF.sending then
        if GF.kind == KIND_BOMB and GF.phase == FIGHT then
            local ok, e = pcall(bombTick); if not ok then log("bomb " .. tostring(e)) end
        elseif GF.kind == KIND_TEAM and (GF.phase == HIDE or GF.phase == FIGHT) then
            local ok, e = pcall(teamTick); if not ok then log("team " .. tostring(e)) end
        end
    end
    -- every machine: my teammates in my colour; the last 5 seconds of a bomb tick
    if GF.kind == KIND_TEAM and GF.phase == FIGHT then pcall(teamMarks, pawn) end
    if GF.kind == KIND_BOMB and GF.phase == FIGHT and GF.bombState == 1 then pcall(GF.bombClock, pawn) else GF.nextClick = nil end
    -- every machine: out and watching → follow somebody still in the fight, not the own dead body
    if isSpectator(pawn) and GF.phase == FIGHT and msNow() >= (GF.specCheck or 0) then
        GF.specCheck = msNow() + 700
        local t; pcall(function() t = pawn.SpectateTarget end)
        if not liveGunBody(t) then
            local pick, pickBot
            for _, c in ipairs(FindAllOf(HUNTER_SHORT) or {}) do
                if liveGunBody(c) then
                    if hasPS(c) then pick = pick or c else pickBot = pickBot or c end
                end
            end
            pick = pick or pickBot
            if pick then
                -- it needs a PlayerState (measured: with none it does nothing); bots have none: mine stands in
                local ps; pcall(function() ps = pick.PlayerState end)
                if not valid(ps) then pcall(function() ps = pc.PlayerState end) end
                pcall(function() pawn:SpectateTargetChange(ps, pick) end)
            end
        end
        -- watching a bot: the bar under the screen shows the PlayerState that stands in (mine) - say BOT
        local tg; pcall(function() tg = pawn.SpectateTarget end)
        if valid(tg) and not hasPS(tg) then
            for _, w in ipairs(FindAllOf("WBP_Spectate_cLeon_C") or {}) do
                if valid(w) then pcall(function()
                    local u = w.UserNameWidget
                    if w:IsInViewport() and valid(u) and u:GetText():ToString() ~= "BOT" then u:SetText(FText("BOT")) end
                end) end
            end
        end
    end
    -- host: hide = normal bodies, fight = gun bodies, also for anybody the game respawned
    if GF.cfg.enabled and GF.amServer then
        local arming = (GF.phase == FIGHT and not GF.sending) or (GF.sending and GF.sending.p == FIGHT)
        local hiding = GF.phase == HIDE and not GF.sending
        for _, c in ipairs(FindAllOf("PlayerController") or {}) do
            local p = c.Pawn
            if valid(p) and not GF.dead[addr(p)] and not isSpectator(p) then
                if arming and not isGunBody(p) and msNow() >= (GF.armFail[addr(c)] or 0) then
                    if armOne(c, p) then log("armed " .. c:GetFName():ToString()) end
                elseif hiding and isHunter(p) then
                    local l = locOf(p)
                    if spawnBodyFor(c, p, (l and GF.InLobby(l)) and pickSpawn() or nil) then log("body for " .. c:GetFName():ToString()) end
                end
            end
        end
    end
end

-- ---------- driver (v1 pattern: LoopAsync + ExecuteInGameThread, RegisterKeyBind) ----------
if not GF.loopStarted and not GF.flags.notick then
    GF.loopStarted = true
    LoopAsync(300, function()
        ExecuteInGameThread(function()
            local ok, e = pcall(GF.Tick)
            if not ok then GF.tickErr = (GF.tickErr or 0) + 1; if GF.tickErr < 5 then log("tick " .. tostring(e)) end end
        end)
        return false
    end)
end

local function bind(key, fn)
    pcall(function() RegisterKeyBind(key, function() ExecuteInGameThread(function()
        local ok, e = pcall(fn)
        if not ok then log("key " .. tostring(e)) end
    end) end) end)
end
if not GF.keysV3 and not GF.flags.nokeys then
    GF.keysV3 = true
    bind(Key.F7, function() GF.Toggle() end)
    bind(Key.F8, function() if GF.modeOn and amHost() then GF.ArmAll() end end)
    bind(Key.F9, function() GF.AddBots(2) end)

    -- test only (word "test" in gf_flags.txt): F6 = the host dies, to check the respawn
    if GF.flags.test then
        -- F6 = the host takes a hit (two kill), through the real hit path; F5 = the host hits the nearest bot
        bind(Key.F6, function()
            local pc = localPC(); local p = pc and pc.Pawn
            if isGunBody(p) and isServer(p) and GF.phase == FIGHT and not GF.dead[addr(p)] then testSelf(p) end
        end)
        bind(Key.F5, function()
            local pc = localPC(); local p = pc and pc.Pawn
            if not (isGunBody(p) and isServer(p) and GF.phase == FIGHT) then return end
            if GF.kind == KIND_BOMB then testPass(); return end
            local l, best, bd = locOf(p), nil, nil
            for _, bt in ipairs(GF.bots) do
                local b = bt.pawn
                local bl = valid(b) and not GF.dead[addr(b)] and locOf(b)
                if bl and l and (not bd or d2(bl, l) < bd) then best, bd = b, d2(bl, l) end
            end
            if best then shotHit(p, best) end
        end)
    end
    bind(Key.E, function() GF.Pose() end)
    bind(Key.F, function()
        later(40, function()
            local pc = localPC(); local p = pc and pc.Pawn
            if isHunter(p) and GF.phase ~= IDLE then pcall(function() if p.IsPaintMode then p:PaintModeCancel() end end) end
        end)
    end)
    bind(Key.R, function() GF.OpenWheel() end)
    bind(Key.ONE, function() GF.WheelGoto(1) end)
    bind(Key.TWO, function() GF.WheelGoto(2) end)
    bind(Key.THREE, function() GF.WheelGoto(3) end)
    bind(Key.FOUR, function() GF.WheelGoto(4) end)
    bind(Key.FIVE, function() GF.WheelGoto(5) end)
    bind(Key.LEFT_MOUSE_BUTTON, function() GF.StopDance() end)
end
GF.Enable = function(on) if on then GF.StartRound() else GF.EndRound() end end

-- ---------- auto update ----------
-- update.ps1 (next to this mod) fetches a newer version from GitHub in the background; it takes
-- effect at the next game start. update_status.txt says what happened.
-- gf_spawn.dll starts it with no console window (loading the DLL is all it takes). os.execute is
-- only the fallback: it goes through cmd.exe, whose console (Windows Terminal on Windows 11) pops
-- up over the game for a moment. The DLL is never in the update list: Windows locks it while loaded.
if not GF.updateStarted and not GF.flags.noupdate then
    GF.updateStarted = true
    local dir = GF.dir:gsub("/", "\\"):gsub("\\+$", "")
    local f = io.open(dir .. "\\update.ps1", "r")
    if f then
        f:close()
        os.remove(dir .. "\\update_status.txt")
        if os.getenv("TEMP") then os.remove(os.getenv("TEMP") .. "\\MecchaGunfight_update_status.txt") end
        local how = "dll"
        local ok, r = pcall(package.loadlib, dir .. "\\gf_spawn.dll", "*")
        if not (ok and r) then
            how = "cmd"
            pcall(function()
                os.execute('cd /d "' .. dir .. '" && start "" /B powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File update.ps1')
            end)
        end
        log("update check started (" .. how .. ")")
        GF.updateWatch = os.time()
    end
end
function GF.checkUpdate()
    if not GF.updateWatch then return end
    if os.time() - GF.updateWatch > 180 then GF.updateWatch = nil; return end
    local f = io.open(GF.dir .. "update_status.txt", "r")
    if not f and os.getenv("TEMP") then f = io.open(os.getenv("TEMP") .. "\\MecchaGunfight_update_status.txt", "r") end
    if not f then return end
    local st = f:read("*l") or ""; f:close()
    GF.updateWatch = nil
    log("update: " .. st)
    if st:find("^updated") then GF.updateMsg = "GUNFIGHT MOD UPDATED - RESTART THE GAME"; GF.updateReady = tonumber(st:match("%d+"))
    elseif st:find("^nowrite") then GF.updateMsg = "GUNFIGHT MOD: UPDATE BLOCKED (NO WRITE ACCESS) - ASK THE HOST FOR THE NEW ZIP" end
end

log("loaded v19 (Paint Bomb: no fuse clock, a beep that speeds up, explosion sound and effect, fuse 13-15 s; Color War: everybody painted whole in their colour; v18: two guns in first person fixed: my third-person gun stays hidden there; v17: crash fix: no kept component objects; the game's font on the mod texts; bots without name tags; board dots; mode name bottom right; spectate bar off after a match, BOT when watching a bot; Color War board lists bots; v16: review fixes; v15: mode on the board arrows: Gunfight, Paint Bomb, Color War; mod version bottom left; v13: stability, shot dead = out, last one standing wins)")
