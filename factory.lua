-- factory: the base's decisions, with no peripheral access of its own.
--
-- Everything the base decides lives here: mining jobs (queue, sectors, stop),
-- stock rules that queue jobs, fleet targets that order new turtles, the
-- assembler's build steps, home slots for new turtles and code updates.
-- Storage, the clock, the code release and the installer disk are injected
-- (base.lua wires the real ones; the test harness wires fakes).
--
--   local F = factory.new(config, { storage = S, now = fn, dist = D,
--                                   writeInstall = fn(installCfg) })
--   reply = factory.handle(F, fromId, statusMessage)
--   factory.tick(F)            -- drain inputs, apply stock rules and fleet targets

local C = require("oreconf")
local production = require("production")
local recipes = require("recipes")
local homes = require("homes")
local oremap = require("oremap")
local defrag = require("defrag")

local M = {}

M.QTY = { 8, 16, 32, 64, 128, 256, 0 } -- job sizes on the monitor; 0 = no limit

local PERSIST = { "turtles", "queue", "nextJobId", "nextSector", "totals", "counted", "toolWants",
                  "orders", "nextOrderId", "homes", "nextHomeId", "buildSpot", "gpsWanted", "anchor", "ruleJobs", "lastFail", "failStreak",
                  "hammer", "tinyFuel", "craft", "nextCraftId", "crafted",
                  "saplings", "boneMeal", "dismantle", "scoutAuto", "scouted", "mineAuto", "minedLanes", "inspected", "floorY", "autoShare", "dim", "mobsOff" }

local CRAFT_PAUSE = 60      -- seconds without craft jobs after one failed

local BUILD_TIMEOUT = 600   -- seconds of assembler silence before a build is given up
local ARRIVE_TIMEOUT = 900  -- s a built turtle has to report in before its build is done again
local TURTLE_GONE = 7200    -- seconds unseen before a turtle stops counting for the fleet
local MAX_FAILS = 3         -- failed builds in a row before automatic ordering pauses

-- Default config: base.lua writes it to /factory.cfg on first start; edit it there.
M.DEFAULT_CONFIG = {
  -- Y of the assembler's build spot; new turtles' home slots are at this level
  build = { y = 64 },
  -- optional home slots, offsets from the build spot (east / north / up,
  -- negative = west / south / down) and the way the turtle faces at home (its
  -- chest is behind it). Usually not needed: homes come from `home <role>` on
  -- a turtle (GPS), the surveyor or `$home` in chat, and the monitor sets
  -- their role.
  homes = {
    miner = {},
    forester = {},
  },
  -- how many turtles of each kind to keep; missing ones get built when the
  -- parts are in storage
  fleet = { miner = 0, forester = 0 },
  -- keep at least `min` of an item in storage: queue a mining job when below
  rules = {
    -- { item = "minecraft:raw_iron", min = 256, job = { only = "iron", y = 16, quantity = 64 } },
  },
  forester = { sapling = "minecraft:oak_sapling", trees = 6, wait = 300 },
  -- furnaces, crafting turtle parts, ore doubling (see production.lua)
  production = production.DEFAULTS,
  -- lanes per job; sectors reuse lanes from 0 after maxLanes (bounds how far
  -- out miners go: maxLanes x 16 blocks to the right of their home)
  job = { lanes = 3, length = 64, maxLanes = 24 },
  -- check GitHub every 30 minutes and update the base (and so all turtles)
  autoUpdate = true,
}

-- The sapling a new forester gets: the first kind selected on the monitor,
-- else factory.cfg's forester.sapling.
local function buildSapling(F)
  return (F.saplings and F.saplings[1]) or F.cfg.forester.sapling
end

local function copy(t)
  if type(t) ~= "table" then return t end
  local c = {}
  for k, v in pairs(t) do c[k] = copy(v) end
  return c
end

-- Fill in settings missing from factory.cfg (older files, or sections with
-- only some keys) from the defaults, one level deep.
function M.withDefaults(config)
  for k, v in pairs(M.DEFAULT_CONFIG) do
    if config[k] == nil then
      config[k] = copy(v)
    elseif type(v) == "table" and type(config[k]) == "table" and #v == 0 then
      for k2, v2 in pairs(v) do if config[k][k2] == nil then config[k][k2] = copy(v2) end end
    end
  end
  return config
end

function M.new(config, deps)
  config = M.withDefaults(config)
  local first = C.PRESETS[1]
  local F = {
    cfg = config, deps = deps,
    sel = { ore = first.name, y = first.y, onlyThis = true, qty = 3 },
    turtles = {}, queue = {}, stopFor = {}, nextJobId = 1, nextSector = {},
    totals = {}, counted = {}, orders = {}, nextOrderId = 1, homes = {}, nextHomeId = 1,
    ruleJobs = {}, selected = nil, note = "Ready",
    hammer = config.production and config.production.hammer or false,
    craft = nil, nextCraftId = 1, crafted = {}, prod = { furnaces = 0, missing = {} },
    map = oremap.new(), -- (its own file: base.lua loads and saves it)
  }
  homes.import(F, F.cfg.homes)
  return F
end

function M.snapshot(F)
  local t = {}
  for _, k in ipairs(PERSIST) do t[k] = F[k] end
  return t
end

function M.restore(F, t)
  if type(t) == "table" then
    for _, k in ipairs(PERSIST) do if t[k] ~= nil then F[k] = t[k] end end
  end
  homes.import(F, F.cfg.homes, F.buildSpot) -- (no duplicates: same position = same home)
  if F.gpsWanted then F.cfg.fleet.gps = #C.GPS_POINTS end
  if F.anchor then -- $build in chat set the build spot's world Y
    local b = F.buildSpot or { x = 0, y = 0, z = 0 }
    F.cfg.build.y = F.anchor.wy + b.y
  end
end

-- Homes are stored relative to the survey's start (next to the base
-- computer); turtles get them relative to the build spot. Before a survey the
-- two are the same. When the build spot becomes known, homes registered in
-- the old frame (factory.cfg, by hand) move along.
function M.setBuildSpot(F, p)
  local old = F.buildSpot or { x = 0, y = 0, z = 0 }
  for _, h in ipairs(F.homes) do
    if h.source ~= "survey" then h.x, h.y, h.z = h.x + p.x - old.x, h.y + p.y - old.y, h.z + p.z - old.z end
  end
  -- the ore map was placed from homes in the old frame, some of which just
  -- moved and some (surveyed) didn't: no single shift is right, start over
  if p.x ~= old.x or p.y ~= old.y or p.z ~= old.z then
    F.map = oremap.new()
    F.mapDirty = true
  end
  F.buildSpot = { x = p.x, y = p.y, z = p.z }
end

-- A home as a turtle flying from the build spot needs it.
local function slotFor(F, h)
  local b = F.buildSpot or { x = 0, y = 0, z = 0 }
  local s = homes.slot(h)
  s.x, s.y, s.z = s.x - b.x, s.y - b.y, s.z - b.z
  return s
end

-- -------------------------------------------------------------------- GPS --
-- Four GPS host turtles at C.GPS_POINTS above the build spot, hosting in the
-- home frame. Asked for once (monitor), then kept like any fleet target.
-- Under a roof (the Nether's bedrock from Y 123: M.roofOf) all four go down
-- together, as far as needed, keeping their heights apart (live: a Nether
-- base at Y 119 put them at 139 and 145, in and above the roof). A point
-- that is solid rock (a cave) is the host's business: it hosts as close as
-- it gets, at where it is (travel.lua).
function M.wantGps(F)
  F.gpsWanted = true
  local b = F.buildSpot or { x = 0, y = 0, z = 0 }
  local shift, roof = 0, M.roofOf(F)
  if roof then
    local top = -math.huge
    for _, p in ipairs(C.GPS_POINTS) do top = math.max(top, p.y) end
    shift = math.min(0, (roof - 1) - (F.cfg.build.y + top)) -- (world Y of the highest, under the roof)
  end
  for _, p in ipairs(C.GPS_POINTS) do
    homes.add(F, { x = b.x + p.x, y = b.y + p.y + shift, z = b.z + p.z, facing = "north", role = "gps", source = "gps-point" })
  end
  F.cfg.fleet.gps = #C.GPS_POINTS
  F.note = "GPS: 4 host turtles ordered (iron turtle + compass + wireless modem each)"
end

-- Absolute Y of a home-frame y (factory.cfg build.y is the build spot's Y).
local function absY(F, y)
  local b = F.buildSpot or { x = 0, y = 0, z = 0 }
  return F.cfg.build.y + (y - b.y)
end

-- A turtle that knows its position (GPS) registers the spot it stands on as
-- a home for `role` and moves in.
local function registerHome(F, from, msg)
  local p = msg.home
  if type(p) ~= "table" or not p.x then return { type = "nohome" } end
  local h = homes.add(F, { x = p.x, y = p.y, z = p.z, facing = p.facing, source = "gps" })
  if h.owner and h.owner ~= from then
    return { type = "nohome", reason = "home lived in by " .. tostring(h.owner) }
  end
  homes.release(F, from)
  h.role, h.owner = msg.homeRole or h.role, from
  local who = F.turtles[from] and F.turtles[from].label or ("#" .. from)
  F.note = ("%s registered home %d (%s) at %d,%d,%d"):format(who, h.id, h.role, h.x, h.y, h.z)
  return { type = "registered", home = h.id, y = absY(F, h.y) }
end

-- ------------------------------------------------------------------ chat --
-- `$build` on the build spot ties the world to the home frame; `$home [role]`
-- registers the block at the player's HEAD (a player is 2 high: standing
-- next to a home's chest and modem, the head is where the turtle goes),
-- facing the way they look.
-- `pos` = { x, y, z, yaw } of the player in world coordinates (or nil).
local function facingOf(yaw)
  -- Minecraft yaw: 0 = south, 90 = west, 180 = north, 270 = east
  local i = math.floor(((yaw % 360) + 45) / 90) % 4
  return ({ [0] = "south", "west", "north", "east" })[i]
end

-- A Chat Box hears chat from the whole server, and this server's Player
-- Detector sees players in any dimension (playerDetMultiDimensional): with a
-- base in the overworld and one in the Nether, both hear "$home miner". Which
-- base it was said at is asked of the world: `here` = the player is within
-- CHAT_RANGE of this base's own Player Detector (isPlayerInRange: same
-- dimension as the detector, then the distance; checked in AP 0.8.2a). Not
-- here: another base's, silent (nil). here == nil (no detector): can't tell.
M.CHAT_RANGE = 128
function M.chatCommand(F, user, text, pos, here)
  local cmd, arg = tostring(text):match("^%$(%a+)%s*(%S*)")
  if not cmd then return nil end
  if here == false then return nil end
  -- said at this base (its own detector has the player near): the player's
  -- dimension is the base's (the scout levels start at its floor)
  if here and pos and type(pos.dim) == "string" then F.dim = pos.dim end
  cmd = cmd:lower()
  if cmd == "help" then
    return "$build (stand on the build spot), $home [miner|forester] (head where the turtle goes, look the way it should face), $homes, $removehome <id>, $finds [spawner|loot|geode|portal|structure]"
  elseif cmd == "finds" then
    -- the nearest of each kind (or of one kind: $finds spawner), as waypoints
    local list, out, per = M.finds(F), {}, {}
    if not F.anchor then return "the finds need the build spot's world position: stand on it and type $build" end
    for _, f in ipairs(list) do
      if (arg == "" and (per[f.kind] or 0) < 2) or f.kind == arg then
        per[f.kind] = (per[f.kind] or 0) + 1
        if #out < 8 then out[#out + 1] = M.findWaypoint(F, f) end
      end
    end
    return #out > 0 and table.concat(out, " ") or "no finds yet"
  elseif cmd == "homes" then
    local parts = {}
    for _, h in ipairs(F.homes) do parts[#parts + 1] = ("#%d %s %d,%d,%d"):format(h.id, h.role, h.x, h.y, h.z) end
    return #parts > 0 and table.concat(parts, "; ") or "no homes yet"
  elseif cmd == "removehome" then
    local ok, why = homes.remove(F, tonumber(arg) or -1)
    return ok and ("home " .. arg .. " removed") or ("can't: " .. tostring(why))
  end
  if not pos then return "I can't see where you are (Player Detector missing or out of range)" end
  local wx, wy, wz = math.floor(pos.x), math.floor(pos.y), math.floor(pos.z)
  if cmd == "build" then
    local b = F.buildSpot or { x = 0, y = 0, z = 0 }
    F.anchor = { wx = wx - b.x, wy = wy - b.y, wz = wz - b.z, -- world position of home-frame (0,0,0)
                 dim = pos.dim } -- (and its dimension: the Player Detector says)
    F.cfg.build.y = wy
    return ("build spot set at %d %d %d"):format(wx, wy, wz)
  elseif cmd == "home" then
    if not F.anchor then return "stand on the build spot and type $build first" end
    local role = arg ~= "" and arg or nil
    if role and role ~= "miner" and role ~= "forester" and role ~= "off" then return "role must be miner, forester or off" end
    local hy = wy + 1 -- the head block
    local h = homes.add(F, { x = wx - F.anchor.wx, y = hy - F.anchor.wy, z = wz - F.anchor.wz,
                             facing = facingOf(pos.yaw or 0), role = role, source = "chat" })
    F.note = ("%s added home %d via chat"):format(user, h.id)
    return ("home %d at %d %d %d (your head) facing %s: %s"):format(h.id, wx, hy, wz, h.facing, h.role)
  end
  return "unknown command; $help"
end

-- Home list actions for the monitor.
function M.cycleHome(F, id)
  local h, why = homes.cycle(F, id)
  F.note = h and ("Home %d: %s"):format(id, h.role) or why
end

function M.addHome(F, home)
  local h = homes.add(F, home)
  F.note = ("Home %d at %d,%d,%d facing %s: %s"):format(h.id, h.x, h.y, h.z, h.facing, h.role)
  return h
end

function M.removeHome(F, id)
  local ok, why = homes.remove(F, id)
  F.note = ok and ("Home %d removed"):format(id) or why
end

local function now(F) return F.deps.now() end
local function label(F, id) local t = F.turtles[id]; return (t and t.label) or ("#" .. id) end

local function presetY(name)
  for _, p in ipairs(C.PRESETS) do if p.name == name then return p.y end end
end

local function oreKey(job) return job and (job.only or "all") or "-" end

function M.jobText(job)
  if not job then return "-" end
  if job.inspect and job.collect then
    return ("collect %d spawner%s"):format(#job.inspect, #job.inspect == 1 and "" or "s")
  end
  if job.inspect then return ("inspect %d block%s"):format(#job.inspect, #job.inspect == 1 and "" or "s") end
  if job.scout then
    return ("scout %s@Y%s"):format(job.area and ("area " .. (job.area + 1) .. " ") or "", tostring(job.y))
  end
  return ("%s%s %s@Y%s"):format(job.quantity and (job.quantity .. "x ") or "",
    job.only or "all ores", job.area and ("area " .. (job.area + 1) .. " ") or "", tostring(job.y))
end

-- ------------------------------------------------------------------ jobs --
-- Queue a mining job. Each job gets its own lanes (sector) at its Y level.
function M.queueJob(F, job)
  local lanes = job.lanes or F.cfg.job.lanes
  local sector = job.sector -- (a scout area's own: given)
  if not sector then
    sector = F.nextSector[job.y] or 0
    if sector + lanes > (F.cfg.job.maxLanes or 24) then sector = 0 end
    F.nextSector[job.y] = sector + lanes
  end
  job.id, job.sector = F.nextJobId, sector
  job.lanes, job.length = lanes, job.length or F.cfg.job.length
  F.nextJobId = F.nextJobId + 1
  F.queue[#F.queue + 1] = job
  return job
end

-- ORES tab: every ore in the ore map by kind ("iron": iron_ore and
-- deepslate_iron_ore), most first: { { kind, count, held, minY, maxY, y } },
-- y the median (where a job for it goes). The kind is the ore tag's when the
-- scan had one, else read off the block name. Worked out again only when the
-- map changed (it is drawn often).
local function oreKind(map, name) return C.oreKind(name, map.isOre[name]) end
function M.oreSummary(F)
  local map = F.map
  local held = 0
  for _ in pairs(map.held) do held = held + 1 end
  local stamp = map.n .. ":" .. held .. ":" .. tostring(F.cfg.build.y) .. ":" .. tostring(F.buildSpot and F.buildSpot.y)
  if F.oreSummaryCache and F.oreSummaryCache.stamp == stamp then return F.oreSummaryCache.list end
  local by = {}
  oremap.each(map, function(x, y, z, name)
    if map.isOre[name] then
      local k = oreKind(map, name)
      local e = by[k]
      if not e then e = { kind = k, count = 0, held = 0, ys = {} }; by[k] = e end
      e.count = e.count + 1
      e.ys[#e.ys + 1] = y
      if map.held[oremap.key(x, y, z)] then e.held = e.held + 1 end
    end
  end)
  local list = {}
  for _, e in pairs(by) do
    table.sort(e.ys)
    -- (the map is in the base's frame: shown and mined at world Y)
    e.minY, e.maxY = absY(F, e.ys[1]), absY(F, e.ys[#e.ys])
    e.y = absY(F, e.ys[math.ceil(#e.ys / 2)])
    e.ys = nil
    list[#list + 1] = e
  end
  table.sort(list, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.kind < b.kind
  end)
  F.oreSummaryCache = { stamp = stamp, list = list }
  return list
end

-- ORES tab: mine the known `kind`: a job for that ore only, as many as are
-- known and not held by another job, at the level most of them are.
function M.mineOre(F, kind)
  local e
  for _, x in ipairs(M.oreSummary(F)) do if x.kind == kind then e = x end end
  if not e then F.note = "No " .. tostring(kind) .. " in the ore map"; return end
  local free = e.count - e.held
  if free <= 0 then F.note = ("All %d known %s are being mined already"):format(e.count, kind); return end
  local job = M.queueJob(F, { only = kind, y = e.y, quantity = free })
  F.note = ("Queued #%d: %d known %s around Y %d (%d in queue)"):format(job.id, free, kind, e.y, #F.queue)
end

-- ORES tab: SCOUT maps without mining: a job of SCOUT_LANES lanes of
-- SCOUT_LENGTH at the chosen level; lanes and scans 16 apart (a scan
-- reaches 8), so it covers SCOUT_LENGTH x 4*16 blocks, each scanned once.
-- Levels step by 16 for the same reason.
M.SCOUT_LANES, M.SCOUT_LENGTH = 4, 64
-- SCOUT's level: one of this base's levels to start with (scoutLevels),
-- -16/+16 from there, never outside them.
function M.scoutYOf(F)
  local lv = M.scoutLevels(F)
  local y = F.sel.scoutY or -24
  return math.max(lv[1], math.min(lv[#lv], y))
end
function M.scoutY(F, d)
  local lv = M.scoutLevels(F)
  F.sel.scoutY = math.max(lv[1], math.min(lv[#lv], M.scoutYOf(F) + d))
end
-- Every level, every area: SCOUT ALL Y and AUTO SCOUT. Levels every 16
-- (a scan reaches 8 up and down: Y -59 .. 53 without gaps, above bedrock).
-- Areas: SCOUT_LANES lanes wide, side by side up to maxLanes (6 of 64 x 64
-- across), then the next band SCOUT_LENGTH further out along the lanes.
-- What was scouted: F.scouted["<y>|<along>"] = { [lane] = true }, from what
-- each scout job reports done (lanes finished); a job cut short leaves its
-- other lanes for the next one. F.scoutAuto = { on }.
-- The levels: from the world's floor up, every 16, up to MIN_DEPTH below
-- the base (a miner never works above its home: oreminer minDepth). The
-- floor is asked of the world: the highest bedrock top a miner found on its
-- way down (F.floorY, world Y; oreminer settleLevel); until one did, the
-- bedrock top of the base's dimension (F.dim: the Player Detector's, from a
-- command said at the base; vanilla's floors), else the overworld's.
-- Overworld base at 70: -51 .. 45; Nether base at 119: 13 .. 93.
local DIM_FLOOR = { ["minecraft:overworld"] = -60, ["minecraft:the_nether"] = 4 }
-- The world Y where a dimension's roof starts (vanilla's Nether: bedrock
-- 123..127; PLAN.md's dimension list), nil: open sky.
local DIM_ROOF = { ["minecraft:the_nether"] = 123 }
function M.roofOf(F) return DIM_ROOF[M.baseDim(F) or ""] end
local DEFAULT_FLOOR, MIN_DEPTH = -60, 16
function M.baseDim(F) return F and (F.dim or (F.anchor and F.anchor.dim)) end
function M.scoutLevels(F)
  local floor = (F and F.floorY) or DIM_FLOOR[M.baseDim(F) or ""] or DEFAULT_FLOOR
  local top = ((F and F.cfg and F.cfg.build and F.cfg.build.y) or 64) - MIN_DEPTH
  local out = {}
  for y = floor + 9, top, 16 do out[#out + 1] = y end
  if #out == 0 then out[1] = floor + 9 end -- (a base right above its floor: the one level there is)
  return out
end
M.SCOUT_MAX_AREAS = 60
local function across(F) return math.max(1, math.floor((F.cfg.job.maxLanes or 24) / M.SCOUT_LANES)) end
local function scoutArea(F, area)
  return (area % across(F)) * M.SCOUT_LANES, math.floor(area / across(F)) * M.SCOUT_LENGTH
end
local function scoutKey(y, along) return y .. "|" .. along end
-- lanes of `area` at level `y`: done, being done (queued or out), to do.
-- For scouting, done = scanned (scouted or mined: F.scouted); for AUTO MINE,
-- done = mined (F.minedLanes): a scouted lane still has its ores to dig.
local function laneStates(F, area, y, mine)
  local sector, along = scoutArea(F, area)
  local record
  if mine then record = F.minedLanes else record = F.scouted end -- (not and/or: either may be nil)
  local done = (record or {})[scoutKey(y, along)] or {}
  local busy = {}
  local function mark(j)
    if j and (j.area or j.scout) and j.y == y and (j.along or 0) == along
       and (not mine or j.auto == "mine") then
      for l = j.sector or 0, (j.sector or 0) + (j.lanes or 0) - 1 do busy[l] = true end
    end
  end
  for _, j in ipairs(F.queue) do mark(j) end
  for _, t in pairs(F.turtles) do if t.state ~= "idle" and t.state ~= "done" then mark(t.job) end end
  local st = {}
  for l = sector, sector + M.SCOUT_LANES - 1 do
    st[#st + 1] = done[l] and "done" or (busy[l] and "busy" or "todo")
  end
  return st, sector, along
end
-- '#' mined, 's' scouted (not mined), '+' partly, '~' under way, '.' not yet
function M.scoutCell(F, area, y)
  local function count(st)
    local done, busy = 0, 0
    for _, x in ipairs(st) do
      if x == "done" then done = done + 1 elseif x == "busy" then busy = busy + 1 end
    end
    return done, busy, #st
  end
  local mDone, mBusy, n = count(laneStates(F, area, y, true))
  local sDone, sBusy = count(laneStates(F, area, y, false))
  if mDone == n then return "#" end
  if mBusy > 0 or sBusy > 0 then return "~" end
  if sDone == n then return "s" end
  if sDone > 0 or mDone > 0 then return "+" end
  return "."
end
-- A job for the lanes of (area, y) still to do (the first run of them), or nil.
-- auto: "scout" / "mine" for the AUTO buttons' jobs (counted against their share).
local function scoutGap(F, area, y, mine, auto)
  local st, sector, along = laneStates(F, area, y, mine)
  local first, n
  for i, x in ipairs(st) do
    if x == "todo" then
      if not first then first, n = i, 1 elseif first + n == i then n = n + 1 end
    elseif first then break end
  end
  if not first then return nil end
  -- (AUTO MINE: the same lanes, every ore it sees mined, home when full)
  return M.queueJob(F, { scout = not mine or nil, y = y, lanes = n, length = M.SCOUT_LENGTH,
                         sector = sector + first - 1, along = along, area = area,
                         auto = auto or (mine and "mine") or nil })
end
local function scoutState(F)
  F.scoutAuto = F.scoutAuto or { on = false }
  return F.scoutAuto
end
-- (done) what a scout or AUTO MINE job covered: its lanes up to the ones it
-- finished, scanned; an AUTO MINE job's mined too
function M.scoutDone(F, job, lanesDone)
  if not (job and (job.scout or job.area)) then return end
  local k = scoutKey(job.y, job.along or 0)
  local n = math.min(lanesDone or job.lanes or 0, job.lanes or 0)
  local function record(t)
    t[k] = t[k] or {}
    for l = job.sector or 0, (job.sector or 0) + n - 1 do t[k][l] = true end
  end
  F.scouted = F.scouted or {}
  record(F.scouted)
  if job.auto == "mine" then F.minedLanes = F.minedLanes or {}; record(F.minedLanes) end
end
-- the first area with something still to do (at any level)
function M.nextScoutArea(F)
  for area = 0, M.SCOUT_MAX_AREAS - 1 do
    for _, y in ipairs(M.scoutLevels(F)) do
      for _, x in ipairs((laneStates(F, area, y, false))) do if x == "todo" then return area end end
    end
  end
end
-- SCOUT ALL Y: what is still to do of the next area, at every level
function M.scoutAllLevels(F)
  local area = M.nextScoutArea(F)
  if not area then F.note = "Everything within reach is scouted"; return end
  local n = 0
  for _, y in ipairs(M.scoutLevels(F)) do if scoutGap(F, area, y) then n = n + 1 end end
  F.note = ("Queued scouting area %d at %d levels (%d in queue)"):format(area + 1, n, #F.queue)
end
function M.toggleAutoScout(F)
  local st = scoutState(F)
  st.on = not st.on
  F.note = "Auto scouting: " .. (st.on and "ON" or "OFF")
end
-- AUTO SCOUT and AUTO MINE take a share of the free miners (F.autoShare,
-- percent; the AUTO SHARE buttons), split between the ones that are on: 10
-- free at 50% is 5 for one, ceil(2.5) = 3 each for both. Free: a miner that
-- is idle or on an auto job, so the count holds still while they go out (of
-- the idle ones alone, every one sent would make the share smaller).
M.AUTO_SHARE_STEP = 10
local function autoOn(F)
  return (F.scoutAuto and F.scoutAuto.on and 1 or 0) + (F.mineAuto and F.mineAuto.on and 1 or 0)
end
-- the miners an auto kind may have (queued or out), and the free miners
function M.autoCap(F)
  local free = 0
  for _, t in pairs(F.turtles) do
    if (t.role or "miner") == "miner" then
      local out = t.state ~= "idle" and t.state ~= "done"
      if not out or (t.job and t.job.auto) then free = free + 1 end
    end
  end
  local on = autoOn(F)
  if on == 0 then return 0, free end
  return math.ceil(free * (F.autoShare or 100) / 100 / on), free
end
-- an auto kind's jobs: queued (and of those, how many) + out with a miner
local function autoJobs(F, kind)
  local queued, out = 0, 0
  for _, j in ipairs(F.queue) do if j.auto == kind then queued = queued + 1 end end
  for _, t in pairs(F.turtles) do
    if t.job and t.job.auto == kind and t.state ~= "idle" and t.state ~= "done" then out = out + 1 end
  end
  return queued, out
end
function M.autoShareStep(F, d)
  F.autoShare = math.max(0, math.min(100, (F.autoShare or 100) + d))
  local cap, free = M.autoCap(F)
  F.note = ("Auto scout / mine: %d%% of the free miners (%d each of %d)"):format(F.autoShare, cap, free)
end
-- (from the tick) one job waiting at a time for the first lanes not covered
-- yet (area by area, level by level), while the kind is under its share;
-- mining jobs queued meanwhile go after it
local function autoArea(F, mine)
  local kind = mine and "mine" or "scout"
  local queued, out = autoJobs(F, kind)
  if queued > 0 or queued + out >= (M.autoCap(F)) then return end
  for area = 0, M.SCOUT_MAX_AREAS - 1 do
    for _, y in ipairs(M.scoutLevels(F)) do
      if scoutGap(F, area, y, mine, kind) then return end
    end
  end
end
-- The share, kept (live: lowered after AUTO was on, nothing changed: the
-- miners out went on and on, and a waiting auto job still went out). Over
-- the share: the waiting auto job goes first, then the newest auto miners
-- are told to stop at their next stop home (the lanes they finished are
-- kept: AUTO goes on from there later). AUTO off: its waiting job goes; the
-- ones out finish theirs.
local function keepShare(F, kind, on)
  local cap = on and M.autoCap(F) or 0
  local waiting, out = {}, {}
  for _, j in ipairs(F.queue) do if j.auto == kind then waiting[#waiting + 1] = j end end
  for id, t in pairs(F.turtles) do
    if t.job and t.job.auto == kind and t.state ~= "idle" and t.state ~= "done" and not F.stopFor[id] then
      out[#out + 1] = { id = id, job = t.job.id or 0 }
    end
  end
  local dropped = 0
  while #waiting > 0 and (not on or #waiting + #out > cap) do
    local j = table.remove(waiting)
    for i, q in ipairs(F.queue) do if q == j then table.remove(F.queue, i); break end end
    oremap.release(F.map, j.id)
    dropped = dropped + 1
  end
  local stopping = {}
  if on and #out > cap then
    table.sort(out, function(a, b) return a.job > b.job end) -- (the newest first)
    for i = 1, #out - cap do
      F.stopFor[out[i].id] = true
      stopping[#stopping + 1] = label(F, out[i].id)
    end
  end
  if dropped > 0 or #stopping > 0 then
    F.note = ("AUTO %s: %s%s"):format(kind, #stopping > 0 and (table.concat(stopping, ", ") .. " stop at their next stop home") or "",
      dropped > 0 and ((#stopping > 0 and "; " or "") .. dropped .. " waiting job dropped") or "")
  end
end

local function autoScout(F)
  local st = F.scoutAuto
  if not (st and st.on) then return end
  for _, j in ipairs(F.queue) do if j.scout and not j.auto then return end end -- (a SCOUT pressed: first)
  autoArea(F, false)
end

-- AUTO MINE: AUTO SCOUT that digs: one job waiting at a time for the next
-- lanes not covered yet (area by area, level by level), mining every ore it
-- sees and going home to unload when full. A lane mined counts as scouted
-- (it was scanned), and the other way round.
function M.toggleAutoMine(F)
  F.mineAuto = F.mineAuto or {}
  F.mineAuto.on = not F.mineAuto.on
  F.note = "Auto mining (every ore, area by area, level by level): " .. (F.mineAuto.on and "ON" or "OFF")
end
local function autoMine(F)
  if not (F.mineAuto and F.mineAuto.on) then return end
  autoArea(F, true)
end

function M.scout(F)
  local y = M.scoutYOf(F)
  local job = M.queueJob(F, { scout = true, y = y, lanes = M.SCOUT_LANES, length = M.SCOUT_LENGTH })
  F.note = ("Queued #%d: %s (%d in queue)"):format(job.id, M.jobText(job), #F.queue)
end

function M.selectOre(F, name) F.sel.ore, F.sel.y = name, presetY(name) end
function M.toggleOnly(F) F.sel.onlyThis = not F.sel.onlyThis end
function M.addY(F, d) F.sel.y = math.max(-64, math.min(319, F.sel.y + d)) end
function M.qtyStep(F, d) F.sel.qty = math.max(1, math.min(#M.QTY, F.sel.qty + d)) end
function M.selectTurtle(F, id) F.selected = (F.selected ~= id) and id or nil end

-- TURTLES tab: take the selected turtle apart. At its next safe stop at home
-- it is told to (see handle); one at a time; builds wait meanwhile.
function M.dismantle(F)
  local t = F.selected and F.turtles[F.selected]
  if not t then F.note = "Select a turtle first"; return end
  if t.role == "assembler" then F.note = "The assembler can't take itself apart"; return end
  if F.dismantle then F.note = ("Already taking %s apart"):format(label(F, F.dismantle.id)); return end
  F.dismantle = { id = t.id, state = "asked", since = now(F) }
  F.note = ("%s will be taken apart at its next stop at home"):format(label(F, t.id))
end

-- TURTLES tab: forget the selected turtle (one that will never report again:
-- picked up, broken, reused elsewhere). Its home is free again, a job it had
-- goes back to the front of the queue. A turtle that is still around simply
-- shows up again the next time it reports.
function M.forget(F)
  local id = F.selected
  local t = id and F.turtles[id]
  if not t then F.note = "Select a turtle first"; return end
  if t.job and t.job.id and t.state ~= "idle" and t.state ~= "done" then
    oremap.release(F.map, t.job.id)
    table.insert(F.queue, 1, t.job)
  end
  F.turtles[id] = nil
  homes.release(F, id)
  F.stopFor[id] = nil
  if F.dismantle and F.dismantle.id == id then F.dismantle = nil end
  F.selected = nil
  F.note = ("Forgot %s"):format(t.label or ("#" .. id))
end

-- The dismantled turtle is gone: out of the fleet, its home free again.
local function dismantled(F, id, how)
  F.note = ("%s %s"):format(label(F, id), how)
  F.turtles[id] = nil
  homes.release(F, id)
  F.dismantle = nil
end

function M.start(F)
  local q = M.QTY[F.sel.qty]
  local job = M.queueJob(F, { only = F.sel.onlyThis and F.sel.ore or nil, y = F.sel.y,
                              quantity = q > 0 and q or nil })
  F.note = ("Queued #%d: %s (%d in queue)"):format(job.id, M.jobText(job), #F.queue)
end

function M.stop(F)
  local t = F.selected and F.turtles[F.selected]
  if t then
    if t.state == "idle" or t.state == "done" or t.role ~= "miner" then
      F.note = label(F, t.id) .. " has no job to stop"
    else
      F.stopFor[t.id] = true
      F.note = "Stop for " .. label(F, t.id) .. ": delivered next time it is home"
    end
  elseif #F.queue > 0 then
    M.cancelJob(F, F.queue[#F.queue].id)
  else
    F.note = "Select a turtle to stop it"
  end
end

-- QUEUE tab: cancel a waiting job by id. Its stock rule may queue again, the
-- ores it held are free for other jobs; an AUTO job is replaced by the next
-- while AUTO is on (said so).
function M.cancelJob(F, id)
  for i, j in ipairs(F.queue) do
    if j.id == id then
      table.remove(F.queue, i)
      if j.rule then F.ruleJobs[j.rule] = nil end
      oremap.release(F.map, j.id)
      F.mapDirty = true
      local auto = (j.auto == "mine" and F.mineAuto and F.mineAuto.on) or (j.auto == "scout" and F.scoutAuto and F.scoutAuto.on)
      F.note = ("Cancelled queued #%d: %s%s"):format(j.id, M.jobText(j), auto and " (AUTO is on: it queues the next)" or "")
      return true
    end
  end
  F.note = ("#%d is not waiting any more"):format(id)
  return false
end
function M.cancelAllJobs(F)
  local n = #F.queue
  for i = n, 1, -1 do M.cancelJob(F, F.queue[i].id) end
  F.note = ("Cancelled %d queued job%s"):format(n, n == 1 and "" or "s")
end

-- [kind] = { turtles = busy on it, mined = finished + in progress, queued = n }:
-- one row per resource. Mined is by what was dug (a turtle's minedBy),
-- whatever the job asked for: an all-ores job's iron is iron. An all-ores
-- (or scout, inspect) job is no resource: no row; TURTLES shows its turtles.
-- (F.totals.all is from before minedBy: a lump that can't be split.)
local NOT_A_KIND = { all = true, ["-"] = true }
function M.summary(F)
  local s = {}
  local function row(k)
    if NOT_A_KIND[k] then return { turtles = 0, mined = 0, queued = 0 } end -- (counted nowhere)
    s[k] = s[k] or { turtles = 0, mined = F.totals[k] or 0, queued = 0 }
    return s[k]
  end
  for k in pairs(F.totals) do row(k) end
  for _, t in pairs(F.turtles) do
    if t.role == "miner" and t.job and t.state ~= "idle" and t.state ~= "done" then
      local r = row(oreKey(t.job))
      r.turtles = r.turtles + 1
      if t.minedBy then
        for k, n in pairs(t.minedBy) do row(k).mined = row(k).mined + n end
      else
        r.mined = r.mined + (t.mined or 0)
      end
    end
  end
  for _, j in ipairs(F.queue) do local r = row(oreKey(j)); r.queued = r.queued + 1 end
  return s
end

-- -------------------------------------------------------------- building --
-- The order being built (at most one), if any.
local function buildingOrder(F)
  for _, o in ipairs(F.orders) do if o.state == "building" then return o end end
end

-- The order the assembler should work on: the one being built, else the first
-- queued order whose parts are all in storage, else the first queued one. An
-- order still waiting for parts never blocks one that is ready.
local function activeOrder(F)
  local b = buildingOrder(F)
  if b then return b end
  local first
  for _, o in ipairs(F.orders) do
    if o.state == "queued" then
      if not next(M.missingParts(F, o.role)) then return o end
      first = first or o
    end
  end
  return first
end

-- Turtle upgrades must be undamaged and unenchanted, or crafting them on fails.
local function usableTool(d) return (d.damage or 0) == 0 and not (d.enchantments and next(d.enchantments)) end

-- A computer or turtle item that is PLAIN: its name is the plain name (CC
-- en_us: "Advanced Turtle", "Advanced Computer"...). Upgrades change the name
-- ("Advanced Mining Turtle") and a label replaces it, so an upgraded or
-- labelled turtle is never taken; a stripped, unlabelled one is (its old
-- computer ID doesn't matter: the installer disk overwrites files and role).
-- The untranslated key counts too, in case the server doesn't translate.
local PLAIN = {
  ["computercraft:turtle_advanced"] = "Advanced Turtle", ["computercraft:turtle_normal"] = "Turtle",
  ["computercraft:computer_advanced"] = "Advanced Computer", ["computercraft:computer_normal"] = "Computer",
}
local function plain(item)
  return function(d)
    return d.displayName == PLAIN[item] or d.displayName == "block." .. item:gsub(":", ".")
  end
end

-- How the base picks stacks it hands over: usable tools, plain computers.
local function acceptFor(item)
  if item:find("pickaxe") then return usableTool end
  if PLAIN[item] then return plain(item) end
end

-- Storage contents, counting only usable tools and plain computers/turtles
-- (with a bridge, fresh computers/turtles aren't counted yet: see
-- storage.lua's bridge countWhere).
local function usableStock(F)
  local S = F.deps.storage
  local stock = S.list()
  local checks = {}
  for item in pairs(stock) do
    local accept = acceptFor(item)
    if accept then checks[item] = accept; stock[item] = 0 end
  end
  if next(checks) and S.kind == "barrels" and S.countWhereMany then
    for item, n in pairs(S.countWhereMany(checks)) do stock[item] = n end -- (one batch of reads)
  end
  return stock
end

-- A FINISHED turtle of `role` in storage (its upgrades, no label: by its
-- name, C.readyNames): placed as it is (live: two finished miners in a
-- barrel, and the base crafted new ones). Barrels only (their stacks' names
-- can be read).
local function readyAccept(role)
  local names = C.readyNames(role)
  return function(d) return names[d.displayName] == true end
end
local function readyCount(F, role)
  local S = F.deps.storage
  if S.kind ~= "barrels" or not S.countWhere then return 0 end
  local item = C.turtleItem(role)
  if (S.list()[item] or 0) == 0 then return 0 end
  return S.countWhere(item, readyAccept(role)) or 0
end

-- AE2-style: the build step to start at for `role`, by what is in storage: a
-- finished turtle of the role: past the last step (#steps + 1: no crafting,
-- straight onto the build spot); a plain turtle of its tier skips to the
-- upgrades (3), a plain computer to the body (2), else from the start (1).
local function startFor(F, role, stock)
  stock = stock or usableStock(F)
  local all = C.allBuildSteps(role)
  if readyCount(F, role) >= 1 then return #all + 1 end
  if (stock[all[2].result] or 0) >= 1 then return 3 end
  if (stock[all[1].result] or 0) >= 1 then return 2 end
  return 1
end
M.startFor = startFor

-- Items missing from storage for one turtle of `role` ({} when complete).
function M.missingParts(F, role)
  local missing = {}
  local stock = usableStock(F)
  for item, n in pairs(C.parts(role, buildSapling(F), startFor(F, role, stock))) do
    if (stock[item] or 0) < n then missing[item] = n - (stock[item] or 0) end
  end
  return missing
end

-- The install data a new turtle should get: the active build's; else the
-- oldest build whose turtle never arrived (it is on the build spot without
-- its install: live, a turtle from storage kept its old files and the disk
-- skipped it); else a plain miner's (a turtle placed there by hand).
function M.installData(F)
  local o = buildingOrder(F)
  if o and o.install then return copy(o.install) end
  for _, b in ipairs(F.orders) do
    if b.state == "built" and not b.arrived and b.install then return copy(b.install) end
  end
  return { role = "miner" }
end

-- Cancel a queued order, or clear a failed one from the list (monitor tap).
function M.cancelOrder(F, id)
  for i, o in ipairs(F.orders) do
    if o.id == id then
      if o.state == "building" then F.note = ("Build #%d is in progress"):format(id); return end
      if o.state == "queued" or o.state == "failed" then
        table.remove(F.orders, i)
        homes.release(F, "order:" .. id)
        F.note = ("Build #%d removed"):format(id)
      end
      return
    end
  end
end

function M.orderTurtle(F, role, manual)
  if manual then F.failStreak = 0 end
  local o = { id = F.nextOrderId, role = role, state = "queued", step = 0 }
  F.nextOrderId = F.nextOrderId + 1
  F.orders[#F.orders + 1] = o
  F.note = ("Ordered a %s turtle (#%d)"):format(role, o.id)
  return o
end

-- The assembler's inventory. The base fills it and empties it over the wired
-- network (the assembler must touch an enabled wired modem): items go straight
-- in, the assembler sorts them into its crafting grid, and whatever it should
-- not keep is pulled back into storage by slot. It reports its slots
-- ({[slot] = item}) with every status (a turtle can't be listed remotely).
local NOT_ON_NET = "the assembler isn't on the network: right-click the wired modem it touches"

-- Pull every reported slot of the assembler back into storage, except `keep`
-- ({[slot] = true}).
local function clearAssembler(F, from, keep)
  local S = F.deps.storage
  local name = S.findTurtle and S.findTurtle(from)
  if not name then return false, NOT_ON_NET end
  local t = F.turtles[from] or {}
  local left = {}
  for slot, item in pairs(t.inv or {}) do
    if keep and keep[slot] then left[slot] = item else S.takeFrom(name, slot, item) end
  end
  t.inv = left -- until its next report
  return true
end

-- Deliver `items` ({[item]=n}) into the assembler, after pulling out what it
-- holds except the `keep` cells.
local function stage(F, from, items, keep, accepts)
  local ok, why = clearAssembler(F, from, keep)
  if not ok then return false, why end
  local S = F.deps.storage
  local name = S.findTurtle(from)
  local names = {}
  for item in pairs(items) do names[#names + 1] = item end
  table.sort(names)
  for _, item in ipairs(names) do
    local n = items[item]
    local moved = S.send(name, item, n, (accepts and accepts[item]) or acceptFor(item))
    if moved < n then return false, ("only %d of %d %s in storage"):format(moved, n, item) end
  end
  return true
end

local function stepItems(step)
  local items = {}
  for _, item in pairs(step.grid) do items[item] = (items[item] or 0) + 1 end
  return items
end

local function stepReply(o, step, n)
  return { type = "step", order = o.id, step = n, grid = step.grid, keep = step.keep,
           select = step.select, result = step.result }
end

local RETRY_AFTER = 300 -- seconds before ordering again after a failed build

local function failOrder(F, o, why)
  o.state, o.reason, F.lastFail = "failed", why, now(F)
  F.failStreak = (F.failStreak or 0) + 1
  homes.release(F, "order:" .. o.id) -- free its home slot
  if o.assembler then clearAssembler(F, o.assembler) end
  F.note = ("Build #%d failed: %s"):format(o.id, why)
end

-- The assembler's side of a build: it reports, we stage and say what's next.
-- ------------------------------------------------------------- crafting --
-- ------------------------------------------------------------ mailbox --
local function isSaplingItem(name) return name:find("sapling") ~= nil or name:find("propagule") ~= nil end
M.isSaplingItem = isSaplingItem

-- GATHERING > FORESTRY: select/deselect a sapling kind; none selected = auto.
function M.toggleSapling(F, item)
  F.saplings = F.saplings or {}
  for i, n in ipairs(F.saplings) do
    if n == item then table.remove(F.saplings, i); return end
  end
  F.saplings[#F.saplings + 1] = item
  table.sort(F.saplings)
end

function M.toggleBoneMeal(F)
  F.boneMeal = not F.boneMeal
  F.note = "Bone meal for foresters: " .. (F.boneMeal and "ON" or "OFF")
end

-- The sapling kinds foresters plant: the ones selected on the monitor, else
-- (auto) the kind storage has most of. { item, ... }, maybe empty.
local function plantKinds(F, stock)
  if F.saplings and #F.saplings > 0 then return F.saplings end
  local best
  for item, n in pairs(stock) do
    if isSaplingItem(item) and not C.tree(item).twoByTwo and n > 0
       and (not best or n > stock[best] or (n == stock[best] and item < best)) then
      best = item
    end
  end
  return { best }
end

-- The home chest of turtle `id`: its home's (surveyed, or claimed with the
-- marker trick), else, for a turtle without a home, the one it claimed.
local function chestOf(F, id)
  for _, h in ipairs(F.homes) do if h.owner == id and h.chest then return h.chest end end
  return F.turtles[id] and F.turtles[id].chest
end
M.chestOf = chestOf

-- A chest with a delivery in it is not emptied until the turtle that asked
-- talks again (it has taken it by then), or HOLD s at most.
local HOLD = 30

-- Supplies on request. A turtle at home, facing its chest, asks for what it
-- wants to carry: `req` = { fuel = items, saplings = per kind, bonemeal = n,
-- dirt = n } and says what it carries (`have` = { [item] = count }). The base
-- sends the difference into its chest and says what it could not get.
function M.supply(F, from, req, have)
  local chest = chestOf(F, from)
  if not chest then return { type = "nochest" } end
  local S = F.deps.storage
  -- empty it first (the turtle takes all it finds): one turtle, one home,
  -- one chest
  S.store(chest)
  local stock = S.list()
  have = have or {}
  local sent, short = {}, {}
  local function give(item, n)
    if n <= 0 or (stock[item] or 0) <= 0 then return 0 end
    local m = S.send(chest, item, math.min(n, stock[item]))
    stock[item] = stock[item] - m
    if m > 0 then sent[item] = (sent[item] or 0) + m end
    return m
  end
  local function want(key, item, n)
    local left = n - (have[item] or 0)
    left = left - give(item, left)
    if left > 0 then short[key] = (short[key] or 0) + left end
  end
  if (req.fuel or 0) > 0 then
    local left = req.fuel
    for _, f in ipairs(C.FUEL_ORDER) do left = left - (have[f] or 0) end
    for _, f in ipairs(C.FUEL_ORDER) do
      if left <= 0 then break end
      left = left - give(f, left)
    end
    if left > 0 then short.fuel = left end
  end
  if (req.saplings or 0) > 0 then
    local kinds = plantKinds(F, stock)
    if #kinds == 0 then short.saplings = req.saplings end
    for _, k in ipairs(kinds) do want("saplings", k, req.saplings) end
  end
  if F.boneMeal and (req.bonemeal or 0) > 0 then want("bonemeal", "minecraft:bone_meal", req.bonemeal) end
  if (req.dirt or 0) > 0 then want("dirt", "minecraft:dirt", req.dirt) end
  -- a job's items, counted (a collect job's empty Cardboard Boxes: never a
  -- full one, which has data: `nbt` in its detail)
  for item, n in pairs(type(req.items) == "table" and req.items or {}) do
    if type(item) == "string" and type(n) == "number" and n > 0 then
      local left = n - (have[item] or 0)
      if left > 0 and (stock[item] or 0) > 0 then
        local m = S.send(chest, item, math.min(left, stock[item]), function(d) return d.nbt == nil end)
        stock[item] = stock[item] - m
        if m > 0 then sent[item] = (sent[item] or 0) + m end
        left = left - m
      end
      if left > 0 then short[item] = left end
    end
  end
  -- tools for its toolbelt: one each it lacks; none in storage: the base
  -- crafts one if it can (M.toolsToCraft), the next ask takes it. A
  -- forester set to shear gets the shears and the Weak Automata Core too.
  local tools = {}
  for _, item in ipairs(req.tools or {}) do tools[#tools + 1] = item end
  local t = F.turtles[from]
  -- the accessories picked for it (TURTLES tab): the ones it lacks too
  local accessories = M.accessoryItems(F, from)
  for _, item in ipairs(accessories) do tools[#tools + 1] = item end
  local asked = {}
  for _, item in ipairs(tools) do
    if not asked[item] and C.TOOLS[item] and (have[item] or 0) == 0 and give(item, 1) == 0 then
      short[item] = 1
      -- the base crafts the ones it has a recipe for (the core: storage only)
      if recipes.CRAFT[item] then
        F.toolWants = F.toolWants or {}
        F.toolWants[item] = true
      end
    end
    asked[item] = true
  end
  if next(sent) then
    F.held = F.held or {}
    F.held[chest] = { untilTime = now(F) + HOLD, by = from }
  end
  local reply = { type = "supplied", chest = chest, sent = sent, short = short }
  reply.accessories = accessories -- (what it keeps; the rest goes back)
  if t and t.role == "forester" then
    reply.plant = (F.saplings and #F.saplings > 0) and F.saplings or false
    reply.shear = M.hasAccessory(F, from, "SHEAR")
  end
  return reply
end

-- Every 10 s: empty the home chests into storage, except one a turtle is
-- taking a delivery from.
function M.serviceChests(F)
  local S = F.deps.storage
  for _, name in ipairs(S.inputs and S.inputs() or {}) do
    local held = F.held and F.held[name]
    if held and now(F) >= held.untilTime then F.held[name] = nil; held = nil end
    if not held then S.store(name) end
  end
end

function M.toggleTinyFuel(F)
  F.tinyFuel = not F.tinyFuel
  F.note = "Furnaces on tiny coal (crafted from charcoal/coal): " .. (F.tinyFuel and "ON" or "OFF")
end

-- FACTORY tab: DEFRAG sorts storage and packs it into as few slots as it
-- takes (defrag.lua). Drawers get their item first; then the whole run is
-- planned at once (defrag.moves simulates how each inventory places what
-- goes in) and carried out, DEFRAG_MOVES moves a step (base.lua runs the
-- steps one after another, each a decision of its own: turtles are answered
-- in between). A move that doesn't go as planned (someone took or added
-- something): storage is read again and the rest planned anew.
local DEFRAG_MOVES = 16
local DEFRAG_REPLANS = 5
M.DEFRAG_MOVES = DEFRAG_MOVES
function M.toggleDefrag(F)
  local S = F.deps.storage
  if not (S.defragView and S.push) then
    F.note = "Defrag needs barrel storage (an ME/RS bridge packs itself)"
    return
  end
  if F.defrag then
    F.defrag = nil
    F.note = "Defrag stopped"
  else
    F.defrag = { cache = {}, replans = 0 }
    F.note = "Defrag: sorting storage..."
  end
end

local function usedSlots(view)
  local n = 0
  for _, inv in ipairs(view.invs) do for _ in pairs(inv.slots) do n = n + 1 end end
  for _ in ipairs(view.drawers) do n = n + 1 end
  return n
end

-- One step; true while there is more to do.
function M.defragStep(F)
  local d = F.defrag
  if not d then return false end
  F.defragLog = F.defragLog or {}
  F.defragPlan = F.defragPlan or {}
  local function log(line)
    table.insert(F.defragLog, line)
    while #F.defragLog > 200 do table.remove(F.defragLog, 1) end
  end
  local S = F.deps.storage
  S.forget()
  local view = S.defragView(d.cache)
  d.from = d.from or usedSlots(view)
  local budget = DEFRAG_MOVES

  -- drawers first: their own item, never past their room (a void upgrade
  -- deletes the rest)
  if not d.drawersDone then
    for _, dr in ipairs(view.drawers) do
      local room = dr.cap - dr.count
      for _, inv in ipairs(view.invs) do
        for slot, st in pairs(inv.slots) do
          if room > 0 and st.key == dr.key then
            if budget <= 0 then return true end
            budget = budget - 1
            local moved = S.push(inv.name, slot, dr.inv, math.min(room, st.count), dr.slot)
            log(("drawer %s#%d <- %s#%d: %d %s"):format(dr.inv, dr.slot, inv.name, slot, moved, dr.key))
            room = room - moved
          end
        end
      end
    end
    d.drawersDone = true
    return true
  end

  if not d.moves then
    local totals = {}
    for _, inv in ipairs(view.invs) do
      for _, st in pairs(inv.slots) do totals[st.key] = (totals[st.key] or 0) + st.count end
    end
    local order, shares = defrag.assign(view.invs, totals, view.maxOf)
    if not order then
      F.defrag = nil
      F.note = "Defrag: " .. tostring(shares)
      return false
    end
    local moves, wrong = defrag.moves(view.invs, shares, view.maxOf)
    d.moves, d.k, d.wrong = moves, 1, wrong
    F.defragLog = {}
    F.defragPlan = { ("plan: %d moves%s; order %s"):format(#moves, wrong > 0 and (", " .. wrong .. " slots it can't put in order") or "",
      table.concat(order, ", ")) }
    local byName = {}
    for _, inv in ipairs(view.invs) do byName[inv.name] = inv end
    for _, name in ipairs(order) do
      local parts = {}
      for _, e in ipairs(shares[name]) do parts[#parts + 1] = e.n .. " " .. e.key end
      table.insert(F.defragPlan, ("  %s (%d slots, limit %d%s): %s"):format(name, byName[name].size,
        byName[name].limit, byName[name].loose and ", places itself" or "", table.concat(parts, ", ")))
    end
    return true
  end

  while d.k <= #d.moves do
    if budget <= 0 then return true end
    budget = budget - 1
    local m = d.moves[d.k]
    -- (one push moves at most one stack's worth, even out of a slot that
    -- holds 512: as many pushes as it takes)
    local moved = 0
    while moved < m.n do
      local n = S.push(m.from, m.fromSlot, m.to, m.n - moved, m.toSlot)
      if n <= 0 then break end
      moved = moved + n
    end
    log(("move %d/%d: %d %s %s#%d -> %s#%d%s"):format(d.k, #d.moves, m.n, m.key, m.from, m.fromSlot, m.to, m.landed,
      moved == m.n and "" or (" MOVED " .. moved)))
    if moved ~= m.n then
      -- storage isn't as planned: read it again, plan the rest anew
      d.replans = d.replans + 1
      if d.replans > DEFRAG_REPLANS then
        F.defrag = nil
        F.note = "Defrag stopped: storage keeps changing under it (see /defrag.log)"
        return false
      end
      d.moves = nil
      return true
    end
    d.k = d.k + 1
  end
  F.defrag = nil
  F.note = ("Defrag done: %d moves, storage uses %d slots (was %d)%s"):format(#d.moves, usedSlots(view) , d.from,
    (d.wrong or 0) > 0 and ("; " .. d.wrong .. " slots left out of order (no room to move them through)") or "")
  F.defragResult = F.note -- (the note line is shared; this is the run's own)
  return false
end

-- TURTLES tab: accessories per turtle (oreconf C.ACCESSORIES): picked here,
-- asked for at its next stop home, put back when unpicked.
-- t.accessories = { [name] = true }; an older t.shear counts as SHEAR.
local function accessoriesOf(t)
  if not t then return {} end
  t.accessories = t.accessories or {}
  if t.shear then t.accessories.SHEAR, t.shear = true, nil end
  return t.accessories
end
function M.hasAccessory(F, id, name) return accessoriesOf(F.turtles[id])[name] == true end
-- the items to carry (sorted): what the supply answer tells the turtle
function M.accessoryItems(F, id)
  local t, items = F.turtles[id], {}
  local picked = accessoriesOf(t)
  for _, a in ipairs(C.ACCESSORIES) do
    if picked[a.name] and t and a.roles[t.role] then
      for _, item in ipairs(a.items) do items[#items + 1] = item end
    end
  end
  table.sort(items)
  return items
end
function M.toggleAccessory(F, name)
  local t = F.selected and F.turtles[F.selected]
  local acc
  for _, a in ipairs(C.ACCESSORIES) do if a.name == name then acc = a end end
  if not (t and acc and acc.roles[t.role]) then F.note = ("A %s can't have %s"):format(t and t.role or "?", name); return end
  local picked = accessoriesOf(t)
  picked[name] = not picked[name] or nil
  F.note = ("%s: %s %s (%s; at its next stop home)"):format(label(F, F.selected), name,
    picked[name] and "ON" or "OFF", acc.what)
end
function M.toggleShear(F) return M.toggleAccessory(F, "SHEAR") end

function M.toggleHammer(F)
  F.hammer = not F.hammer
  F.note = "Ore doubling with hammers: " .. (F.hammer and "ON" or "OFF")
end

-- Turtles short of each role's fleet target (and the queued order's role).
local function shortRoles(F)
  local short = {}
  for role, want in pairs(F.cfg.fleet) do
    if M.fleetCount(F, role) < want then short[role] = true end
  end
  for _, o in ipairs(F.orders) do
    if o.state == "queued" then short[o.role] = true end
  end
  return short
end

-- Tools turtles asked for that storage didn't have: { { item, 1 }, ... } to
-- craft (a want is dropped once storage has one).
function M.toolsToCraft(F, stock)
  local list = {}
  for item in pairs(F.toolWants or {}) do
    if (stock[item] or 0) > 0 then F.toolWants[item] = nil else list[#list + 1] = { item, 1 } end
  end
  table.sort(list, function(a, b) return a[1] < b[1] end)
  return list
end

-- Plan the next craft for the assembler; stage its inputs; nil if nothing to do.
local function startCraft(F, from)
  local cfgp = F.cfg.production or {}
  if cfgp.enabled == false or now(F) < (F.craftPauseUntil or 0) then return nil end
  local stock = usableStock(F)
  local wanted = production.wantedForFleet(shortRoles(F), buildSapling(F),
    function(role) return startFor(F, role, stock) end)
  for _, w in ipairs(M.toolsToCraft(F, stock)) do wanted[#wanted + 1] = w end
  if F.tinyFuel then -- after the turtle parts: they matter more
    for _, w in ipairs(production.wantedTiny(stock, cfgp)) do wanted[#wanted + 1] = w end
  end
  local job, missing = production.plan(stock, F.hammer, wanted)
  F.prod.missing = missing
  if not job then return nil end
  local items, select = {}, nil
  for cell, item in pairs(job.grid) do
    -- a repeated (hammer) job uses one hammer for all its sets
    local n = (job.repeated and recipes.isHammer(item)) and 1 or job.sets
    items[item] = (items[item] or 0) + n
    if not select or cell < select then select = cell end
  end
  local ok, why = stage(F, from, items)
  if not ok then
    F.note = "Craft " .. job.item .. ": " .. why
    F.craftPauseUntil = now(F) + CRAFT_PAUSE
    return nil
  end
  F.craft = { id = F.nextCraftId, item = job.item, sets = job.sets, assembler = from, lastSeen = now(F) }
  F.nextCraftId = F.nextCraftId + 1
  F.craft.reply = { type = "craft", craft = F.craft.id, grid = job.grid, select = select,
                    result = job.item, sets = job.sets, repeated = job.repeated }
  F.note = ("Crafting %s x%d"):format(job.item:gsub("^%w+:", ""), job.sets * (job.count or 1))
  return F.craft.reply
end

local function endCraft(F, made)
  local c = F.craft
  if c and c.assembler then clearAssembler(F, c.assembler) end
  if made and c then F.crafted[c.item] = (F.crafted[c.item] or 0) + made end
  F.craft = nil
end

local handleAssemblerStep

-- Every reply in a build is remembered: if it got lost (the assembler gave up
-- waiting) and the assembler reports idle, it gets the same reply again.
local function handleAssembler(F, from, msg)
  -- a turtle being taken apart on the build spot
  local dm = F.dismantle
  if dm and msg.state == "collecting" then
    clearAssembler(F, from) -- what it handed over goes to storage
    return { type = "ok" }
  elseif dm and msg.state == "collected" and msg.dismantle == dm.id then
    clearAssembler(F, from)
    dismantled(F, dm.id, "taken apart: its parts and the plain turtle are in storage")
    return { type = "ok" }
  elseif dm and msg.state == "failed" and msg.dismantle == dm.id then
    F.note = ("Taking %s apart: %s"):format(label(F, dm.id), tostring(msg.reason))
    F.dismantle = nil
    clearAssembler(F, from)
    return { type = "ok" }
  elseif dm and msg.state == "idle" then
    if dm.state == "coming" then return { type = "collect", id = dm.id } end
    return { type = "ok" } -- (no new builds while one is being taken apart)
  end
  -- it fits a pickaxe itself (to pick up dismantled turtles): deliver one
  -- when it has none and a free side, and isn't busy
  if msg.state == "equipped" then
    clearAssembler(F, from) -- (anything left over)
    return { type = "ok" }
  end
  -- (builds first: only while no order waits, which may need that pickaxe)
  if msg.state == "idle" and msg.pickaxe == false and not F.craft and not activeOrder(F) then
    if msg.freeSide then
      if (usableStock(F)["minecraft:diamond_pickaxe"] or 0) > 0 then
        local ok = stage(F, from, { ["minecraft:diamond_pickaxe"] = 1 })
        if ok then
          F.note = "The assembler fits a diamond pickaxe (to pick up dismantled turtles)"
          return { type = "equip" }
        end
      end
    elseif not F.warnedPickaxe then
      F.warnedPickaxe = true
      F.note = "Assembler: no free upgrade side for a pickaxe (DISMANTLE needs one)"
    end
  end
  -- a craft job in flight
  local c = F.craft
  if c and c.assembler == from then
    c.lastSeen = now(F)
    if msg.state == "crafting" and msg.craft == c.id then
      -- a hammer round done: take its dust out (crafting needs every slot
      -- outside the grid empty), keep the hammer and ore in their cells
      if msg.round and msg.round ~= c.round then
        c.round, c.made = msg.round, (c.made or 0) + (msg.made or 0)
      end
      local keep = {}
      for cell in pairs(c.reply.grid) do keep[cell] = true end
      local ok, why = clearAssembler(F, from, keep)
      if not ok then F.note = "Craft " .. c.item .. ": " .. why end
      return { type = "continue", craft = c.id }
    elseif msg.state == "crafted" and msg.craft == c.id then
      endCraft(F, (c.made or 0) + (msg.made or 0))
      -- the next craft right away (not after its idle round trip)
      return startCraft(F, from) or { type = "ok" }
    elseif msg.state == "failed" then
      F.note = "Craft " .. c.item .. " failed: " .. tostring(msg.reason)
      endCraft(F, nil)
      F.craftPauseUntil = now(F) + CRAFT_PAUSE
      return { type = "ok" }
    elseif msg.state == "idle" then
      return c.reply -- lost on the way: say it again
    end
    return { type = "ok" }
  end
  local o = activeOrder(F)
  if o and o.state == "building" and o.assembler == from then o.lastSeen = now(F) end
  if msg.state == "failed" and o and o.state == "building" and o.assembler == from then
    failOrder(F, o, msg.reason or "assembler failed")
    return { type = "ok" }
  end
  if msg.state == "failed" then -- (a restart, nothing running): empty it
    clearAssembler(F, from)
    return { type = "ok" }
  end
  if msg.state == "idle" and o and o.state == "building" and o.assembler == from and o.lastReply then
    return o.lastReply
  end
  local reply = handleAssemblerStep(F, from, msg, o)
  if o and o.state == "building" and reply.type ~= "ok" then o.lastReply = reply end
  return reply
end

handleAssemblerStep = function(F, from, msg, o)
  if msg.state == "idle" then
    -- a build when its parts are all there, else make parts
    if not o or o.state ~= "queued" or next(M.missingParts(F, o.role)) then
      return startCraft(F, from) or { type = "ok" }
    end
    -- the new turtle gets its home slot with its install data: it can fly there
    -- without talking first (there may be no modem at the build spot)
    -- (a role without homes, e.g. the surveyor, starts right on the build spot)
    local noHome = C.ROLES[o.role].noHome
    local home = nil
    if not noHome then home = homes.claim(F, o.role, "order:" .. o.id) end
    if not noHome and not home then
      F.note = ("No free %s home: add one (monitor HOMES, `home %s` or $home)"):format(o.role, o.role)
      return { type = "ok" }
    end
    o.state, o.assembler, o.step, o.home, o.lastSeen = "building", from, 1, home and home.id, now(F)
    o.install = { role = o.role, order = o.id, trees = F.cfg.forester.trees,
                  wait = F.cfg.forester.wait, slot = home and slotFor(F, home) or nil, homeY = F.cfg.build.y,
                  host = o.role == "gps" and { x = home.x, y = home.y, z = home.z } or nil }
    F.deps.writeInstall(copy(o.install))
    o.from = startFor(F, o.role) -- AE2-style: skip what storage already has
    local steps = C.buildSteps(o.role, o.from)
    if #steps == 0 then -- a finished one from storage: onto the build spot as it is
      local item = C.turtleItem(o.role)
      local ok, why = stage(F, from, { [item] = 1 }, nil, { [item] = readyAccept(o.role) })
      if not ok then failOrder(F, o, why); return { type = "ok" } end
      o.step = "place"
      F.note = ("Build #%d: a finished %s from storage"):format(o.id, o.role)
      return { type = "place", order = o.id }
    end
    local ok, why = stage(F, from, stepItems(steps[1]))
    if not ok then failOrder(F, o, why); return { type = "ok" } end
    F.note = ("Building a %s turtle (#%d)%s"):format(o.role, o.id,
      o.from == 3 and ": a plain turtle from storage" or o.from == 2 and ": a computer from storage" or "")
    return stepReply(o, steps[1], 1)
  end
  if not o or o.state ~= "building" or msg.order ~= o.id then return { type = "ok" } end
  local steps = C.buildSteps(o.role, o.from)
  if msg.state == "crafted" and msg.step == o.step then
    if o.step < #steps then
      o.step = o.step + 1
      local keep = {}
      for cell in pairs(steps[o.step].keep or {}) do keep[cell] = true end
      local ok, why = stage(F, from, stepItems(steps[o.step]), keep)
      if not ok then failOrder(F, o, why); return { type = "abort" } end
      return stepReply(o, steps[o.step], o.step)
    end
    o.step = "place"
    return { type = "place", order = o.id }
  elseif msg.state == "placed" then
    local items, list = {}, {}
    local stock = F.deps.storage.list()
    for _, l in ipairs(C.ROLES[o.role].loadout) do
      local item = l[1] == "@sapling" and buildSapling(F) or l[1]
      if not l.optional or (stock[item] or 0) >= l[2] then
        items[item] = (items[item] or 0) + l[2]
        list[#list + 1] = { item, l[2] }
      end
    end
    local ok, why = stage(F, from, items)
    if not ok then failOrder(F, o, why); return { type = "abort" } end
    o.step = "loadout"
    return { type = "loadout", order = o.id, items = list }
  elseif msg.state == "powered" then
    o.state, o.lastReply, F.failStreak, o.builtAt = "built", nil, 0, now(F)
    F.note = ("Built a %s turtle (#%d); it is installing"):format(o.role, o.id)
    return { type = "ok" }
  end
  return { type = "ok" }
end

-- A new turtle asks where it lives: the first free home slot for its role.
local function assignHome(F, from, msg)
  local role = msg.role
  local h = homes.claim(F, role, from)
  if h then
    F.note = ("%s goes to %s home %d"):format(label(F, from), role, h.id)
    return { type = "home", home = slotFor(F, h), y = F.cfg.build.y, index = h.id }
  end
  F.note = ("No free %s home for %s: add one"):format(role, label(F, from))
  return { type = "wait" }
end

-- -------------------------------------------------------------- surveyor --
-- The surveyor drops a marker into a home chest; the base sees which input
-- chest it landed in. Draining is paused meanwhile, or the marker would move.
local MARK_TIMEOUT = 60

local function inputCounts(F)
  local S, counts = F.deps.storage, {}
  for _, name in ipairs(S.inputs and S.inputs() or {}) do
    local c = {}
    for _, it in pairs(S.slots(name)) do c[it.name] = (c[it.name] or 0) + it.count end
    counts[name] = c
  end
  return counts
end

function M.marking(F) return F.mark and now(F) < F.mark.untilTime end

-- The marker trick: on mark1 the base snapshots its home chests (and stops
-- emptying them); the turtle drops one item into the chest in front of it;
-- on mark2 the chest that gained something is the one. Returns its name.
local function markStart(F, from)
  F.mark = { from = from, untilTime = now(F) + MARK_TIMEOUT, snap = inputCounts(F) }
end
-- `marker`: the item it dropped. Only the chest that gained exactly one of
-- it counts; when another turtle unloads at the same moment (or two chests
-- match) it doesn't guess: nil, and the turtle tries again later.
local function markFind(F, from, marker)
  local mark = F.mark
  F.mark = nil
  if not mark or mark.from ~= from then return nil end
  local found, n = nil, 0
  for name, c in pairs(inputCounts(F)) do
    local before = mark.snap[name] or {}
    local gained = {}
    for item, k in pairs(c) do
      if k > (before[item] or 0) then gained[item] = k - (before[item] or 0) end
    end
    if marker then
      if gained[marker] == 1 then found, n = name, n + 1 end
    elseif next(gained) then
      found, n = name, n + 1
    end
  end
  if n ~= 1 then return nil end
  return found
end

local function handleSurveyor(F, from, msg)
  if msg.state == "mark1" then
    markStart(F, from)
    return { type = "ok" }
  elseif msg.state == "mark2" then
    local found = markFind(F, from, msg.marker)
    if not found or not msg.home then
      F.note = "Survey: marker not found in any home chest"
      return { type = "nomark" }
    end
    local h = homes.add(F, { x = msg.home.x, y = msg.home.y, z = msg.home.z, facing = msg.home.facing,
                             source = "survey", chest = found })
    F.note = ("Survey: home %d at %d,%d,%d (%s)"):format(h.id, h.x, h.y, h.z, found)
    return { type = "marked", chest = found, home = h.id }
  elseif msg.state == "surveyed" then
    local n = 0
    for _ in pairs(msg.homes or {}) do n = n + 1 end
    -- the installer drive is under the build spot
    local d = msg.drives and #msg.drives == 1 and msg.drives[1]
    if d then M.setBuildSpot(F, { x = d.x, y = d.y + 1, z = d.z }) end
    F.note = ("Survey done: %d homes%s; pick their roles under HOMES"):format(n,
      d and "" or (msg.drives and #msg.drives > 1 and ", several disk drives: build spot unknown"
                   or ", no disk drive found: build spot unknown"))
  end
  return { type = "ok" }
end

-- ------------------------------------------------------------- ore map --
-- Where turtle `id` lives, in the home frame: its home record, or nil (a
-- miner set up by hand: its reports can't be placed in the map).
local function homeOf(F, id)
  for _, h in ipairs(F.homes) do if h.owner == id then return h end end
end

-- A miner's map report, in its own frame (from its home, world axes):
-- { scans = { { x, y, z, r, ores = { { x, y, z, name }, ... } }, ... },
--   mined = { { x, y, z }, ... } }. Moved into the home frame and applied.
function M.applyMap(F, from, rep)
  local h = homeOf(F, from)
  if not h or type(rep) ~= "table" then return false end
  local function at(p) return { x = h.x + p.x, y = h.y + p.y, z = h.z + p.z, name = p.name, ore = p.ore, kind = p.kind } end
  for _, sc in ipairs(rep.scans or {}) do
    local ores = {}
    for _, o in ipairs(sc.ores or {}) do ores[#ores + 1] = at(o) end
    oremap.scan(F.map, at(sc), sc.r or 8, ores)
  end
  local mined = {}
  for _, p in ipairs(rep.mined or {}) do mined[#mined + 1] = at(p) end
  oremap.mined(F.map, mined)
  F.mapDirty = true
  return true
end

-- ------------------------------------------------------------------ finds --
-- What scouts saw that is worth a trip, besides ore: every block a scan
-- lists is in the map already (all but filler), so the finds are a view of
-- the map, worked out again only when the map changed. Blocks of one kind
-- within FIND_JOIN of each other are one site. In order of what matters.
M.FIND_KINDS = {
  { key = "portal", label = "stronghold portal room", names = { "minecraft:end_portal_frame" } },
  { key = "spawner", label = "spawner",
    names = { "minecraft:spawner", "minecraft:trial_spawner", "apotheosis:boss_spawner" } },
  -- (ATM10: Lootr's chests in structures; a plain chest only away from homes)
  { key = "loot", label = "loot chest", names = { "lootr:", "minecraft:vault" } },
  -- (any mod's budding block: amethyst, certus quartz, ...; named in the detail)
  { key = "geode", label = "geode", names = { "budding_" } },
  -- (brush it; its loot table says what is in it. The names as the server's
  -- jars have them: ATM10's Lootr replaces vanilla's sand and gravel;
  -- Allthemodium puts suspicious clay in ancient cities and suspicious soul
  -- sand in bastion treasure rooms)
  { key = "dig", label = "archaeology", names = { "allthemodium:suspicious_clay", "allthemodium:suspicious_soul_sand",
    "lootr:suspicious_sand", "lootr:suspicious_gravel", "minecraft:suspicious_sand", "minecraft:suspicious_gravel",
    "eternal_starlight:suspicious_dimslag", "eternal_starlight:suspicious_dusted_gravel" } },
  -- (any structure's telltale blocks: what it is, M.STRUCTURES says)
  { key = "structure", label = "structure", names = {}, min = 4 },
}

-- What turtles can tell a structure by: blocks the scanner sees and loot
-- tables the block reader reads (chests in or near it). `decisive`: one such
-- block settles it; `loot`: a loot table naming it settles it; `blocks`: telltale
-- blocks, `min` of them make a guess (shown with a "?"). Names match as parts
-- of block names ("_bed": every colour). In order: the first that fits wins.
M.STRUCTURES = {
  { name = "stronghold", decisive = { "minecraft:end_portal_frame" }, loot = { "stronghold" },
    blocks = { "stone_bricks", "minecraft:iron_bars", "infested_stone_bricks" }, min = 60 },
  { name = "ancient city", decisive = { "minecraft:reinforced_deepslate", "minecraft:sculk_shrieker", "minecraft:sculk_catalyst",
    "allthemodium:suspicious_clay" }, loot = { "ancient_city", "allthemodium:arch" }, blocks = { "deepslate_tiles", "deepslate_bricks", "minecraft:sculk" }, min = 30 },
  { name = "trial chambers", decisive = { "minecraft:trial_spawner", "minecraft:vault" }, loot = { "trial_chambers" },
    blocks = { "tuff_bricks", "copper_bulb", "copper_grate" }, min = 20 },
  { name = "mineshaft", loot = { "mineshaft" }, blocks = { "minecraft:rail", "minecraft:cobweb", "oak_fence" }, min = 8 },
  { name = "dungeon", loot = { "dungeon" }, blocks = { "mossy_cobblestone" }, spawner = true, min = 4 },
  { name = "ruined portal", loot = { "ruined_portal" }, blocks = { "obsidian", "minecraft:nether_portal" }, min = 4 },
  { name = "trail ruins", loot = { "trail_ruins" }, blocks = { "suspicious_gravel", "mud_bricks", "terracotta" }, min = 8 },
  { name = "desert pyramid", loot = { "desert_pyramid" }, blocks = { "chiseled_sandstone", "orange_terracotta" }, min = 8 },
  { name = "desert well", loot = { "desert_well" } },
  { name = "ocean ruins", loot = { "ocean_ruin" }, blocks = { "prismarine", "sea_lantern" }, min = 8 },
  { name = "campsite", loot = { "campsite" }, blocks = { "minecraft:campfire", "_bed" }, min = 3 },
  { name = "village", loot = { "village" },
    blocks = { "_bed", "smithing_table", "cartography_table", "minecraft:smoker", "fletching_table", "minecraft:bell",
               "minecraft:lectern", "minecraft:composter" }, min = 6 },
  -- the Nether and the End (turtles there need a base there: they can't
  -- cross a portal, and no modem reaches across dimensions)
  { name = "bastion", decisive = { "minecraft:gilded_blackstone", "allthemodium:suspicious_soul_sand" },
    loot = { "bastion", "allthemodium:arch2" }, blocks = { "blackstone", "basalt" }, min = 40 },
  { name = "nether fortress", loot = { "nether_bridge", "fortress" },
    blocks = { "minecraft:nether_bricks", "minecraft:nether_brick_fence", "nether_wart" }, min = 12 },
  { name = "end city", decisive = { "minecraft:end_rod", "minecraft:dragon_head" }, loot = { "end_city" },
    blocks = { "purpur" }, min = 12 },
  { name = "stone brick structure", blocks = { "stone_bricks" }, min = 24 },
}
local function nameHas(name, pats)
  for _, p in ipairs(pats or {}) do if name:find(p, 1, true) then return true end end
  return false
end
-- every structure's telltale block: what makes a "structure" site
for _, st in ipairs(M.STRUCTURES) do
  local names = M.FIND_KINDS[#M.FIND_KINDS].names
  for _, list in ipairs({ st.decisive or {}, st.blocks or {} }) do
    for _, n in ipairs(list) do names[#names + 1] = n end
  end
end

-- What a structure site is: name, sure, from the blocks around it (counts
-- by name: everything the scans saw there, spawners and portal frames too)
-- and the loot tables read near it; nil: no fit.
function M.classifyStructure(names, lootTables)
  local spawnerNear = false
  for name in pairs(names) do if name:find("spawner", 1, true) then spawnerNear = true end end
  for _, st in ipairs(M.STRUCTURES) do
    for name in pairs(names) do
      if nameHas(name, st.decisive) then return st.name, true end
    end
    for t in pairs(lootTables or {}) do
      if nameHas(t, st.loot) then return st.name, true end
    end
  end
  for _, st in ipairs(M.STRUCTURES) do
    local n = 0
    for name, c in pairs(names) do if nameHas(name, st.blocks) then n = n + c end end
    if n >= (st.min or 1) and (not st.spawner or spawnerNear) then return st.name, false end
  end
end
local FIND_JOIN = 24
-- what a suspicious block holds when the jar fixes it (Allthemodium's
-- processor lists: every suspicious clay gets loot table allthemodium:arch,
-- the allthemodium upgrade template; soul sand arch2, the vibranium one)
M.DIG_HOLDS = { ["allthemodium:suspicious_clay"] = "allthemodium smithing template",
                ["allthemodium:suspicious_soul_sand"] = "vibranium smithing template" }
local INSPECT_KINDS = { spawner = true, loot = true, dig = true } -- (what a block reader can tell more about)
local STRUCTURE_REACH = 32 -- what counts as around a structure site
local function findKind(name)
  for i, k in ipairs(M.FIND_KINDS) do
    for _, pat in ipairs(k.names) do
      -- ("lootr:" is a mod prefix; the rest are whole names or name parts;
      -- a structure's telltale blocks: parts)
      if name == pat or (pat:sub(-1) == ":" and name:sub(1, #pat) == pat)
         or ((pat:find(":", 1, true) == nil or k.key == "structure") and name:find(pat, 1, true)) then return i end
    end
  end
end

-- World position of a home-frame position: F.anchor (from $build) is where
-- (0,0,0) is; without it only Y is known (factory.cfg build.y).
local function toWorld(F, x, y, z)
  local a = F.anchor
  if a then return a.wx + x, a.wy + y, a.wz + z end
  return nil, absY(F, y), nil
end

-- A loot table as a structure name: "repurposed_structures:chests/dungeons/deep"
-- -> "dungeons deep (repurposed structures)", "minecraft:chests/simple_dungeon"
-- -> "simple dungeon".
function M.structureOf(lootTable)
  if lootTable == "allthemodium:arch" then return "ancient city (allthemodium template)" end
  if lootTable == "allthemodium:arch2" then return "bastion treasure room (vibranium template)" end
  local mod, path = tostring(lootTable):match("^([%w_]+):(.+)$")
  if not mod then return tostring(lootTable) end
  local what = path:gsub("^chests/", ""):gsub("[/_]", " ")
  if mod == "minecraft" then return what end
  return what .. " (" .. mod:gsub("_", " ") .. ")"
end

-- One line: what the inspections read at a site (nil: nothing yet).
function M.findDetail(f)
  local parts = {}
  local mobs = {}
  for m, n in pairs(f.mobs or {}) do mobs[#mobs + 1] = n > 1 and (m .. " x" .. n) or m end
  table.sort(mobs)
  if #mobs > 0 then parts[#parts + 1] = table.concat(mobs, ", ") end
  if f.structure then parts[#parts + 1] = f.structure end
  -- Lootr: "never opened" by anyone (LootrHasBeenOpened, when it was read):
  -- every player's loot is still in it. Who opened one is not readable on
  -- the server (LootrOpeners is only written for clients; Lootr 1.11.38,
  -- PLAN.md): an opened one may still hold yours, so it says nothing.
  if (f.unopened or 0) > 0 then parts[#parts + 1] = f.unopened .. " never opened" end
  if (f.unknown or 0) > 0 then parts[#parts + 1] = f.unknown .. " not inspected" end
  return #parts > 0 and table.concat(parts, "; ") or nil
end

-- { { kind, label, n, x, y, z (frame), wx, wy, wz (world, nil without an
-- anchor), dist (from the base) } }: by kind, then nearest first.
function M.finds(F)
  local map = F.map
  local a = F.anchor
  local stamp = tostring(map.rev or 0) .. ":" .. map.n .. ":" .. (a and (a.wx .. "," .. a.wy .. "," .. a.wz) or "-")
                .. ":" .. tostring(F.inspectedRev or 0)
  local seen = F.inspected or {}
  if F.findsCache and F.findsCache.stamp == stamp then return F.findsCache.list end
  local kindOf, sites = {}, {}
  oremap.each(map, function(x, y, z, name)
    local i = kindOf[name]
    if i == nil then i = findKind(name) or false; kindOf[name] = i end
    if not i then return end
    local site
    for _, st in ipairs(sites) do
      if st.i == i and math.abs(st.x - x) <= FIND_JOIN and math.abs(st.y - y) <= FIND_JOIN
         and math.abs(st.z - z) <= FIND_JOIN then
        st.n, st.sx, st.sy, st.sz = st.n + 1, st.sx + x, st.sy + y, st.sz + z
        site = st
        break
      end
    end
    if not site then
      site = { i = i, x = x, y = y, z = z, n = 1, sx = x, sy = y, sz = z, mobs = {}, loot = {}, unopened = 0, unknown = 0 }
      sites[#sites + 1] = site
    end
    if M.FIND_KINDS[i].key == "dig" and M.DIG_HOLDS[name] then
      site.mobs[M.DIG_HOLDS[name]] = (site.mobs[M.DIG_HOLDS[name]] or 0) + 1
    end
    if M.FIND_KINDS[i].key == "geode" then
      local kind = name:gsub("^[%w_]+:", ""):gsub("^flawless_", ""):gsub("^%a+_budding_", ""):gsub("^budding_", ""):gsub("_", " ")
      site.mobs[kind] = (site.mobs[kind] or 0) + 1 -- (shown like mobs: what kind, how many)
    end
    -- what an inspection read (or that it is still unknown)
    if INSPECT_KINDS[M.FIND_KINDS[i].key] then
      local r = seen[oremap.key(x, y, z)]
      if not r or r.err then site.unknown = site.unknown + 1
      else
        local mob = r.mob and (tostring(r.mob):gsub("^minecraft:", "") .. (r.effects and (" (" .. r.effects .. ")") or ""))
                 or (r.boss and (r.boss == "random" and "random boss" or ("boss " .. r.boss)))
        if mob then site.mobs[mob] = (site.mobs[mob] or 0) + 1 end
        if r.loot then site.loot[r.loot] = (site.loot[r.loot] or 0) + 1 end
        if r.opened == false then site.unopened = site.unopened + 1 end
      end
    end
  end)
  local list = {}
  for _, st in ipairs(sites) do
    local k = M.FIND_KINDS[st.i]
    if st.n >= (k.min or 1) then
      -- (the middle of the site: its blocks' average, whatever order the
      -- map lists them in)
      local x = math.floor(st.sx / st.n + 0.5)
      local y = math.floor(st.sy / st.n + 0.5)
      local z = math.floor(st.sz / st.n + 0.5)
      local wx, wy, wz = toWorld(F, x, y, z)
      list[#list + 1] = { i = st.i, kind = k.key, label = k.label, n = st.n, x = x, y = y, z = z,
                          wx = wx, wy = wy, wz = wz, dist = math.floor(math.sqrt(x * x + z * z) + 0.5),
                          mobs = st.mobs, loot = st.loot, unopened = st.unopened,
                          unknown = INSPECT_KINDS[k.key] and st.unknown or nil }
    end
  end
  -- structures: what the loot tables of chests in or near a site say
  for _, f in ipairs(list) do
    local near = {}
    for _, g in ipairs(list) do
      if g.loot and math.abs(g.x - f.x) <= 32 and math.abs(g.y - f.y) <= 32 and math.abs(g.z - f.z) <= 32 then
        for t in pairs(g.loot) do near[t] = true end
      end
    end
    local names = {}
    for t in pairs(near) do names[#names + 1] = M.structureOf(t) end
    table.sort(names)
    f.structure = #names > 0 and table.concat(names, ", ") or nil
    if f.kind == "structure" then
      -- (everything the scans saw around it)
      local around = {}
      oremap.around(map, f.x, f.y, f.z, STRUCTURE_REACH, function(_, _, _, name) around[name] = (around[name] or 0) + 1 end)
      local what, sure = M.classifyStructure(around, near)
      f.label = what and (what .. (sure and "" or "?")) or "structure"
      f.unsure = what and not sure or nil
    end
    f.detail = M.findDetail(f)
  end
  -- (a structure nothing fits, a few odd blocks: not worth a row)
  for i = #list, 1, -1 do if list[i].kind == "structure" and list[i].label == "structure" then table.remove(list, i) end end
  table.sort(list, function(p, q)
    if p.i ~= q.i then return p.i < q.i end
    if p.dist ~= q.dist then return p.dist < q.dist end
    return p.y < q.y
  end)
  F.findsCache = { stamp = stamp, list = list }
  return list
end

-- A find as JourneyMap reads it in chat (checked in JourneyMap 6.0.9,
-- WaypointParser: "[key:value, ...]" with name/x/y/z, values letters, digits,
-- spaces, quotes or a leading minus: no "-" inside a name, no "dim:" (its
-- value would hold a ":"; the overworld is the default)). nil: no anchor.
function M.findWaypoint(F, f)
  if not f.wx then return nil end
  local what = f.label
  local mobs = {}
  for m in pairs(f.mobs or {}) do mobs[#mobs + 1] = (m:gsub(" %(.*", "")) end
  table.sort(mobs)
  if #mobs > 0 then what = what .. " " .. table.concat(mobs, " ") end
  local name = (what .. " " .. f.n):gsub("[^%w ]", " "):gsub("  +", " ")
  -- (JourneyMap 6.0.9 splits each "key:value" on ":"; three parts with
  -- "dim:" are put back together as the dimension: dim:minecraft:the_nether)
  local dim = F.anchor and F.anchor.dim
  if type(dim) == "string" and dim:match("^[%w_]+:[%w_/]+$") then
    return ('[name:"%s", x:%d, y:%d, z:%d, dim:%s]'):format(name, f.wx, f.wy, f.wz, dim)
  end
  return ('[name:"%s", x:%d, y:%d, z:%d]'):format(name, f.wx, f.wy, f.wz)
end

-- ---------------------------------------------------------------- inspect --
local inspectFor
-- What a block reader can tell (oreminer: spawner mob, loot table, opened):
-- F.inspected = { ["x,y,z"] = { name, mob, effects, boss, loot, opened, err,
-- at } }, in the base's frame. INSPECT UNKNOWN on FINDS queues one job for
-- every spawner and loot chest not read yet (nearest first, up to
-- INSPECT_MAX); the miner routes through them a leg at a time (route.lua),
-- fuelling up at home between legs. Any miner takes it, bringing a block reader.
M.INSPECT_MAX = 64

-- every block in a queued or running inspect job (not to queue twice)
local function inspecting(F)
  local set = {}
  local function mark(j)
    for _, b in ipairs(j and j.inspect or {}) do set[oremap.key(b.x, b.y, b.z)] = true end
  end
  for _, j in ipairs(F.queue) do mark(j) end
  for _, t in pairs(F.turtles) do if t.state ~= "idle" and t.state ~= "done" then mark(t.job) end end
  return set
end

-- How many blocks queued or running inspect/collect jobs hold: a count off
-- the job lists (the screen's; never a walk over the map: live, FINDS took
-- forever with one on every redraw).
function M.inspectingCount(F)
  local n = 0
  for _ in pairs(inspecting(F)) do n = n + 1 end
  return n
end

-- the blocks worth reading not read (or being read) yet, nearest the base first
-- (walks the whole map: for INSPECT UNKNOWN's press, not for drawing)
function M.inspectTargets(F)
  local done, busy, out = F.inspected or {}, inspecting(F), {}
  oremap.each(F.map, function(x, y, z, name)
    local i = findKind(name)
    if i and INSPECT_KINDS[M.FIND_KINDS[i].key] then
      local k = oremap.key(x, y, z)
      if not done[k] and not busy[k] then out[#out + 1] = { x = x, y = y, z = z, name = name } end
    end
  end)
  table.sort(out, function(a, b)
    local da, db = a.x * a.x + a.z * a.z + a.y * a.y, b.x * b.x + b.z * b.z + b.y * b.y
    if da ~= db then return da < db end
    return oremap.key(a.x, a.y, a.z) < oremap.key(b.x, b.y, b.z)
  end)
  return out
end

-- A block reader for an inspect job: one in storage, or one a miner always
-- carries (READER picked); none: the base crafts one (it has the recipe).
local function readerInStorage(F)
  local ok, stock = pcall(F.deps.storage.list)
  return ok and type(stock) == "table" and (stock[C.READER_ITEM] or 0) > 0
end
local function canInspect(F, id)
  if not homeOf(F, id) then return false end
  return M.hasAccessory(F, id, "READER") or readerInStorage(F)
end

-- A queued INSPECT / COLLECT job and why it hasn't gone out yet (live: "Nothing
-- left to inspect" while all 15 were in a queued job no miner could take: no
-- block reader anywhere, every miner on AUTO MINE). nil: none queued.
-- Why a waiting job hasn't gone out: what it needs that isn't there (an
-- inspect job's block reader), else no free miner, else its place in line.
-- `stock`: storage as last read (the screen passes it: drawing reads no
-- peripheral); nil: storage asked now.
function M.jobWaiting(F, j, stock)
  if j.inspect and not j.collect then
    local haveReader
    if stock then haveReader = (stock[C.READER_ITEM] or 0) > 0 else haveReader = readerInStorage(F) end
    for id in pairs(F.turtles) do if M.hasAccessory(F, id, "READER") then haveReader = true end end
    if not haveReader then
      return (F.toolWants or {})[C.READER_ITEM] and "no block reader yet: the base crafts one (FACTORY: raw needed)"
             or "no block reader in storage"
    end
  end
  local free = 0
  for id, t in pairs(F.turtles) do
    if (t.role or "miner") == "miner" and (t.state == "idle" or t.state == "done") and homeOf(F, id) then free = free + 1 end
  end
  if free == 0 then return ("no free miner (Auto share %d%%)"):format(F.autoShare or 100) end
  local pos = 0
  for i, q in ipairs(F.queue) do if q == j then pos = i end end
  return pos <= 1 and "next free miner takes it" or ("#%d in line"):format(pos)
end
function M.inspectWaiting(F, stock)
  for _, j in ipairs(F.queue) do
    if j.inspect then return j, M.jobWaiting(F, j, stock) end
  end
end

function M.inspectUnknown(F)
  local all = M.inspectTargets(F)
  if #all == 0 then
    local j, why = M.inspectWaiting(F)
    F.note = j and ("Already queued: #%d %s; waiting: %s"):format(j.id, M.jobText(j), why) or "Nothing left to inspect"
    return nil
  end
  local list = {}
  for i = 1, math.min(M.INSPECT_MAX, #all) do list[i] = all[i] end
  -- (the job brings its own block reader: fetched with its supply, given
  -- back with its last unload)
  local job = { inspect = list, tools = { C.READER_ITEM }, lanes = 0, length = 0, id = F.nextJobId }
  F.nextJobId = F.nextJobId + 1
  F.queue[#F.queue + 1] = job
  local reader = readerInStorage(F)
  for id in pairs(F.turtles) do if M.hasAccessory(F, id, "READER") then reader = true end end
  if not reader and recipes.CRAFT[C.READER_ITEM] then
    F.toolWants = F.toolWants or {}
    F.toolWants[C.READER_ITEM] = true
  end
  F.note = ("Queued: inspect %d of %d unknown%s"):format(#list, #all,
    reader and "" or " (crafting a block reader for it first)")
  return job
end

-- ------------------------------------------------------- collect spawners --
-- COLLECT SPAWNERS on FINDS: a miner takes empty Cardboard Boxes, boxes each
-- spawner a block reader has read (its mob known) and brings it home: the
-- INSPECT job's route and legs (job.inspect = the blocks, job.collect = what
-- to do there). A mob filter picks which: every mob on, unless switched
-- off (F.mobsOff[key]). Collected: F.inspected[k].collected, off the map.
function M.mobKey(r)
  if r.boss then return "boss" end
  return r.mob and (tostring(r.mob):gsub("^minecraft:", "")) or nil
end
local function spawnersRead(F)
  local out = {}
  for k, r in pairs(F.inspected or {}) do
    local key = M.mobKey(r)
    if key and not r.collected and C.SPAWNER_BLOCKS[r.name or ""] then
      local x, y, z = oremap.unkey(k)
      if oremap.get(F.map, x, y, z) == r.name then out[#out + 1] = { x = x, y = y, z = z, name = r.name, key = key } end
    end
  end
  return out
end
-- FINDS' mob filter: { { key, n, off } }, most first
function M.spawnerMobs(F)
  local by = {}
  for _, sp in ipairs(spawnersRead(F)) do by[sp.key] = (by[sp.key] or 0) + 1 end
  local list = {}
  for key, n in pairs(by) do list[#list + 1] = { key = key, n = n, off = (F.mobsOff or {})[key] == true } end
  table.sort(list, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.key < b.key end)
  return list
end
function M.toggleMob(F, key)
  F.mobsOff = F.mobsOff or {}
  F.mobsOff[key] = (not F.mobsOff[key]) or nil
  F.note = ("Collect %s spawners: %s"):format(key, F.mobsOff[key] and "OFF" or "ON")
end
-- the spawners to collect: read, mob on, not in a job; nearest the base first
function M.collectTargets(F)
  local busy, out = inspecting(F), {}
  for _, sp in ipairs(spawnersRead(F)) do
    if not (F.mobsOff or {})[sp.key] and not busy[oremap.key(sp.x, sp.y, sp.z)] then out[#out + 1] = sp end
  end
  table.sort(out, function(a, b)
    local da, db = a.x * a.x + a.z * a.z + a.y * a.y, b.x * b.x + b.z * b.z + b.y * b.y
    if da ~= db then return da < db end
    return oremap.key(a.x, a.y, a.z) < oremap.key(b.x, b.y, b.z)
  end)
  return out
end
function M.collectSpawners(F)
  local all = M.collectTargets(F)
  if #all == 0 then F.note = "No spawners to collect (INSPECT UNKNOWN reads their mobs first)"; return nil end
  local ok, stock = pcall(F.deps.storage.list)
  local boxes = ok and type(stock) == "table" and stock[C.BOX_ITEM] or 0
  if boxes == 0 then F.note = "No Cardboard Boxes in storage (Mekanism)"; return nil end
  local list = {}
  for i = 1, math.min(M.INSPECT_MAX, #all, boxes) do
    local sp = all[i]
    list[i] = { x = sp.x, y = sp.y, z = sp.z, name = sp.name }
  end
  local job = { inspect = list, collect = true, items = { [C.BOX_ITEM] = #list }, lanes = 0, length = 0, id = F.nextJobId }
  F.nextJobId = F.nextJobId + 1
  F.queue[#F.queue + 1] = job
  F.note = ("Queued: collect %d of %d spawner%s"):format(#list, #all, #all == 1 and "" or "s")
  return job
end

-- the blocks of an inspect job, in the miner's frame (from its home)
inspectFor = function(F, id, job)
  if not job.inspect then return nil end
  local h = homeOf(F, id)
  if not h then return nil end
  local out = {}
  for i, b in ipairs(job.inspect) do out[i] = { x = b.x - h.x, y = b.y - h.y, z = b.z - h.z, name = b.name } end
  return out
end

-- what a miner read (its frame) into F.inspected (the base's frame)
function M.storeInspected(F, id, list)
  local h = homeOf(F, id)
  if not h or type(list) ~= "table" then return end
  F.inspected = F.inspected or {}
  for _, r in ipairs(list) do
    if type(r) == "table" and r.x and r.y and r.z then
      local k = oremap.key(h.x + r.x, h.y + r.y, h.z + r.z)
      if r.collected then -- (a collect job: boxed and brought home: gone from the world)
        F.inspected[k] = F.inspected[k] or { name = r.name }
        F.inspected[k].collected, F.inspected[k].at = true, now(F)
        oremap.mined(F.map, { { x = h.x + r.x, y = h.y + r.y, z = h.z + r.z } })
        F.findsCache, F.mapDirty = nil, true
      elseif r.err and F.inspected[k] and (F.inspected[k].mob or F.inspected[k].boss) then
        F.inspected[k].err = r.err -- (a collect that failed: what was read stays)
      else
        F.inspected[k] = { name = r.name, mob = r.mob, effects = r.effects, boss = r.boss, loot = r.loot,
                           opened = r.opened, err = r.err, at = now(F) }
      end
    end
  end
  F.inspectedRev = (F.inspectedRev or 0) + 1
end

-- The known ores a job of turtle `id` should go for first, nearest its home,
-- held for the job; in the turtle's own frame. (A job wanting `quantity`
-- gets a few more than that: some may be gone.)
local KNOWN_MAX = 64
local KNOWN_BELOW = 8 -- known ores this far below the home at least (never up through the base)
local function knownFor(F, id, job)
  if job.scout or job.inspect then return nil end -- (it maps / reads; it digs nothing)
  local h = homeOf(F, id)
  if not h then return nil end
  local max = job.quantity and math.min(KNOWN_MAX, job.quantity * 2) or KNOWN_MAX
  oremap.release(F.map, job.id) -- (a job handed out again: its own holds are its again)
  local list = oremap.find(F.map, h, job.only, max, { y = h.y - KNOWN_BELOW })
  if #list == 0 then return nil end
  oremap.hold(F.map, list, job.id)
  F.mapDirty = true
  local out = {}
  for i, o in ipairs(list) do out[i] = { x = o.x - h.x, y = o.y - h.y, z = o.z - h.z, name = o.name } end
  return out
end

-- ------------------------------------------------------------- protocol --
-- Turtles always talk first, while at home; the reply says what to do next.
-- Every decision starts from what storage holds now (see storage.lua).
local function freshStorage(F)
  local S = F.deps.storage
  if S and S.forget then S.forget() end
end

function M.handle(F, from, msg)
  if type(msg) ~= "table" or msg.type ~= "status" then return nil end
  freshStorage(F)
  -- what a miner saw and dug (with any status; "map" is a miner out on a job,
  -- in wireless reach: only that, its record stays as it was)
  if msg.map then M.applyMap(F, from, msg.map) end
  if msg.state == "map" then
    if F.turtles[from] then F.turtles[from].seen = now(F) end
    return { type = "ok" }
  end
  local prev = F.turtles[from] or {}
  F.turtles[from] = { id = from, label = msg.label, role = msg.role or prev.role or "miner",
                      state = msg.state, fuel = msg.fuel, mined = msg.mined or 0,
                      minedBy = type(msg.minedBy) == "table" and msg.minedBy or nil,
                      -- (idle means idle: the job it reports then is its last one)
                      job = (msg.state ~= "idle" and msg.state ~= "done") and msg.job or nil,
                      seen = now(F), version = msg.version,
                      delivered = msg.total or prev.delivered,
                      inv = msg.inv or prev.inv, -- (the assembler's slots)
                      chest = msg.chest or prev.chest, -- the chest it claimed itself
                      -- (picked on the TURTLES tab: the base's, not the turtle's)
                      accessories = prev.accessories, shear = prev.shear }
  local t = F.turtles[from]
  local reply = { type = "ok" }
  if msg.inspected then M.storeInspected(F, from, msg.inspected) end
  if type(msg.floor) == "number" then
    -- a miner found the floor (bedrock top, from its home): in world Y; the
    -- highest seen (a floor is ragged)
    local h = homeOf(F, from)
    if h then
      local wy = absY(F, h.y + msg.floor)
      if not F.floorY or wy > F.floorY then F.floorY = wy end
    end
  end
  if msg.state ~= "supply" then -- it has taken its delivery: its chest may be emptied
    for chest, h in pairs(F.held or {}) do if h.by == from then F.held[chest] = nil end end
  end

  -- a built turtle reporting for the first time: its order is done, and its
  -- reserved home slot now belongs to it. (`buildOrder` is the order a turtle
  -- was built by; the assembler's `order` is the build it is working on.)
  if msg.buildOrder then
    for _, o in ipairs(F.orders) do
      if o.id == msg.buildOrder and not o.arrived then
        o.arrived = true
        homes.handOver(F, "order:" .. o.id, from)
      end
    end
  end

  local dm = F.dismantle
  local safe = msg.state == "idle" or msg.state == "done" or msg.state == "resting"
  if dm and dm.id == from and dm.state == "asked" and safe and t.role ~= "assembler"
     and not buildingOrder(F) and not F.craft then
    dm.state = "told"
    local asm
    for id, tt in pairs(F.turtles) do if tt.role == "assembler" then asm = id end end
    return { type = "dismantle", assembler = asm }
  elseif dm and dm.id == from and msg.state == "dismantling" then
    if msg.toBuildSpot then
      dm.state, dm.since = "coming", now(F)
      F.note = ("%s is flying to the build spot to be taken apart"):format(label(F, from))
    else
      dismantled(F, from, "switched off where it is (its things in the chest next to it, or in itself): pick it up")
    end
    return { type = "ok" }
  end
  if msg.wantFuel then
    reply = M.deliverFuel(F, from, msg.wantFuel)
  elseif msg.state == "supply" then
    reply = M.supply(F, from, msg.supply or {}, msg.have)
  elseif (msg.state == "mark1" or msg.state == "mark2") and t.role ~= "surveyor" then
    -- a turtle tells which chest is its home's (the mailbox)
    if msg.state == "mark1" then
      markStart(F, from)
    else
      local found = markFind(F, from, msg.marker)
      local home, other
      for _, h in ipairs(F.homes) do if h.owner == from then home = h end end
      for _, h in ipairs(F.homes) do if found and h.chest == found and h ~= home then other = h end end
      if found and home and other then
        -- the chest of ANOTHER home: it stands there, not at its own (live:
        -- the Nether homes side by side, one block apart, all alike; miner-17
        -- one off took its fuel from the wrong chest, two miners claimed one
        -- chest). Where it is, from its own home: the turtle corrects its
        -- position and goes home. (Homes are in one frame, the world's axes.)
        reply = { type = "elsewhere", chest = found,
                  offset = { x = other.x - home.x, y = other.y - home.y, z = other.z - home.z } }
        F.note = ("%s is at home %d's spot, not its own (%d): sent home"):format(label(F, from), other.id, home.id)
      elseif found then
        -- the chest belongs to its home (one turtle, one home, one chest);
        -- the turtle's own record only for one without a home
        if home then home.chest = found else t.chest = found end
        F.note = ("%s's home chest: %s"):format(label(F, from), found)
        reply = { type = "marked", chest = found }
      else
        reply = { type = "nomark" }
      end
    end
  elseif msg.state == "new" then
    reply = assignHome(F, from, msg)
  elseif msg.state == "registerHome" then
    reply = registerHome(F, from, msg)
  elseif t.role == "assembler" then
    reply = handleAssembler(F, from, msg)
  elseif t.role == "surveyor" then
    reply = handleSurveyor(F, from, msg)
  elseif t.role == "forester" then
    if msg.state == "resting" and msg.delivered then
      F.totals.logs = (F.totals.logs or 0) + msg.delivered
    end
    if msg.state == "resting" then
      reply.plant = (F.saplings and #F.saplings > 0) and F.saplings or false
    end
  else -- miner
    if msg.state == "done" and msg.job and msg.job.id and not F.counted[msg.job.id] then
      F.counted[msg.job.id] = true
      oremap.release(F.map, msg.job.id)
      local k = oreKey(msg.job)
      if type(msg.minedBy) == "table" then -- (by kind: what it dug)
        for kind, n in pairs(msg.minedBy) do
          if type(n) == "number" then F.totals[kind] = (F.totals[kind] or 0) + n end
        end
      else -- (a turtle from before minedBy)
        F.totals[k] = (F.totals[k] or 0) + (msg.mined or 0)
      end
      if msg.job.rule then F.ruleJobs[msg.job.rule] = nil end
      M.scoutDone(F, msg.job, msg.lanesDone) -- (scout or auto-mine: lanes covered)
      F.note = ("%s finished: %d %s"):format(label(F, from), msg.mined or 0, k)
    end
    if msg.state == "no tool" and msg.job and msg.job.collect then
      -- no empty Cardboard Boxes to be had: the base can't craft them
      t.job = nil
      F.note = ("%s got no empty Cardboard Boxes: collect cancelled"):format(label(F, from))
    elseif msg.state == "no tool" and msg.job then
      -- it couldn't get the job's tools: back to the front, for when there are
      table.insert(F.queue, 1, msg.job)
      t.job = nil
      -- (only what storage has none of is crafted: one it couldn't take from
      -- its chest is still in storage)
      local ok, stock = pcall(F.deps.storage.list)
      stock = ok and type(stock) == "table" and stock or {}
      local crafting = {}
      for _, item in ipairs(msg.job.tools or {}) do
        if (stock[item] or 0) == 0 and recipes.CRAFT[item] then
          F.toolWants = F.toolWants or {}; F.toolWants[item] = true
          crafting[#crafting + 1] = item
        end
      end
      F.note = ("%s had no %s for its job%s"):format(label(F, from), table.concat(msg.need or msg.job.tools or {}, ", "),
        #crafting > 0 and ": crafting one" or " (storage has one: next time)")
    elseif msg.state == "no fuel" and msg.job then
      oremap.release(F.map, msg.job.id)
      table.insert(F.queue, 1, msg.job) -- back to the front for someone else
      t.noFuel, t.job = msg.fuel or 0, nil
      F.note = ("%s needs fuel (~%d) for jobs"):format(label(F, from), msg.need or 0)
    elseif msg.state == "idle" or msg.state == "done" then
      F.stopFor[from] = nil
      local prevNoFuel = prev.noFuel
      if prevNoFuel and (msg.fuel or 0) <= prevNoFuel then
        t.noFuel = prevNoFuel -- still too little fuel: no job for it
      elseif msg.state == "idle" and #F.queue > 0 then
        -- the first job it can do (an inspect job needs a block reader and a home)
        local pick
        for i, j in ipairs(F.queue) do
          if not j.inspect or (j.collect and homeOf(F, from)) or canInspect(F, from) then pick = i; break end
        end
        if pick then
          local job = table.remove(F.queue, pick)
          t.job, t.mined, t.state = job, 0, "assigned"
          F.note = ("%s took job: %s"):format(label(F, from), M.jobText(job))
          reply = { type = "job", job = job, known = knownFor(F, from, job), inspect = inspectFor(F, from, job) }
        end
      end
    elseif F.stopFor[from] then
      F.stopFor[from] = nil
      F.note = "Stop delivered to " .. label(F, from)
      reply = { type = "stop" }
    end
  end

  -- code updates, only at safe points (between jobs / rounds / builds)
  local D = F.deps.dist
  local safe = msg.state == "idle" or msg.state == "done" or msg.state == "resting"
  if D and D.version and msg.version ~= D.version and safe and reply.type ~= "job"
     and not (t.role == "assembler" and buildingOrder(F)) then
    reply.update = { version = D.version, files = D.files }
  end
  return reply
end

-- Fuel on request: push `need` fuel worth of charcoal, then coal (see
-- oreconf.FUEL_ORDER) from storage straight into the turtle, if it is on the
-- wired network. Coal below the furnaces' reserve is the turtles' anyway.
-- Returns the reply for the turtle.
function M.deliverFuel(F, from, need)
  local S = F.deps.storage
  local name = S.findTurtle and S.findTurtle(from)
  if not name then
    F.note = ("%s wants fuel but isn't on the network: its modem is off"):format(label(F, from))
    return { type = "nofuel", reason = "my modem is off: right-click it; if only I touch it, it switches "
      .. "off whenever I leave, so put a barrel or chest against it too" }
  end
  local stock = S.list()
  local given = 0
  for _, item in ipairs(C.FUEL_ORDER) do
    if given >= need then break end
    local per = C.FUEL[item]
    local n = math.min(stock[item] or 0, math.ceil((need - given) / per), 64)
    if n > 0 then given = given + per * S.send(name, item, n) end
  end
  if given == 0 then
    F.note = ("%s wants fuel; storage has none"):format(label(F, from))
    return { type = "nofuel", reason = "no coal or charcoal in storage" }
  end
  F.note = ("Gave %s %d fuel"):format(label(F, from), given)
  return { type = "fuel", fuel = given }
end

-- How much of `item` the factory has, counting what the furnaces and hammers
-- turn it into: a rule for raw iron also counts iron dust and iron ingots
-- (they get smelted as soon as they arrive).
function M.stockOf(stock, item)
  local seen, n = {}, 0
  local function add(i) if i and not seen[i] then seen[i] = true; n = n + (stock[i] or 0) end end
  add(item)
  local dust = recipes.hammerDust(item)
  add(dust)
  local s = recipes.smelt(item)
  add(s and s.out)
  local ds = dust and recipes.smelt(dust)
  add(ds and ds.out)
  return n
end

-- Turtles of `role` that count for the fleet: seen recently, or built and on
-- their way.
function M.fleetCount(F, role)
  local have = 0
  for _, t in pairs(F.turtles) do
    if t.role == role and now(F) - (t.seen or 0) < TURTLE_GONE then have = have + 1 end
  end
  for _, o in ipairs(F.orders) do
    if o.role == role and o.state == "built" and not o.arrived then have = have + 1 end
  end
  return have
end

-- ------------------------------------------------------------------ tick --
-- Periodic work: drain input chests, queue jobs for rules below their minimum,
-- order turtles for fleet targets that aren't met.
local function jobActive(F, id)
  for _, j in ipairs(F.queue) do if j.id == id then return true end end
  for _, t in pairs(F.turtles) do
    if t.job and t.job.id == id and t.state ~= "idle" and t.state ~= "done" then return true end
  end
  return false
end

local DISMANTLE_TIMEOUT = 3600 -- seconds before giving up on a turtle to take apart

function M.tick(F)
  freshStorage(F)
  local S = F.deps.storage
  keepShare(F, "scout", F.scoutAuto and F.scoutAuto.on)
  keepShare(F, "mine", F.mineAuto and F.mineAuto.on)
  autoScout(F)
  autoMine(F)
  if F.dismantle and now(F) - (F.dismantle.since or 0) > DISMANTLE_TIMEOUT then
    F.note = ("Gave up taking %s apart (it didn't come)"):format(label(F, F.dismantle.id))
    F.dismantle = nil
  end
  if not M.marking(F) then M.serviceChests(F) end -- (a marker must stay put)
  local stock = S.list()
  local cfgp = F.cfg.production or {}
  if cfgp.enabled ~= false and S.furnaces then
    F.prod.report = {}
    F.prod.furnaces = production.smelt(S, cfgp, F.hammer, stock, F.tinyFuel, F.prod.report)
    stock = S.list()
  end
  -- a craft job whose assembler went silent
  if F.craft and now(F) - (F.craft.lastSeen or 0) > BUILD_TIMEOUT then
    F.note = "Craft " .. F.craft.item .. ": assembler silent"
    endCraft(F, nil)
  end
  -- a rule's job that nobody has any more (its "done" got lost, the turtle is
  -- gone) must not block the rule forever
  for i, id in pairs(F.ruleJobs) do
    if not jobActive(F, id) then F.ruleJobs[i] = nil end
  end
  -- ores held for a job nobody has any more (its turtle gone, its "done" lost)
  for id in pairs(oremap.holders(F.map)) do
    if not jobActive(F, id) then oremap.release(F.map, id); F.mapDirty = true end
  end
  -- a built turtle that never reported in (live: #4 and #5, switched on and
  -- never seen: the assembler had placed an old turtle instead): built again;
  -- until then it counts for the fleet and holds its home
  for _, b in ipairs(F.orders) do
    if b.state == "built" and not b.arrived and now(F) - (b.builtAt or b.lastSeen or 0) > ARRIVE_TIMEOUT then
      homes.release(F, "order:" .. b.id)
      b.state, b.step, b.assembler, b.install, b.builtAt, b.home = "queued", 0, nil, nil, nil, nil
      F.note = ("Build #%d: its turtle never reported in; building it again"):format(b.id)
    end
  end
  -- a build whose assembler went silent
  local o = buildingOrder(F)
  if o and now(F) - (o.lastSeen or 0) > BUILD_TIMEOUT then
    failOrder(F, o, "assembler silent for " .. BUILD_TIMEOUT .. "s")
  end
  for i, rule in ipairs(F.cfg.rules) do
    if M.stockOf(stock, rule.item) < rule.min and not F.ruleJobs[i] then
      local job = copy(rule.job)
      job.rule = i
      M.queueJob(F, job)
      F.ruleJobs[i] = job.id
      F.note = ("Low on %s: queued %s"):format(rule.item, M.jobText(job))
    end
  end
  if now(F) - (F.lastFail or -math.huge) >= RETRY_AFTER and (F.failStreak or 0) < MAX_FAILS then
    local open = {}
    for _, ord in ipairs(F.orders) do
      if ord.state == "queued" or ord.state == "building" then open[ord.role] = true end
    end
    for role, want in pairs(F.cfg.fleet) do
      local have = M.fleetCount(F, role)
      if have < want and not open[role] and not next(M.missingParts(F, role)) then
        M.orderTurtle(F, role)
        break
      end
    end
  end
  return stock
end

return M
