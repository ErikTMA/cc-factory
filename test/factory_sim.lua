-- End-to-end harness: the whole factory with the real code everywhere.
--
-- Base: factory.lua + storage.lua + dist.lua over a fake peripheral network
-- (barrels, a turtle home chest, the assembler on a wired modem, the installer disk
-- drive). Assembler: assembler.lua on a crafty turtle that crafts the way CC
-- does (only the 3x3 window may hold items). New turtles boot like CC: from the
-- disk under the build spot if it has a startup file, else their own
-- startup.lua; os.reboot reboots them. Everything runs as coroutines.
--
-- Usage: lua factory_sim.lua <repo dir>
local REPO = arg[1] or ".."

local failures = 0
local function check(cond, msg)
  if cond then print("  ok   " .. msg) else print("  FAIL " .. msg); failures = failures + 1 end
end
local function readFile(path) local f = assert(io.open(path)); local s = f:read("*a"); f:close(); return s end
local VERBOSE = os.getenv("VERBOSE")

-- ------------------------------------------------------------ serialize --
local function ser(v)
  if type(v) == "table" then
    local p = {}
    for k, x in pairs(v) do p[#p + 1] = "[" .. ser(k) .. "]=" .. ser(x) end
    return "{" .. table.concat(p, ",") .. "}"
  elseif type(v) == "string" then return string.format("%q", v) end
  return tostring(v)
end
local textutils = { serialize = ser, unserialize = function(s) return load("return " .. s)() end }

-- ------------------------------------------------------------------- vfs --
-- A computer's filesystem: a flat table path -> content, plus mounts
-- (e.g. disk -> the disk's table). A table in SPACE has CC's space limit:
-- writing past it fails with "Out of space", like the game.
local SPACE = setmetatable({}, { __mode = "k" })
local function used(t, skip)
  local n = 0
  for k, c in pairs(t) do if k ~= skip then n = n + #c end end
  return n
end
local function newFS(files, mounts)
  mounts = mounts or {}
  local function norm(p) p = p:gsub("^/+", ""):gsub("/+$", ""); return p end
  local function resolve(p)
    p = norm(p)
    local first, rest = p:match("^([^/]+)/?(.*)$")
    if first and mounts[first] then return mounts[first], rest end
    return files, p
  end
  local fs = {}
  function fs.combine(a, b) a, b = norm(a), norm(b); if a == "" then return b end; if b == "" then return a end; return a .. "/" .. b end
  function fs.getDir(p) p = norm(p); return p:match("^(.*)/[^/]*$") or "" end
  function fs.exists(p)
    local t, r = resolve(p)
    if r == "" then return true end
    if t[r] then return true end
    for k in pairs(t) do if k:sub(1, #r + 1) == r .. "/" then return true end end
    return false
  end
  function fs.isDir(p) local t, r = resolve(p); return fs.exists(p) and t[r] == nil end
  function fs.isReadOnly(p) return norm(p) == "rom" or norm(p):sub(1, 4) == "rom/" end
  function fs.isDriveRoot(p) p = norm(p); return p == "" or mounts[p] ~= nil end
  function fs.makeDir() end
  function fs.list(p)
    local t, r = resolve(p)
    local out, seen = {}, {}
    local prefix = r == "" and "" or r .. "/"
    for k in pairs(t) do
      if k:sub(1, #prefix) == prefix then
        local name = k:sub(#prefix + 1):match("^([^/]+)")
        if name and not seen[name] then seen[name] = true; out[#out + 1] = name end
      end
    end
    table.sort(out)
    return out
  end
  function fs.open(p, mode)
    local t, r = resolve(p)
    if mode == "r" then
      if not t[r] then return nil end
      local c = t[r]
      return { readAll = function() return c end, close = function() end }
    end
    local buf = { mode == "a" and t[r] or nil }
    local size = #(buf[1] or "")
    return { write = function(s)
               size = size + #s
               if SPACE[t] and used(t, r) + size > SPACE[t] then error("Out of space", 2) end
               buf[#buf + 1] = s
             end,
             close = function() t[r] = table.concat(buf) end }
  end
  function fs.delete(p)
    local t, r = resolve(p)
    for k in pairs(t) do if k == r or k:sub(1, #r + 1) == r .. "/" then t[k] = nil end end
  end
  function fs.move(a, b) local ta, ra = resolve(a); local tb, rb = resolve(b); tb[rb] = ta[ra]; ta[ra] = nil end
  function fs.copy(a, b) local ta, ra = resolve(a); local tb, rb = resolve(b); tb[rb] = ta[ra] end
  return fs
end

-- ----------------------------------------------------------------- world --
local DIRS = { [0] = { 0, -1 }, { 1, 0 }, { 0, 1 }, { -1, 0 } } -- dx, dz; 0 = north
local W = { b = {}, inv = {}, turtles = {}, clock = 0 }
local function k(x, y, z) return x .. "," .. y .. "," .. z end
function W.get(x, y, z) return W.b[k(x, y, z)] end
function W.set(x, y, z, v) W.b[k(x, y, z)] = v end

-- Inventories (chests, barrels) live at a position and have a peripheral name.
-- How many an item stacks to (as the game: tools 1, pearls 16, most 64).
local function maxStack(item)
  if item:find("_pickaxe$") or item:find("_hammer$") or item:find("_axe$") or item:find("_shovel$")
     or item:find("^computercraft:turtle") or item:find("^computercraft:pocket") then return 1 end
  if item:find("ender_pearl$") or item:find("egg$") or item:find("snowball$") then return 16 end
  return 64
end
W.maxStack = maxStack

-- An inventory, as strict as the game:
--   limit: what a slot holds of a 64-stack item (64; a Sophisticated barrel
--     with stack upgrades 64 x multiplier; a Functional Storage drawer slot
--     64 x its stacks). An item holds limit * its max stack / 64 (pearls 16
--     in a plain barrel), and 1 of an item that doesn't stack.
--   drawer: a slot holding an item refuses any other; `locked[slot] = item`
--     keeps it even empty (then CC doesn't list it).
--   loose: (Sophisticated, Core 1.5.35 InventoryHandlerSlotTracker) an insert
--     IGNORES the slot asked for: into stacks of the same item first, then
--     the lowest empty slot (a TreeSet).
--   Others, through CC with no slot asked: the first slot that takes it, in
--     slot order; with a slot: only that one.
--   voidSlot: (a drawer's void upgrade) takes a matching item and deletes it.
-- Stacks merge only with the same components (nbt), which a move keeps.
local function newInv(name, x, y, z, size, opts)
  opts = opts or {}
  local I = { name = name, slots = {}, size = size or 27, x = x, y = y, z = z,
              limit = opts.limit or 64, drawer = opts.drawer, loose = opts.loose, locked = opts.locked or {} }
  W.inv[name] = I
  if x then W.invAt = W.invAt or {}; W.invAt[k(x, y, z)] = I; W.set(x, y, z, name:match("^(.-)_%d+$")) end
  function I.cap(item)
    local m = maxStack(item)
    if m == 1 and not I.drawer then return 1 end
    return math.floor(I.limit * m / 64)
  end
  local function fits(i, item, nbt)
    local s = I.slots[i]
    if I.locked[i] and I.locked[i] ~= item then return false end
    if not s then return true end
    return s.name == item and s.nbt == nbt
  end
  -- `proto`: the stack it comes from (its components go along)
  function I.insert(item, n, toSlot, proto)
    local nbt = proto and proto.nbt
    local moved = 0
    local order = {}
    if toSlot and not I.loose then
      order = { toSlot }
    else
      for i = 1, I.size do order[#order + 1] = i end
    end
    local cap = I.cap(item)
    -- loose: stacks of it first, then empty slots; else one pass in slot order
    local passes = I.loose and 2 or 1
    for pass = 1, passes do
      for _, i in ipairs(order) do
        if moved >= n then return moved end
        local s = I.slots[i]
        if i == I.voidSlot then
          local matches = false
          for j, o in pairs(I.slots) do if j ~= i and o.name == item then matches = true end end
          if matches then I.voided = (I.voided or 0) + (n - moved); return n end
        elseif fits(i, item, nbt) and (passes == 1 or (pass == 1) == (s ~= nil)) then
          local have = s and s.count or 0
          local m = math.min(cap - have, n - moved)
          if m > 0 then
            if s then s.count = s.count + m
            else
              I.slots[i] = { name = item, count = m, nbt = nbt, displayName = proto and proto.displayName,
                             damage = proto and proto.damage, enchantments = proto and proto.enchantments }
            end
            moved = moved + m
          end
        end
      end
    end
    return moved
  end
  function I.take(slot, n)
    local s = I.slots[slot]
    if not s then return nil, 0 end
    local m = math.min(n or s.count, s.count)
    s.count = s.count - m
    if s.count == 0 then I.slots[slot] = nil end
    return s.name, m
  end
  function I.firstSlot()
    for i = 1, I.size do if I.slots[i] then return i end end
  end
  function I.count(item)
    local n = 0
    for _, s in pairs(I.slots) do if s.name == item then n = n + s.count end end
    return n
  end
  return I
end

-- ------------------------------------------------------- wired modems --
-- As strict as CC 1.120.2 (WiredModemFullBlockEntity): a full modem the player
-- enabled stays on while it shares at least one peripheral; when the last one
-- goes (a turtle leaving) it switches OFF and does not re-attach anything that
-- arrives later. W.modemOff[key] records that.
local SIX6 = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }
W.modemOff = {}
local function isPeripheralBlock(b)
  return b and (b:find("^computercraft:computer") or b:find("^computercraft:turtle") or b == "computercraft:disk_drive"
    or b:find("chest") or b:find("barrel") or b:find("furnace")) and true or false
end
local function modemAt(x, y, z) return W.get(x, y, z) == "computercraft:wired_modem_full" end
-- after a turtle left (x,y,z): modems next to it with nothing left to share go off
local function turtleLeft(x, y, z)
  for _, d in ipairs(SIX6) do
    local mx, my, mz = x + d[1], y + d[2], z + d[3]
    if modemAt(mx, my, mz) then
      local any = false
      for _, e in ipairs(SIX6) do
        if isPeripheralBlock(W.get(mx + e[1], my + e[2], mz + e[3])) then any = true end
      end
      if not any then W.modemOff[mx .. "," .. my .. "," .. mz] = true end
    end
  end
end
-- is turtle T shared on the network (touching a modem that is on)?
local function turtleShared(T)
  for _, d in ipairs(SIX6) do
    local mx, my, mz = T.x + d[1], T.y + d[2], T.z + d[3]
    if modemAt(mx, my, mz) and not W.modemOff[mx .. "," .. my .. "," .. mz] then return true end
  end
  return false
end

-- ----------------------------------------------------- peripheral network --
-- The base's view: every inventory plus the disk drive, by name.
local DISK = {}
SPACE[DISK] = 125000 -- floppy_space_limit on the server (computercraft-server.toml)
local function baseNetwork()
  local api = {}
  -- A turtle touching a full wired modem is on the network as turtle_<id>
  -- (in the game the modem must be enabled; the sim assumes it is). Its
  -- peripheral has getID, and its inventory takes pushItems (CC 1.120.2:
  -- the peripheral's target is the turtle block, a Container).
  local function netTurtle(name)
    local id = tonumber((name or ""):match("^turtle_(%d+)$"))
    local T = id and W.turtles[id]
    if T and turtleShared(T) then return T end
  end
  local function intoTurtle(T, item, n, meta)
    if meta then -- (an item with data: a turtle with its upgrades and computer, as CC keeps it)
      for i = 1, 16 do if not T.inv[i] then T.inv[i] = { name = item, count = 1, meta = meta }; return 1 end end
      return 0
    end
    local moved = 0
    for i = 1, 16 do
      local s = T.inv[i]
      if moved >= n then break end
      if s and s.name == item and s.count < 64 then
        local m = math.min(64 - s.count, n - moved); s.count = s.count + m; moved = moved + m
      elseif not s then
        local m = math.min(64, n - moved); T.inv[i] = { name = item, count = m }; moved = moved + m
      end
    end
    return moved
  end
  function api.getNames()
    local n = { "drive_0" }
    for name in pairs(W.inv) do n[#n + 1] = name end
    for id in pairs(W.turtles) do if netTurtle("turtle_" .. id) then n[#n + 1] = "turtle_" .. id end end
    table.sort(n)
    return n
  end
  function api.hasType(name, t)
    if name == "drive_0" then return t == "drive" end
    if netTurtle(name) then return t == "turtle" end
    return W.inv[name] ~= nil and t == "inventory"
  end
  api.calls, api.ticks = {}, 0
  function api.call(name, method, ...)
    api.calls[method] = (api.calls[method] or 0) + 1
    -- a call over a wired network waits for a tick; calls made side by side
    -- (parallel.waitForAll) share theirs
    if not api.inBatch then api.ticks = api.ticks + 1 end
    local a = { ... }
    if name == "drive_0" then
      if method == "hasData" then return true end
      if method == "getMountPath" then return "disk" end
    end
    local NT = netTurtle(name)
    if NT then
      if method == "getID" then return NT.id end
      error("turtle peripheral: no method " .. method)
    end
    local I = assert(W.inv[name], name)
    if method == "size" then return I.size end
    if method == "getItemLimit" then
      local st = I.slots[a[1]]
      -- (a drawer reports its stored item's limit; a Sophisticated barrel its
      -- slot limit whatever the item: CC's number over-reports for pearls)
      if I.drawer and st then return I.cap(st.name) end
      return I.limit
    end
    if method == "list" then
      local out = {}
      for i, s in pairs(I.slots) do out[i] = { name = s.name, count = s.count, nbt = s.nbt } end
      return out
    elseif method == "getItemDetail" then
      local st = I.slots[a[1]]
      return st and { name = st.name, count = st.count, damage = st.damage or 0, enchantments = st.enchantments,
                      nbt = st.nbt, displayName = st.displayName, maxCount = maxStack(st.name) } or nil
    elseif method == "pushItems" then
      local to, slot, limit, toSlot = W.inv[a[1]], a[2], a[3], a[4]
      local s = I.slots[slot]
      local TT = netTurtle(a[1])
      if s and TT then
        local moved = intoTurtle(TT, s.name, math.min(limit or s.count, s.count), s.meta)
        I.take(slot, moved)
        return moved
      end
      if not s or not to then return 0 end
      -- (one call moves at most one stack's worth, even out of a slot that
      -- holds more: live, 81 asked from a 512 barrel, 64 moved)
      local n = math.min(limit or s.count, s.count, maxStack(s.name))
      local moved = to.insert(s.name, n, toSlot, s)
      I.take(slot, moved)
      return moved
    elseif method == "pullItems" then
      -- from an inventory or a networked turtle, by slot, into this one
      local fromName, slot, limit, toSlot = a[1], a[2], a[3], a[4]
      local FT = netTurtle(fromName)
      if FT then
        local st = FT.inv[slot]
        if not st then return 0 end
        local moved = I.insert(st.name, math.min(limit or st.count, st.count), toSlot)
        st.count = st.count - moved
        if st.count <= 0 then FT.inv[slot] = nil end
        return moved
      end
      local from = W.inv[fromName]
      if not from then error("pullItems: no inventory " .. tostring(fromName)) end
      local st = from.slots[slot]
      if not st then return 0 end
      local moved = I.insert(st.name, math.min(limit or st.count, st.count, maxStack(st.name)), toSlot, st)
      from.take(slot, moved)
      return moved
    end
    error("unknown method " .. method)
  end
  return api
end

-- ---------------------------------------------------------------- turtles --
local PTYPE = { ["advancedperipherals:geo_scanner"] = "geo_scanner", ["minecraft:compass"] = "compass",
                ["computercraft:wireless_modem_normal"] = "modem", ["minecraft:crafting_table"] = "workbench" }
local TURTLE_ITEM = "computercraft:turtle_advanced"
local DROPS = { ["minecraft:iron_ore"] = "minecraft:raw_iron", ["minecraft:stone"] = "minecraft:cobblestone" }

local bus = { inbox = {}, sent = {} }

local function newTurtleEntity(id, x, y, z, h, files)
  local T = { id = id, x = x, y = y, z = z, h = h, fuel = 0, sel = 1, inv = {}, files = files or {},
              label = nil, on = false }
  W.turtles[id] = T
  W.set(x, y, z, TURTLE_ITEM)
  return T
end

local function turtleAt(x, y, z)
  for _, T in pairs(W.turtles) do if T.x == x and T.y == y and T.z == z then return T end end
end

local function addItem(T, item, n, meta)
  while n > 0 do
    local placed = false
    for kk = 0, 15 do
      local i = (T.sel - 1 + kk) % 16 + 1
      local s = T.inv[i]
      if s and s.name == item and s.count < 64 and not meta and not s.meta then
        local m = math.min(64 - s.count, n); s.count = s.count + m; n = n - m; placed = true; break
      end
      if not s then
        local m = math.min(64, n); T.inv[i] = { name = item, count = m, meta = meta }; n = n - m; placed = true; break
      end
    end
    if not placed then return false end
  end
  return true
end

-- crafting the way TurtleInventoryCrafting does it, against the REAL recipes
-- extracted from the server's jars (test/fixtures/recipes.json)
local FIX = dofile(REPO .. "/test/fixtures/recipes.lua")
local GRID = { 1, 2, 3, 5, 6, 7, 9, 10, 11 }
local IS_GRID = {}
for _, c in ipairs(GRID) do IS_GRID[c] = true end
local HAMMER_USES = 64 -- sim durability of an ore hammer

local function matches(name, ing)
  if type(ing) == "string" then return name == ing end
  if ing.item then return name == ing.item end
  if ing.tag then
    for _, it in ipairs(FIX.tags[ing.tag] or {}) do if it == name then return true end end
    return false
  end
  for _, alt in ipairs(ing) do if matches(name, alt) then return true end end
  return false
end

local function shapedMatch(r, g)
  local pat = r.pattern
  local h, w = #pat, #pat[1]
  for _, mirror in ipairs({ false, true }) do
    for dr = 0, 3 - h do for dc = 0, 3 - w do
      local ok = true
      for row = 0, 2 do for col = 0, 2 do
        local pr, pc = row - dr, col - dc
        local want
        if pr >= 0 and pr < h and pc >= 0 and pc < w then
          local ci = mirror and (w - pc) or (pc + 1)
          local ch = pat[pr + 1]:sub(ci, ci)
          if ch ~= " " then want = r.key[ch] end
        end
        local have = g[row * 3 + col]
        if want then
          if not have or not matches(have, want) then ok = false end
        elseif have then ok = false end
      end end
      if ok then return true end
    end end
  end
  return false
end

local function shapelessMatch(r, names)
  if #names ~= #r.ingredients then return false end
  local used = {}
  for _, ing in ipairs(r.ingredients) do
    local found = false
    for i, name in ipairs(names) do
      if not used[i] and matches(name, ing) then used[i], found = true, true; break end
    end
    if not found then return false end
  end
  return true
end

local function craft(T, limit)
  for i = 1, 16 do if T.inv[i] and not IS_GRID[i] then return false end end
  local g, names, minStack = {}, {}, math.huge
  for idx, c in ipairs(GRID) do
    local st = T.inv[c]
    if st then g[idx - 1] = st.name; names[#names + 1] = st.name; minStack = math.min(minStack, st.count) end
  end
  if #names == 0 then return false end
  local result, count, meta
  -- CC's own turtle upgrade recipe: an upgrade left and/or right of a turtle in a row
  local function isUpgrade(n) return n and (PTYPE[n] or n:find("pickaxe")) end
  if g[1] and g[1]:find("^computercraft:turtle_") and (isUpgrade(g[0]) or isUpgrade(g[2]))
     and (not g[0] or isUpgrade(g[0])) and (not g[2] or isUpgrade(g[2])) and #names == (g[0] and 1 or 0) + (g[2] and 1 or 0) + 1 then
    result, count, meta = g[1], 1, { right = g[0], left = g[2] }
  else
    for _, r in pairs(FIX.crafting) do
      local shaped = r.type == "minecraft:crafting_shaped" or r.type == "computercraft:transform_shaped"
      if (shaped and shapedMatch(r, g)) or (r.type == "minecraft:crafting_shapeless" and shapelessMatch(r, names)) then
        result, count = r.result.id, r.result.count or 1
        break
      end
    end
  end
  if not result then return false end
  local times = math.min(limit or 64, minStack)
  local remainders = {}
  for _, c in ipairs(GRID) do
    local st = T.inv[c]
    if st then
      if st.name:find("_ore_hammer$") then
        local uses = (st.meta and st.meta.uses or HAMMER_USES) - times
        if uses > 0 then remainders[#remainders + 1] = { name = st.name, meta = { uses = uses } } end
      end
      st.count = st.count - times
      if st.count <= 0 then T.inv[c] = nil end
    end
  end
  addItem(T, result, count * times, meta)
  for _, rem in ipairs(remainders) do addItem(T, rem.name, 1, rem.meta) end
  return true
end

-- furnaces, smelting by the REAL smelting recipes
local SMELT_OUT = {}
for _, r in pairs(FIX.smelting) do
  local ing = r.ingredient
  local list = ing.tag and FIX.tags[ing.tag] or { ing.item }
  for _, it in ipairs(list or {}) do SMELT_OUT[it] = r.result.id end
end
W.furnaces = {}
local function newFurnace(name, blast)
  local I = newInv(name, nil, nil, nil, 3)
  I.burn, I.progress, I.blast = 0, 0, blast
  W.furnaces[#W.furnaces + 1] = I
  return I
end
function W.smeltTick()
  for _, I in ipairs(W.furnaces) do
    local inp = I.slots[1]
    local out = inp and SMELT_OUT[inp.name]
    if out and I.blast and not (inp.name:find("raw_") or inp.name:find("_dust$")) then out = nil end
    if out and (not I.slots[3] or I.slots[3].name == out) then
      if I.burn <= 0 and I.slots[2] then I.take(2, 1); I.burn = 8 end
      if I.burn > 0 then
        I.progress = I.progress + 1
        if I.progress >= 3 then
          I.progress, I.burn = 0, I.burn - 1
          I.take(1, 1)
          I.insert(out, 1, 3)
          W.smelted = (W.smelted or 0) + 1
        end
      end
    end
  end
end

local scheduler = { cos = {} }
local function yield() local _, main = coroutine.running(); if not main then coroutine.yield() end end

local bootTurtle -- forward

local function turtleApi(T)
  local function front() local d = DIRS[T.h]; return T.x + d[1], T.y, T.z + d[2] end
  local function at(dir)
    if dir == "up" then return T.x, T.y + 1, T.z elseif dir == "down" then return T.x, T.y - 1, T.z end
    return front()
  end
  local function move(x, y, z)
    if W.get(x, y, z) or T.fuel < 1 then return false end
    W.set(T.x, T.y, T.z, nil)
    turtleLeft(T.x, T.y, T.z)
    T.fuel = T.fuel - 1; T.x, T.y, T.z = x, y, z
    W.set(x, y, z, TURTLE_ITEM)
    yield()
    return true
  end
  local function dig(x, y, z)
    local b = W.get(x, y, z)
    -- a turtle: mineable with a pickaxe (CC's mineable/pickaxe tag); it drops
    -- as an item, its contents go to the digger too
    if b == TURTLE_ITEM and (tostring(T.left):find("pickaxe") or tostring(T.right):find("pickaxe")) then
      local other = turtleAt(x, y, z)
      local meta
      if other then
        for i = 1, 16 do local st = other.inv[i]; if st then addItem(T, st.name, st.count, st.meta) end end
        W.turtles[other.id] = nil
        other.dug = true
        -- (as CC: the item keeps its computer, so its files, and its upgrades)
        meta = { id = other.id, files = other.files, left = other.left, right = other.right, label = other.label }
      end
      W.set(x, y, z, nil)
      addItem(T, TURTLE_ITEM, 1, meta)
      return true
    end
    if not b or b == "minecraft:bedrock" or b:find("^computercraft") or b:find("chest") or b:find("barrel")
       or b == "computercraft:disk_drive" then return false end
    W.set(x, y, z, nil)
    addItem(T, DROPS[b] or b, 1)
    return true
  end
  local function insp(b) if b then return true, { name = b, tags = {} } end; return false, "No block" end
  local function invAt(x, y, z) return W.invAt and W.invAt[k(x, y, z)] end
  local function suck(dir, n)
    local I = invAt(at(dir))
    if not I then return false end
    local slot = I.firstSlot()
    if not slot then return false end
    local s = I.slots[slot]
    local m = math.min(n or s.count, s.count)
    local item = s.name
    I.take(slot, m)
    addItem(T, item, m)
    return true
  end
  local function drop(dir, n)
    local s = T.inv[T.sel]
    if not s then return false end
    local m = math.min(n or s.count, s.count)
    local x, y, z = at(dir)
    local I = invAt(x, y, z)
    local other = turtleAt(x, y, z)
    if I then
      m = I.insert(s.name, m)
    elseif other then
      for i = 1, 16 do
        if not other.inv[i] then other.inv[i] = { name = s.name, count = m, meta = s.meta }; break end
        if other.inv[i].name == s.name and i == 16 then m = 0 end
      end
    end
    s.count = s.count - m
    if s.count == 0 then T.inv[T.sel] = nil end
    return m > 0
  end
  local api = {}
  function api.forward() return move(front()) end
  function api.back() local d = DIRS[T.h]; return move(T.x - d[1], T.y, T.z - d[2]) end
  function api.up() return move(T.x, T.y + 1, T.z) end
  function api.down() return move(T.x, T.y - 1, T.z) end
  function api.turnLeft() T.h = (T.h + 3) % 4; return true end
  function api.turnRight() T.h = (T.h + 1) % 4; return true end
  function api.dig() return dig(at("fwd")) end
  function api.digUp() return dig(at("up")) end
  function api.digDown() return dig(at("down")) end
  function api.detect() return W.get(at("fwd")) ~= nil end
  function api.detectUp() return W.get(at("up")) ~= nil end
  function api.detectDown() return W.get(at("down")) ~= nil end
  function api.inspect() return insp(W.get(at("fwd"))) end
  function api.inspectUp() return insp(W.get(at("up"))) end
  function api.inspectDown() return insp(W.get(at("down"))) end
  function api.attack() return false end
  api.attackUp, api.attackDown = api.attack, api.attack
  function api.suck(n) return suck("fwd", n) end
  function api.suckUp(n) return suck("up", n) end
  function api.suckDown(n) return suck("down", n) end
  function api.drop(n) return drop("fwd", n) end
  function api.dropUp(n) return drop("up", n) end
  function api.dropDown(n) return drop("down", n) end
  function api.getFuelLevel() return T.fuel end
  function api.getFuelLimit() return 20000 end
  function api.getEquippedLeft() return T.left and { name = T.left, count = 1 } or nil end
  function api.getEquippedRight() return T.right and { name = T.right, count = 1 } or nil end
  function api.select(i) T.sel = i; return true end
  function api.getItemCount(i) return T.inv[i] and T.inv[i].count or 0 end
  function api.getItemDetail(i) local s = T.inv[i]; return s and { name = s.name, count = s.count } or nil end
  function api.transferTo(to, n)
    local s = T.inv[T.sel]
    if not s or to == T.sel then return false end
    n = math.min(n or s.count, s.count)
    local d = T.inv[to]
    if d and (d.name ~= s.name or d.meta or s.meta) then return false end
    if d then d.count = d.count + n else T.inv[to] = { name = s.name, count = n, meta = s.meta } end
    s.count = s.count - n
    if s.count == 0 then T.inv[T.sel] = nil end
    return true
  end
  function api.refuel(n)
    local s = T.inv[T.sel]
    if not s or (s.name ~= "minecraft:coal" and s.name ~= "minecraft:charcoal") then return false end
    if n == 0 then return true end
    n = math.min(n or s.count, s.count)
    T.fuel = T.fuel + 80 * n; s.count = s.count - n
    if s.count == 0 then T.inv[T.sel] = nil end
    return true
  end
  function api.place()
    local s = T.inv[T.sel]
    if not s or not s.name:find("^computercraft:turtle_") then return false end
    local x, y, z = front()
    if W.get(x, y, z) then return false end
    -- (a turtle item that was a turtle before comes back as that computer:
    -- same ID, same files; CC keeps them with the item)
    local id = s.meta and s.meta.id
    if not id then id = scheduler.nextId; scheduler.nextId = id + 1 end
    local N = newTurtleEntity(id, x, y, z, T.h, s.meta and s.meta.files)
    N.left, N.right = s.meta and s.meta.left, s.meta and s.meta.right
    N.label = s.meta and s.meta.label
    T.inv[T.sel] = nil
    return true
  end
  local function equip(side)
    local cur, new = T[side], T.inv[T.sel]
    T[side] = new and new.name or nil
    T.inv[T.sel] = cur and { name = cur, count = 1 } or nil
    return true
  end
  function api.equipLeft() return equip("left") end
  function api.equipRight() return equip("right") end
  if T.left == "minecraft:crafting_table" or T.right == "minecraft:crafting_table" then
    function api.craft(limit) return craft(T, limit) end
  end
  return api, front
end

local function scannerFor(T)
  return { scanBlocks = function(r) -- (AP 0.8.2a; no `scan`)
    local out = {}
    for x = -r, r do for y = -r, r do for z = -r, r do
      local b = W.get(T.x + x, T.y + y, T.z + z)
      if b then
        -- (as the Geo Scanner gives them: tag -> true, the registry in front)
        local tags = b:find("_ore$") and { ["minecraft:block/c:ores"] = true } or {}
        out[#out + 1] = { name = b, tags = tags, x = x, y = y, z = z }
      end
    end end end
    return out
  end }
end

-- A turtle computer's Lua environment
local function turtleEnv(T)
  local api, front = turtleApi(T)
  local mounts = {}
  -- the installer disk is attached when the drive is right below the turtle
  local function diskAttached() return W.get(T.x, T.y - 1, T.z) == "computercraft:disk_drive" end
  if diskAttached() then mounts.disk = DISK end
  local env = setmetatable({}, { __index = _G })
  env.turtle = api
  env.textutils = textutils
  env.fs = newFS(T.files, mounts)
  env.colors = setmetatable({}, { __index = function(_, kk) return kk end })
  env.print = VERBOSE and function(...) print("[" .. T.id .. "]", ...) end or function() end
  env.write = env.print
  env.read = function() return "0" end
  env.sleep = function() yield() end
  -- a block next to the turtle, by side (left/right are its upgrade slots)
  local function adjacent(side)
    if side == "top" then return W.get(T.x, T.y + 1, T.z) end
    if side == "bottom" then return W.get(T.x, T.y - 1, T.z) end
    local h = side == "front" and T.h or side == "back" and (T.h + 2) % 4
           or side == "left" and (T.h + 3) % 4 or side == "right" and (T.h + 1) % 4
    if h then local d = DIRS[h]; return W.get(T.x + d[1], T.y, T.z + d[2]) end
  end
  local function ptype(side)
    -- left/right are upgrade slots; with no upgrade there, the block beside it
    if (side == "left" or side == "right") and T[side] then return PTYPE[T[side]] end
    local b = adjacent(side)
    if b == "computercraft:wired_modem_full" then return "modem" end
    if b == "computercraft:disk_drive" then return "drive" end
  end
  env.disk = { getMountPath = function(side) if ptype(side) == "drive" then return "disk" end end }
  env.peripheral = {
    getType = ptype,
    find = function(t)
      for _, side in ipairs({ "left", "right" }) do
        if PTYPE[T[side] or ""] == t then
          if t == "geo_scanner" then return scannerFor(T) end
          if t == "compass" then return { getFacing = function() return ({ [0] = "north", "east", "south", "west" })[T.h] end } end
          return {}
        end
      end
    end,
    wrap = function(side)
      local t = PTYPE[T[side] or ""]
      if t == "geo_scanner" then return scannerFor(T) end
      if t == "compass" then return { getFacing = function() return ({ [0] = "north", "east", "south", "west" })[T.h] end } end
      if t then return {} end
    end,
    call = function(side, method)
      if side == "front" and method == "turnOn" then
        local x, y, z = front()
        local N = turtleAt(x, y, z)
        if N and not N.on then bootTurtle(N) end
        return
      end
      if side == "front" and method == "getID" then
        local N = turtleAt(front())
        if not N then error("peripheral.call front getID: no computer") end
        return N.id
      end
      if side == "front" and method == "isOn" then
        local N = turtleAt(front())
        if not N then error("peripheral.call front isOn: no turtle") end
        return N.on == true
      end
      error("peripheral.call " .. side .. " " .. method)
    end,
  }
  env.os = setmetatable({
    getComputerID = function() return T.id end,
    getComputerLabel = function() return T.label end,
    setComputerLabel = function(l) T.label = l end,
    reboot = function() error("REBOOT", 0) end,
    shutdown = function() T.on = false; error("SHUTDOWN", 0) end,
    clock = function() return W.clock end,
    -- a queued event comes straight back (the turtle yields once, like in CC)
    queueEvent = function(name) T.queued = name end,
    pullEvent = function(filter)
      if T.queued and (not filter or filter == T.queued) then local e = T.queued; T.queued = nil; yield(); return e end
      error("pullEvent(" .. tostring(filter) .. "): nothing queued in the sim", 0)
    end,
  }, { __index = os })
  env.rednet = {
    open = function(side) assert(ptype(side) == "modem", "rednet.open: no modem on " .. side); T.rednet = true end,
    close = function() T.rednet = false end,
    send = function(to, msg) assert(T.rednet, "rednet not open"); bus.deliver(T.id, msg) end,
    broadcast = function(msg) assert(T.rednet, "rednet not open"); bus.deliver(T.id, msg) end,
    receive = function()
      local q = bus.inbox[T.id]
      if q and #q > 0 then return 0, table.remove(q, 1) end
      return nil
    end,
  }
  -- GPS: answers once four hosts agree on one frame and are in range
  env.gps = { locate = function()
    assert(T.rednet, "gps.locate needs an open modem")
    local hosts, off = {}, nil
    for _, H in pairs(W.turtles) do
      if H.gpsHost then
        local o = { H.gpsHost.x - H.x, H.gpsHost.y - H.y, H.gpsHost.z - H.z }
        if off and (o[1] ~= off[1] or o[2] ~= off[2] or o[3] ~= off[3]) then return nil end
        off = o
        local d = math.sqrt((H.x - T.x)^2 + (H.y - T.y)^2 + (H.z - T.z)^2)
        if d <= 64 then hosts[#hosts + 1] = H end
      end
    end
    if #hosts < 4 then return nil end
    return T.x + off[1], T.y + off[2], T.z + off[3]
  end }
  env.require = function(name)
    local src = T.files[name .. ".lua"]
    assert(src, "require " .. name .. ": not installed on turtle " .. T.id)
    return assert(load(src, name, "t", env))()
  end
  env.shell = {}
  local running = {}
  function env.shell.getRunningProgram() return running[#running] end
  function env.shell.run(path, ...)
    if path == "gps" then -- CC's rom program: `gps host x y z` serves forever
      local a = { ... }
      assert(a[1] == "host" and T.rednet, "gps host needs an open modem")
      T.gpsHost = { x = tonumber(a[2]), y = tonumber(a[3]), z = tonumber(a[4]) }
      while true do yield() end
    end
    local p = path:gsub("^/", "")
    if not p:find("%.lua$") and not env.fs.exists(p) then p = p .. ".lua" end
    local fh = env.fs.open(p, "r")
    assert(fh, "shell.run: no program " .. p)
    local fn = assert(load(fh.readAll(), p, "t", env))
    running[#running + 1] = p
    fn(...)
    running[#running] = nil
    return true
  end
  return env
end

-- CC boot: disk startup if an attached disk has one, else /startup.lua.
-- os.reboot (error "REBOOT") boots again.
bootTurtle = function(T)
  T.on = true
  T.boots = (T.boots or 0) + 1
  local co = coroutine.create(function()
    while true do
      local env = turtleEnv(T)
      local ok, err = pcall(function()
        if env.fs.exists("disk/startup.lua") then env.shell.run("disk/startup.lua")
        elseif env.fs.exists("startup.lua") then env.shell.run("startup.lua") end
      end)
      if ok or err == "SHUTDOWN" then return end
      if err ~= "REBOOT" then error(err, 0) end
      T.boots = T.boots + 1
    end
  end)
  scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
end

-- --------------------------------------------------------------- the base --
local repoFile = function(name) return readFile(REPO .. "/" .. name) end
local manifest = load(repoFile("manifest.lua"), "manifest", "t", {})()

local baseFiles = {}
for _, name in ipairs(manifest.base) do baseFiles[name] = repoFile(name) end
for _, name in ipairs(manifest.turtle) do baseFiles["dist/" .. name] = repoFile(name) end
baseFiles["dist/" .. manifest.installer] = repoFile(manifest.installer)

local baseEnv = setmetatable({}, { __index = _G })
baseEnv.fs = newFS(baseFiles, { disk = DISK })
baseEnv.textutils = textutils
-- CC's parallel API as the base sees it: the functions run side by side, so
-- their peripheral calls share one tick (counted on the network)
baseEnv.parallel = { waitForAll = function(...)
  local fns = { ... }
  local net = rawget(_G, "SIM_NET")
  -- (CC resumes every waiting coroutine on every event: n^2 resumes)
  if net then
    net.ticks = net.ticks + 1; net.inBatch = true
    net.resumes = (net.resumes or 0) + #fns * #fns
    net.maxBatch = math.max(net.maxBatch or 0, #fns)
  end
  for _, f in ipairs(fns) do f() end
  if net then net.inBatch = false end
end }
baseEnv.colors = setmetatable({}, { __index = function(_, kk) return kk end })
baseEnv.os = setmetatable({ getComputerID = function() return 0 end }, { __index = os })
baseEnv.require = function(name) return assert(load(assert(baseFiles[name .. ".lua"], name), name, "t", baseEnv))() end
local factory = baseEnv.require("factory")
local storage = baseEnv.require("storage")
local dist = baseEnv.require("dist")
local net = baseNetwork()
SIM_NET = net

local release = dist.load(manifest, "/dist")

local config = {
  build = { y = 64 },
  homes = { miner = { { east = 4, north = 0, facing = "north" } } },
  fleet = { miner = 1 },
  rules = { { item = "minecraft:raw_iron", min = 6, job = { only = "iron", y = 54, quantity = 8, lanes = 1, length = 16 } } },
  forester = { sapling = "minecraft:oak_sapling", trees = 3, wait = 10 },
  job = { lanes = 1, length = 16 },
}
local F = factory.new(config, {
  storage = storage.open(net),
  now = function() return W.clock end,
  dist = release,
  writeInstall = function(install) install.base = 0; dist.writeDisk(net, release, install) end,
})

function bus.deliver(from, msg)
  local reply = factory.handle(F, from, msg)
  bus.sent[#bus.sent + 1] = { from = from, msg = msg, reply = reply }
  if VERBOSE then print(("  [bus] %s %s -> %s"):format(from, tostring(msg.state), reply and reply.type or "nil")) end
  if bus.lose and bus.lose(from, msg, reply) then
    if VERBOSE then print("  [bus] reply LOST") end
    return
  end
  if reply then bus.inbox[from] = bus.inbox[from] or {}; table.insert(bus.inbox[from], reply) end
end

-- ----------------------------------------------------------------- layout --
-- ground at y = -1, an iron layer at y = -10 (absolute Y 54), air above 0
for x = -12, 24 do for z = -30, 12 do
  for y = -14, -1 do
    local b = "minecraft:stone"
    if y == -10 and (x + z) % 3 == 0 then b = "minecraft:iron_ore" end
    if y == -14 then b = "minecraft:bedrock" end
    W.set(x, y, z, b)
  end
end end
-- assembler at (0,0,0) facing north on a wired modem (0,-1,0): the base fills
-- and empties it over the network; build spot (0,0,-1); drive under it
W.set(0, -1, -1, "computercraft:disk_drive")
W.set(0, -1, 0, "computercraft:wired_modem_full")
-- storage barrels (no position needed: only reached over the network)
newInv("minecraft:barrel_0"); newInv("minecraft:barrel_1")
-- the miner home slot: 4 east of the build spot, facing north, chest behind it
-- and a wired modem (cabled to the base) in front of it: no wireless modems
newInv("minecraft:chest_0", 4, 0, 0)
W.set(4, 0, -2, "computercraft:wired_modem_full")

local stockParts = {
  { "minecraft:gold_ingot", 40 }, { "minecraft:redstone", 5 }, { "minecraft:glass_pane", 5 },
  { "minecraft:chest", 5 }, { "minecraft:diamond_pickaxe", 1 }, { "advancedperipherals:geo_scanner", 1 },
  { "minecraft:coal", 64 },
}
for _, p in ipairs(stockParts) do W.inv["minecraft:barrel_0"].insert(p[1], p[2]) end

-- the assembler turtle, installed by hand (as you would do the very first one)
scheduler.nextId = 2
local A = newTurtleEntity(1, 0, 0, 0, 0)
A.left = "minecraft:crafting_table" -- and no wireless modem: it talks over the wired one
-- (no pickaxe yet: the base delivers one from storage and it fits it itself)
W.inv["minecraft:barrel_0"].insert("minecraft:diamond_pickaxe", 1)
for _, name in ipairs(manifest.turtle) do A.files[name] = repoFile(name) end
A.files["agent.cfg"] = ser({ role = "assembler", base = 0 })

-- ----------------------------------------------------------------- run it --
print("scenario: the base builds a miner (no wireless modems: wired at home), it installs itself,")
print("          flies home and fills a stock rule")
bootTurtle(A)
local function runUntil(cond, maxTicks)
  for tick = 1, maxTicks do
    W.clock = W.clock + 1
    W.smeltTick()
    for _, c in ipairs(scheduler.cos) do
      if coroutine.status(c.co) ~= "dead" then
        local ok, err = coroutine.resume(c.co)
        if not ok then c.err = err; print("  turtle " .. c.T.id .. " crashed: " .. tostring(err)) end
      end
    end
    -- (base.lua's defragger: one step after another while DEFRAG runs)
    if F.defrag then
      local ok, err = pcall(factory.defragStep, F)
      if not ok then print("  defrag step failed: " .. tostring(err)); return false end
    end
    if tick % 20 == 0 then
      local ok, err = pcall(factory.tick, F)
      if not ok then print("  tick failed: " .. tostring(err)); return false end
    end
    if cond() then return true end
  end
  return false
end

local stock = function() return F.deps.storage.list() end
local done = runUntil(function()
  local M = W.turtles[2]
  return M and (stock()["minecraft:raw_iron"] or 0) >= 6 and F.turtles[2] and F.turtles[2].state == "idle"
end, 200000)
check(done, "reached: miner built, installed, home, rule filled")

local M = W.turtles[2]
check(F.orders[1] and F.orders[1].state == "built", "build order #1 built: " .. tostring(F.orders[1] and F.orders[1].state))
check(M ~= nil, "a new turtle was placed on the build spot")
if M then
  check(M.right == "minecraft:diamond_pickaxe" and M.left == "advancedperipherals:geo_scanner",
    "it has a pickaxe and a Geo Scanner")
  local cfg = M.files["agent.cfg"] and textutils.unserialize(M.files["agent.cfg"]) or {}
  check(cfg.role == "miner" and cfg.base == 0, "installed as a miner pinned to the base")
  check(M.files["version"] == release.version, "installed the base's code version")
  check(M.label == "miner-2", "labelled miner-2: " .. tostring(M.label))
  check(M.x == 4 and M.y == 0 and M.z == -1 and M.h == 0,
    ("walked to its home slot facing north (%d,%d,%d h%d)"):format(M.x, M.y, M.z, M.h))
  check(cfg.home and cfg.home.y == 64, "home Y recorded from the base config")
  local wireless = false
  for i = 1, 16 do if M.inv[i] and M.inv[i].name:find("wireless") then wireless = true end end
  check(not wireless and M.left ~= "computercraft:wireless_modem_normal", "it has no wireless modem: talks over the wired one at home")
  check(F.orders[1].arrived and F.homes[1].owner == 2, "its reserved home now belongs to it")
end
check((stock()["minecraft:raw_iron"] or 0) >= 6, "raw iron drained into storage: " .. tostring(stock()["minecraft:raw_iron"]))
check(W.inv["minecraft:chest_0"].count("minecraft:raw_iron") == 0, "home chest emptied by the base")
do
  local asked
  for _, e in ipairs(bus.sent) do
    if e.msg.state == "supply" and e.msg.role == "miner" then asked = e end
  end
  check(asked and asked.msg.supply.fuel == 16 and asked.reply.type == "supplied",
    "at its chest the miner asked the base for fuel: " .. tostring(asked and asked.reply.type))
end
check(stock()["minecraft:gold_ingot"] == 40 - 14, "14 gold used: " .. tostring(stock()["minecraft:gold_ingot"]))
check(stock()["advancedperipherals:geo_scanner"] == nil, "geo scanner used")
local aLeft = 0
for _ in pairs(A.inv) do aLeft = aLeft + 1 end
check(aLeft == 0, "assembler inventory empty")
check(W.get(0, 0, -1) == nil, "build spot free again")
local fitted = runUntil(function() return A.right == "minecraft:diamond_pickaxe" or A.left == "minecraft:diamond_pickaxe" end, 20000)
check(fitted, "the assembler fitted a pickaxe from storage itself, after the build")

print("scenario: every monitor tab renders with live data")
do
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local UI = { F = F, buttons = {}, stock = F.deps.storage.list() }
  for _, tab in ipairs({ "TURTLES", "GATHERING/MINING", "GATHERING/FORESTRY", "FACTORY" }) do
    UI.tab, UI.sub = tab:match("^([^/]+)/?(.*)$")
    if UI.sub == "" then UI.sub = nil end
    local screen = {}
    local mon = { getSize = function() return 57, 30 end, clear = function() end,
                  setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                  setBackgroundColor = function() end,
                  write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
    local ok, err = pcall(UIlib.draw, UI, mon)
    local text = ""
    for i = 1, 30 do text = text .. (screen[i] or "") .. "\n" end
    check(ok, tab .. " tab draws (" .. tostring(err) .. ")")
    if os.getenv("DUMP") then print(text) end
    if tab == "TURTLES" then check(text:find("miner%-2") and text:find("assembler"), "lists the miner and the assembler") end
    if tab == "GATHERING/MINING" then check(text:find("MINING") and text:find("START") and text:find("FORESTRY"), "MINING sub-tab: the job buttons") end
    if tab == "GATHERING/FORESTRY" then check(text:find("SAPLINGS") and text:find("BONE MEAL"), "FORESTRY sub-tab: sapling choice and bone meal") end
    if tab == "FACTORY" then
      check(text:find("raw_iron") ~= nil, "shows the stock rule")
      check(text:find("miner%s+1 / 1") ~= nil, "shows the fleet target met")
      check(text:find("#1 miner: built") ~= nil, "shows the build")
      local rowBtn
      for _, b in ipairs(UI.buttons) do if b.label == "build miner" then rowBtn = b end end
      check(rowBtn and rowBtn.x1 == 1 and rowBtn.x2 == 57 and text:find("tap a row to build"),
        "the miner row is a button the width of the screen")
      local orders0 = #F.orders
      check(UIlib.touch(UI, 20, rowBtn and rowBtn.y or 0) == "build miner" and #F.orders == orders0 + 1,
        "a tap on the row orders a miner")
      table.remove(F.orders)
    end
    -- every button's action runs without error
    for _, b in ipairs(UI.buttons) do
      if b.label ~= "UPDATE" and not b.label:find("^HAMMER") and b.label ~= "DISMANTLE" then
        local okb, errb = pcall(b.action)
        if not okb then check(false, tab .. " button " .. b.label .. ": " .. tostring(errb)) end
      end
    end
  end
end

-- (the BUILD presses above also queued a forester and a surveyor: the forester
-- waits for saplings and would hold back later orders; neither is wanted)
for _, o in ipairs({ table.unpack(F.orders) }) do
  if (o.role == "surveyor" or o.role == "forester") and o.state == "queued" then factory.cancelOrder(F, o.id) end
end

print("scenario: a code update reaches the idle miner")
do
  -- a new release: change one turtle file, as bootstrap would after a push
  baseFiles["dist/oreminer.lua"] = baseFiles["dist/oreminer.lua"] .. "\n-- v2\n"
  local r2 = dist.load(manifest, "/dist")
  F.deps.dist = r2
  check(r2.version ~= release.version, "new release has a new version")
  local bootsBefore = M and M.boots or 0
  local ok = runUntil(function() return M and M.files["version"] == r2.version and F.turtles[2].version == r2.version end, 20000)
  check(ok, "miner installed the update and reports the new version")
  check(M and M.files["oreminer.lua"]:find("%-%- v2") ~= nil, "new file content on the turtle")
  check(M and M.boots > bootsBefore, "it rebooted into the new code")
end


print("scenario: a lost reply to the assembler does not stall the next build")
do
  config.fleet.miner = 2
  factory.addHome(F, { x = 6, y = 0, z = 0, facing = "north", role = "miner", source = "cfg" })
  newInv("minecraft:chest_1", 6, 0, 0)
  W.set(6, 0, -2, "computercraft:wired_modem_full")
  for _, p in ipairs(stockParts) do W.inv["minecraft:barrel_1"].insert(p[1], p[2]) end
  local lost = false
  bus.lose = function(from, msg, reply)
    if not lost and from == 1 and reply and reply.type == "step" and reply.step == 2 then lost = true; return true end
  end
  local ok = runUntil(function()
    return W.turtles[3] and W.turtles[3].x == 6 and W.turtles[3].z == -1 and F.turtles[3]
  end, 200000)
  bus.lose = nil
  check(lost, "the step-2 reply was lost on the way")
  check(ok, "the second miner was still built and flew to home slot 2")
  local built = 0
  for _, o in ipairs(F.orders) do if o.role == "miner" and o.state == "built" then built = built + 1 end end
  check(built == 2, "two miner orders built: " .. built)
end

print("scenario: a lost 'done' neither blocks the stock rule nor counts twice")
do
  local before = F.totals.iron or 0
  config.rules[1].min = (stock()["minecraft:raw_iron"] or 0) + 4
  local lostDone = false
  bus.lose = function(from, msg, reply)
    if not lostDone and msg.state == "done" then lostDone = true; return true end
  end
  local ok = runUntil(function() return lostDone and next(F.ruleJobs) == nil and #F.queue == 0
    and F.turtles[2].state == "idle" and F.turtles[3].state == "idle" end, 200000)
  bus.lose = nil
  check(lostDone, "a done reply was lost")
  check(ok, "the miner said done again, went idle, the rule is free")
  -- what each distinct job reported as done (a repeated done must not add up twice)
  local perJob, dones = {}, 0
  for _, e in ipairs(bus.sent) do
    if e.msg.state == "done" and e.msg.job and e.msg.job.only == "iron" then
      perJob[e.msg.job.id] = e.msg.mined; dones = dones + 1
    end
  end
  local expected, jobs = 0, 0
  for _, n in pairs(perJob) do expected = expected + n; jobs = jobs + 1 end
  check(dones > jobs, ("a done was repeated (%d dones for %d jobs)"):format(dones, jobs))
  check((F.totals.iron or 0) == expected, ("iron counted once per job: %d, expected %d"):format(F.totals.iron or 0, expected))
end

print("scenario: a damaged pickaxe in storage is not used; the base asks for diamonds instead")
do
  config.fleet.miner = 3
  factory.addHome(F, { x = 8, y = 0, z = 0, facing = "north", role = "miner", source = "cfg" })
  -- only a damaged pickaxe left in storage
  for _, I in pairs(W.inv) do
    for i, sl in pairs(I.slots) do if sl.name == "minecraft:diamond_pickaxe" then I.slots[i] = nil end end
  end
  for _, p in ipairs(stockParts) do W.inv["minecraft:barrel_1"].insert(p[1], p[2]) end
  for _, sl in pairs(W.inv["minecraft:barrel_1"].slots) do
    if sl.name == "minecraft:diamond_pickaxe" then sl.damage = 120 end
  end
  local orders = #F.orders
  runUntil(function() return false end, 3000)
  check(#F.orders == orders, "no order placed with only a damaged pickaxe")
  check((F.prod.missing["minecraft:diamond"] or 0) >= 3, "it needs 3 diamonds to make a pickaxe: "
    .. tostring(F.prod.missing["minecraft:diamond"]))
  check(W.get(0, 0, -1) == nil, "nothing left on the build spot")
  local held = 0
  for _ in pairs(A.inv) do held = held + 1 end
  check(held == 0, "assembler holds nothing")
end

print("scenario: from raw materials only: smelt, craft every part, double gold with a hammer, build")
do
  -- furnaces on the wired network
  newFurnace("minecraft:furnace_0"); newFurnace("minecraft:furnace_1"); newFurnace("minecraft:blast_furnace_0", true)
  -- the home slot for the new miner
  newInv("minecraft:chest_2", 8, 0, 0)
  W.set(8, 0, -2, "computercraft:wired_modem_full")
  -- empty storage, then only raw materials. 7 raw gold: 14 gold needed, so
  -- only the hammer's 2 dust per raw ore makes it.
  for _, name in ipairs({ "minecraft:barrel_0", "minecraft:barrel_1" }) do W.inv[name].slots = {} end
  local raw = {
    { "minecraft:raw_gold", 7 }, { "minecraft:raw_iron", 10 }, { "minecraft:raw_copper", 18 },
    { "minecraft:diamond", 7 }, { "minecraft:redstone", 40 }, { "minecraft:cobblestone", 40 },
    { "minecraft:sand", 6 }, { "minecraft:oak_log", 24 }, { "minecraft:quartz", 1 }, { "minecraft:coal", 128 },
  }
  for _, r in ipairs(raw) do W.inv["minecraft:barrel_0"].insert(r[1], r[2]) end
  F.failStreak, F.lastFail = 0, nil
  net.calls, net.ticks = {}, 0
  local sentBefore = #bus.sent
  if not F.hammer then factory.toggleHammer(F) end -- (the tab test pressed it already)
  check(F.hammer, "hammer toggle on")
  local ok = runUntil(function()
    local T = W.turtles[4]
    return T and T.x == 8 and T.z == -1 and F.turtles[4]
  end, 400000)
  check(ok, "a miner was built from raw materials and flew to home slot 3")
  local c = F.crafted
  check((c["alltheores:copper_ore_hammer"] or 0) >= 1, "crafted a copper ore hammer")
  check((c["alltheores:gold_dust"] or 0) >= 14, "hammered 7 raw gold into 14 gold dust: " .. tostring(c["alltheores:gold_dust"]))
  for _, part in ipairs({ "advancedperipherals:geo_scanner", "advancedperipherals:peripheral_casing",
                          "computercraft:wired_modem_full", "minecraft:observer", "minecraft:diamond_pickaxe",
                          "minecraft:chest", "minecraft:glass_pane", "minecraft:iron_bars", "minecraft:redstone_block" }) do
    check((c[part] or 0) >= 1, "crafted " .. part)
  end
  check((W.smelted or 0) > 30, "furnaces smelted: " .. tostring(W.smelted))
  -- speed: the next craft comes with the "crafted" answer (no idle round trip),
  -- and storage is read as little as it takes
  local crafts, chained = 0, 0
  for i = sentBefore + 1, #bus.sent do
    local e = bus.sent[i]
    if e.msg.state == "crafted" and e.msg.craft then
      crafts = crafts + 1
      if e.reply and e.reply.type == "craft" then chained = chained + 1 end
    end
  end
  check(crafts >= 20 and chained >= crafts / 2,
    ("the next craft comes with the crafted answer: %d of %d"):format(chained, crafts))
  -- (1834 ticks before: barrels listed one after another for every send and count)
  check(net.ticks < 1100, "storage read side by side and kept per decision: ticks waiting " .. net.ticks)
  if not ok then
    print("    missing raw:", textutils.serialize(F.prod.missing), "note:", F.note)
    print("    stock:", textutils.serialize(F.deps.storage.list()))
  end
end


print("scenario: READER picked, no block reader in storage: the base crafts one from raw materials")
print("          (casing, observer with nether quartz, full wired modem, redstone blocks), and sends it")
do
  -- (storage as it was, put back after: the scenarios after this one use it)
  local function copy(t) local o = {} for k, v in pairs(t) do o[k] = type(v) == "table" and copy(v) or v end return o end
  local kept = {}
  for _, name in ipairs({ "minecraft:barrel_0", "minecraft:barrel_1" }) do kept[name] = copy(W.inv[name].slots); W.inv[name].slots = {} end
  local raw = { { "minecraft:iron_ingot", 24 }, { "minecraft:redstone", 64 }, { "minecraft:cobblestone", 16 },
                { "minecraft:stone", 16 }, { "minecraft:quartz", 2 }, { "minecraft:coal", 32 } }
  for _, r in ipairs(raw) do W.inv["minecraft:barrel_0"].insert(r[1], r[2]) end
  newInv("minecraft:chest_79")
  F.turtles[79] = { id = 79, role = "miner", label = "miner-79", chest = "minecraft:chest_79", state = "idle" }
  F.selected = 79
  factory.toggleAccessory(F, "READER")
  F.selected = nil
  check(factory.hasAccessory(F, 79, "READER"), "READER picked for miner-79")
  F.held = nil; F.deps.storage.forget()
  local r = factory.supply(F, 79, { fuel = 0 }, {})
  check((F.toolWants or {})["advancedperipherals:block_reader"] and r.short and r.short["advancedperipherals:block_reader"] == 1,
    "none in storage: short, and queued for crafting")
  F.failStreak, F.lastFail = 0, nil
  local ok = runUntil(function() return (F.crafted["advancedperipherals:block_reader"] or 0) >= 1 end, 400000)
  check(ok, "the assembler crafted a block reader (the recipe from the jar)")
  if not ok then print("    missing:", textutils.serialize(F.prod and F.prod.missing), "note:", F.note) end
  for _, part in ipairs({ "advancedperipherals:peripheral_casing", "minecraft:observer", "computercraft:wired_modem_full",
                          "minecraft:redstone_block" }) do
    check((F.crafted[part] or 0) >= 1, "crafted " .. part)
  end
  F.held = nil; F.deps.storage.forget()
  local r2 = factory.supply(F, 79, { fuel = 0 }, {})
  check(W.inv["minecraft:chest_79"].count("advancedperipherals:block_reader") == 1
        and r2.accessories and r2.accessories[1] == "advancedperipherals:block_reader",
    "the next supply sends it, and the miner is told to keep it")
  F.turtles[79], F.toolWants = nil, nil
  for name, slots in pairs(kept) do W.inv[name].slots = slots end
  W.inv["minecraft:chest_79"].slots = {}
  F.held = nil; F.deps.storage.forget()
end

print("scenario: AE2-style: a plain turtle in storage is used, the build only fits the upgrades;")
print("          an upgraded turtle in storage is left alone")
do
  config.fleet.miner = config.fleet.miner + 1
  factory.addHome(F, { x = 10, y = 0, z = 0, facing = "north", role = "miner", source = "cfg" })
  newInv("minecraft:chest_60", 10, 0, 0)
  W.set(10, 0, -2, "computercraft:wired_modem_full")
  local B = W.inv["minecraft:barrel_1"]
  local function freeSlot() for i = 1, B.size do if not B.slots[i] then return i end end end
  -- the upgraded and the labelled one first: a careless pick would take them
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, nbt = "UPGRADED",
                          displayName = "Advanced Mining Turtle" }                               -- someone's mining turtle
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, nbt = "LABEL",
                          displayName = "Bob" }                                                  -- a labelled one
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, nbt = "OLD-ID-7",
                          displayName = "Advanced Turtle" }                                      -- stripped, used before
  B.insert("minecraft:diamond_pickaxe", 1); B.insert("advancedperipherals:geo_scanner", 1); B.insert("minecraft:coal", 32)
  B.insert("minecraft:gold_ingot", 20); B.insert("minecraft:redstone", 2); B.insert("minecraft:glass_pane", 2)
  B.insert("minecraft:chest", 2) -- (enough to build from scratch too)
  local computersBefore = F.crafted["computercraft:computer_advanced"] or 0
  local goldBefore = stock()["minecraft:gold_ingot"] or 0
  F.deps.storage.forget()
  check(factory.startFor(F, "miner") == 3, "the base starts at step 3 (upgrades)")
  local ok = runUntil(function()
    for _, T in pairs(W.turtles) do if T.x == 10 and T.z == -1 and F.turtles[T.id] then return true end end
  end, 200000)
  check(ok, "a miner was built and flew to its new home")
  check(goldBefore >= 20 and (stock()["minecraft:gold_ingot"] or 0) == goldBefore,
    ("no gold used: %d before, %d after"):format(goldBefore, stock()["minecraft:gold_ingot"] or 0))
  check((F.crafted["computercraft:computer_advanced"] or 0) == computersBefore, "no computer crafted")
  local left = {}
  for _, I in pairs(W.inv) do for _, st in pairs(I.slots) do if st.nbt then left[st.nbt] = true end end end
  check(left.UPGRADED and left.LABEL, "the upgraded and the labelled turtle are still in storage")
  check(not left["OLD-ID-7"], "the stripped, used one (plain name) was the one used")
  -- a fresh computer in storage (and no plain turtle): start at the body step,
  -- with the computer delivered into its cell like the other parts
  local B2 = W.inv["minecraft:barrel_0"]
  B2.insert("computercraft:computer_advanced", 1)
  for _, st in pairs(B2.slots) do if st.name == "computercraft:computer_advanced" then st.displayName = "Advanced Computer" end end
  local Cf = baseEnv.require("oreconf")
  F.deps.storage.forget() -- (a new decision, like every message and tick: storage read fresh)
  local first = Cf.buildSteps("miner", factory.startFor(F, "miner"))[1]
  check(factory.startFor(F, "miner") == 2 and first.grid[6] == "computercraft:computer_advanced" and not first.keep,
    "a computer in storage: starts at step 2, the computer goes into cell 6")
end

print("scenario: a FINISHED miner in storage (live: two in a barrel, and the base wanted to craft")
print("          new ones): placed as it is, nothing crafted; a turtle with other upgrades isn't one")
do
  factory.addHome(F, { x = 12, y = 0, z = 0, facing = "north", role = "miner", source = "cfg" })
  newInv("minecraft:chest_62", 12, 0, 0)
  W.set(12, 0, -2, "computercraft:wired_modem_full")
  local B = W.inv["minecraft:barrel_1"]
  local function freeSlot() for i = 1, B.size do if not B.slots[i] then return i end end end
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, nbt = "MINING-ONLY",
                          displayName = "Advanced Mining Turtle" }
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, nbt = "READY",
                          displayName = "Advanced Geo Mining Turtle",
                          meta = { left = "advancedperipherals:geo_scanner", right = "minecraft:diamond_pickaxe" } }
  B.insert("minecraft:coal", 32)
  local goldBefore = stock()["minecraft:gold_ingot"] or 0
  local craftedBefore = 0
  for _, n in pairs(F.crafted or {}) do craftedBefore = craftedBefore + n end
  F.deps.storage.forget()
  check(factory.startFor(F, "miner") == 4, "a finished miner in storage: no step to craft (" .. factory.startFor(F, "miner") .. ")")
  local o = factory.orderTurtle(F, "miner", true)
  local ok = runUntil(function() return o.arrived == true end, 200000)
  check(ok, "built from storage and arrived: " .. tostring(F.note))
  local craftedAfter = 0
  for _, n in pairs(F.crafted or {}) do craftedAfter = craftedAfter + n end
  check(craftedAfter == craftedBefore and (stock()["minecraft:gold_ingot"] or 0) == goldBefore, "nothing crafted, no gold used")
  local left = {}
  for _, I in pairs(W.inv) do for _, st in pairs(I.slots) do if st.nbt then left[st.nbt] = true end end end
  check(not left.READY and left["MINING-ONLY"], "the finished one was used; the pickaxe-only one stays")
  local T
  for _, t in pairs(W.turtles) do if t.x == 12 and t.z == -1 then T = t end end
  check(T and (T.left == "advancedperipherals:geo_scanner" or T.right == "advancedperipherals:geo_scanner"),
    "it is home with its scanner")
end

print("scenario: the factory builds a surveyor: it surveys from the build spot and parks next to")
print("          a modem, off the build spot")
local SVB
do
  W.set(2, 0, -1, "computercraft:wired_modem_full") -- a modem it can reach near the build spot
  local B = W.inv["minecraft:barrel_1"]
  local function freeSlot() for i = 1, B.size do if not B.slots[i] then return i end end end
  B.slots[freeSlot()] = { name = "computercraft:turtle_advanced", count = 1, displayName = "Advanced Turtle" }
  B.insert("minecraft:compass", 1); B.insert("minecraft:coal", 16); B.insert("minecraft:cobblestone", 64)
  -- BUILD on the monitor's FLEET row (surveyors are built by hand; target 0)
  factory.orderTurtle(F, "surveyor", true)
  local ok = runUntil(function()
    for id, t in pairs(F.turtles) do
      if t.role == "surveyor" and t.state == "resting" then SVB = W.turtles[id]; return true end
    end
  end, 400000)
  check(ok, "a surveyor was built, surveyed and checks in")
  if SVB then
    local spot = SVB.x == 0 and SVB.y == 0 and SVB.z == -1
    local above = SVB.x == 0 and SVB.z == -1 and SVB.y > 0
    local nearModem = false
    for _, d in ipairs({ { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }) do
      if W.get(SVB.x + d[1], SVB.y + d[2], SVB.z + d[3]) == "computercraft:wired_modem_full" then nearModem = true end
    end
    check(not spot and not above and nearModem, ("parked next to a modem, off the build spot (%d,%d,%d)"):format(SVB.x, SVB.y, SVB.z))
    check(SVB.right == "minecraft:compass" or SVB.left == "minecraft:compass", "built with a compass")
  end
end

print("scenario: DISMANTLE miner-2: it flies to the build spot, hands everything over and switches")
print("          off; the assembler picks it up; parts and the plain turtle go to storage")
do
  local M2 = W.turtles[2]
  config.fleet.miner = 0 -- (don't build a new one right away)
  local before = stock()
  F.selected = 2
  factory.dismantle(F)
  check(F.dismantle and F.dismantle.id == 2, "asked to take miner-2 apart")
  local ok = runUntil(function() return F.dismantle == nil and W.turtles[2] == nil end, 200000)
  check(ok, "taken apart: " .. tostring(F.note))
  check(M2 and M2.on == false and M2.label == nil, "it switched off with its label cleared")
  local after = stock()
  local function gained(item) return (after[item] or 0) - (before[item] or 0) end
  check(gained("minecraft:diamond_pickaxe") >= 1 and gained("advancedperipherals:geo_scanner") >= 1,
    "its pickaxe and Geo Scanner are in storage")
  check(gained("computercraft:turtle_advanced") >= 1, "and the turtle itself")
  check(F.turtles[2] == nil, "gone from the fleet")
  local held = 0
  for _ in pairs(A.inv) do held = held + 1 end
  check(held == 0 and W.get(0, 0, -1) == nil, "assembler empty, build spot free")
end

print("scenario: DISMANTLE a turtle with no way to the build spot (the surveyor): it switches off")
print("          where it is, upgrades off, for you to pick up")
do
  if SVB then
    F.selected = SVB.id
    factory.dismantle(F)
    local ok = runUntil(function() return F.dismantle == nil end, 200000)
    check(ok and SVB.on == false and SVB.left == nil and SVB.right == nil and SVB.label == nil,
      "switched off, upgrades off, label cleared: " .. tostring(F.note))
    local inInv = false
    for i = 1, 16 do if SVB.inv[i] and SVB.inv[i].name == "minecraft:compass" then inInv = true end end
    check(inInv, "its compass is in its own inventory (no chest next to it)")
    check(F.turtles[SVB.id] == nil, "gone from the fleet")
  end
  W.set(2, 0, -1, nil) -- (the extra modem: the next survey scenario expects its own world)
end

print("scenario: a plain turtle next to the base computer climbs the wall the cable goes through,")
print("          maps the network, finds the build spot and registers homes")
do
  -- the base computer stands against a 3-high wall (z = -4); the modem is in
  -- the wall right behind it and the cable runs on the far side to two home
  -- chests (one a level up); a modem in front of each home spot. A chest with
  -- no modem near it is not a home. A cable also runs to the installer drive
  -- under the build spot.
  for x = -9, 1 do for y = 0, 2 do W.set(x, y, -4, "minecraft:cobblestone") end end
  W.set(-2, 0, -3, "computercraft:computer_advanced")
  W.set(-2, 0, -4, "computercraft:wired_modem_full")
  for x = -2, -7, -1 do W.set(x, 0, -5, "computercraft:cable") end
  newInv("minecraft:chest_3", -4, 0, -7)          -- home spot (-4,0,-6) faces south
  W.set(-4, 0, -5, "computercraft:wired_modem_full")
  newInv("minecraft:chest_4", -7, 1, -7)          -- home spot (-7,1,-6), a level up
  W.set(-7, 1, -5, "computercraft:wired_modem_full")
  W.set(-9, 0, -7, "minecraft:chest")             -- not wired: no home here
  W.set(-1, 0, -3, "computercraft:cable"); W.set(-1, 0, -2, "computercraft:cable")
  W.set(-1, -1, -1, "computercraft:cable")        -- to the drive under the build spot
  -- the surveyor: a plain turtle in front of the computer, facing it (north)
  local SV = newTurtleEntity(50, -2, 0, -2, 0)
  SV.fuel = 4000
  for _, name in ipairs(manifest.turtle) do SV.files[name] = repoFile(name) end
  SV.files["agent.cfg"] = ser({ role = "surveyor", base = 0 })
  SV.inv[1] = { name = "minecraft:cobblestone", count = 8 }
  local env = turtleEnv(SV)
  local co = coroutine.create(function() env.shell.run("surveyor", "north") end)
  scheduler.cos[#scheduler.cos + 1] = { T = SV, co = co }
  local homesBefore = #F.homes
  local cfgHome = F.homes[1] and { x = F.homes[1].x, y = F.homes[1].y, z = F.homes[1].z }
  local ok = runUntil(function() return coroutine.status(co) == "dead" end, 400000)
  check(ok, "the survey finished")
  -- frame: the surveyor's start, world (-2,0,-2), is (0,0,0)
  local function rel(x, y, z) return x + 2, y, z + 2 end
  local bx, by, bz = rel(0, 0, -1)
  check(F.buildSpot and F.buildSpot.x == bx and F.buildSpot.y == by and F.buildSpot.z == bz,
    "found the build spot above the disk drive: " .. textutils.serialize(F.buildSpot))
  local found = {}
  for _, h in ipairs(F.homes) do if h.source == "survey" then found[h.chest] = h end end
  local h3, h4 = found["minecraft:chest_3"], found["minecraft:chest_4"]
  local x3, y3, z3 = rel(-4, 0, -6)
  check(h3 and h3.x == x3 and h3.y == y3 and h3.z == z3 and h3.facing == "south",
    "home behind the wall at chest_3, facing away from it: " .. (h3 and ("%d,%d,%d %s"):format(h3.x, h3.y, h3.z, h3.facing) or "none"))
  local x4, y4, z4 = rel(-7, 1, -6)
  check(h4 and h4.x == x4 and h4.y == y4 and h4.z == z4, "home a level up at chest_4: " ..
    (h4 and ("%d,%d,%d"):format(h4.x, h4.y, h4.z) or "none"))
  check(#F.homes == homesBefore + 2, ("only those two homes added (%d -> %d)"):format(homesBefore, #F.homes))
  check(h3 and h3.role == "off" and h4 and h4.role == "off", "new homes wait for a role")
  -- homes from before (factory.cfg) moved into the new frame with the build spot
  local h1 = F.homes[1]
  check(cfgHome and h1.x == cfgHome.x + bx and h1.z == cfgHome.z + bz, "earlier homes moved along with the build spot")
  check(SV.x == -2 and SV.y == 0 and SV.z == -2, ("surveyor back where it started (%d,%d,%d)"):format(SV.x, SV.y, SV.z))
  check(W.get(-2, 0, -4) == "computercraft:wired_modem_full" and W.get(-3, 1, -4) == "minecraft:cobblestone",
    "nothing dug: it went over the wall")
  -- tap the home on the monitor: off -> miner; a new miner would fly to it
  if h3 then factory.cycleHome(F, h3.id) end
  check(h3 and h3.role == "miner", "the monitor sets its role: " .. tostring(h3 and h3.role))
  -- a new miner asking for a home gets it relative to the build spot:
  -- world (-4,0,-6) seen from the build spot at world (0,0,-1)
  for _, h in ipairs(F.homes) do if h.role == "miner" and h ~= h3 then h.role = "off" end end
  local r = factory.handle(F, 77, { type = "status", state = "new", role = "miner", label = "new-77" })
  check(r and r.type == "home" and r.home.x == -4 and r.home.y == 0 and r.home.z == -5 and r.home.facing == "south",
    "a new miner is sent to it from the build spot: " .. textutils.serialize(r and r.home))
  runUntil(function() return false end, 400)
  check(W.inv["minecraft:chest_3"].count("minecraft:cobblestone") == 0, "the marker got drained into storage afterwards")
end


print("scenario: a surveyor with a compass in its inventory starts by itself, any facing")
do
  -- the first surveyor goes away; a new one in the same spot, facing EAST,
  -- compass in its inventory, started only by its own startup (agent)
  W.set(-2, 0, -2, nil); W.turtles[50] = nil
  local SV2 = newTurtleEntity(51, -2, 0, -2, 1)
  SV2.fuel = 4000
  for _, name in ipairs(manifest.turtle) do SV2.files[name] = repoFile(name) end
  SV2.files["agent.cfg"] = ser({ role = "surveyor", base = 0 })
  SV2.inv[1] = { name = "minecraft:cobblestone", count = 8 }
  SV2.inv[2] = { name = "minecraft:compass", count = 1 }
  local homesBefore = #F.homes
  bootTurtle(SV2)
  local ok = runUntil(function() return SV2.files["surveyor.state"] and SV2.files["surveyor.state"]:find("done") end, 400000)
  check(ok, "it surveyed without being told its facing")
  check(SV2.left == "minecraft:compass" or SV2.right == "minecraft:compass", "it fitted the compass itself")
  check(#F.homes == homesBefore, "found the same homes again, no duplicates (" .. #F.homes .. ")")
  local again = 0
  for _, h in ipairs(F.homes) do if h.source == "survey" and (h.chest == "minecraft:chest_3" or h.chest == "minecraft:chest_4") then again = again + 1 end end
  check(again == 2, "both surveyed homes still there")
  check(SV2.x == -2 and SV2.y == 0 and SV2.z == -2, "back where it started")
end

print("scenario: BUILD GPS: the factory builds four GPS host turtles above the base")
do
  for _, r in ipairs({ { "minecraft:iron_ingot", 64 }, { "minecraft:stone", 64 }, { "minecraft:redstone", 16 },
                       { "minecraft:glass_pane", 8 }, { "minecraft:chest", 6 }, { "minecraft:ender_pearl", 4 },
                       { "minecraft:coal", 64 } }) do
    W.inv["minecraft:barrel_1"].insert(r[1], r[2])
  end
  F.failStreak, F.lastFail = 0, nil
  factory.wantGps(F)
  local function hosts()
    local list = {}
    for _, T in pairs(W.turtles) do if T.gpsHost then list[#list + 1] = T end end
    return list
  end
  local ok = runUntil(function() return #hosts() == 4 end, 600000)
  check(ok, "four GPS hosts are running: " .. #hosts())
  local hs = hosts()
  if #hs == 4 then
    -- they agree on one frame: the home frame (survey start = world (-2,0,-2))
    local agree = true
    for _, H in ipairs(hs) do
      if H.gpsHost.x ~= H.x + 2 or H.gpsHost.y ~= H.y or H.gpsHost.z ~= H.z + 2 then agree = false end
    end
    check(agree, "every host announces its real position in the home frame")
    -- not all in one plane (else GPS can't tell above from below)
    local a, b, c, d = hs[1], hs[2], hs[3], hs[4]
    local function v(p, q) return { q.x - p.x, q.y - p.y, q.z - p.z } end
    local u, w, x = v(a, b), v(a, c), v(a, d)
    local det = u[1] * (w[2] * x[3] - w[3] * x[2]) - u[2] * (w[1] * x[3] - w[3] * x[1]) + u[3] * (w[1] * x[2] - w[2] * x[1])
    check(det ~= 0, "the four hosts are not in one plane")
    local high = true
    for _, H in ipairs(hs) do if H.y < 20 then high = false end end
    check(high, "they fly up high above the base")
  end
end

print("scenario: with GPS, a turtle placed by hand runs `home miner` and lives there")
do
  local HT = newTurtleEntity(60, 12, 0, 6, 1) -- somewhere east of the base, facing east
  HT.left, HT.right = "minecraft:compass", "computercraft:wireless_modem_normal"
  HT.fuel = 100
  for _, name in ipairs(manifest.turtle) do HT.files[name] = repoFile(name) end
  HT.files["agent.cfg"] = ser({ base = 0 })
  local env = turtleEnv(HT)
  local ok, err = pcall(env.shell.run, "home", "miner")
  check(not ok and tostring(err):find("REBOOT"), "registered and rebooted into its role (" .. tostring(err) .. ")")
  local reg
  for _, h in ipairs(F.homes) do if h.source == "gps" then reg = h end end
  check(reg and reg.x == 14 and reg.y == 0 and reg.z == 8 and reg.facing == "east" and reg.role == "miner" and reg.owner == 60,
    "home at its spot in the home frame, facing east, owned by it: " .. textutils.serialize(reg))
  local cfg = textutils.unserialize(HT.files["agent.cfg"])
  check(cfg.role == "miner" and cfg.home and cfg.home.y == F.cfg.build.y and cfg.home.heading == 1,
    "agent.cfg: role miner, home Y and heading: " .. HT.files["agent.cfg"])
end

print("scenario: chat fallback: $build on the build spot, then $home on a home spot")
do
  local F2 = factory.new({ build = { y = 64 }, homes = {}, fleet = {}, rules = {}, job = { lanes = 1, length = 16 },
                          forester = { sapling = "minecraft:oak_sapling", trees = 3, wait = 10 } },
                        { storage = F.deps.storage, now = function() return W.clock end })
  check(factory.chatCommand(F2, "alex", "$home miner", { x = 104.5, y = 70.0, z = 201.3, yaw = 180 }):find("build"),
    "$home before $build asks for $build")
  local r1 = factory.chatCommand(F2, "alex", "$build", { x = 100.7, y = 70.0, z = 200.2, yaw = 0 })
  check(r1:find("build spot set at 100 70 200"), "$build: " .. r1)
  local r2 = factory.chatCommand(F2, "alex", "$home miner", { x = 104.5, y = 71.0, z = 197.9, yaw = 180 })
  local h = F2.homes[1]
  -- the turtle goes where the player's HEAD is (next to the chest and modem; a
  -- player is 2 high and can't stand any higher there): feet Y 71 -> home Y 2
  check(h and h.x == 4 and h.y == 2 and h.z == -3 and h.facing == "north" and h.role == "miner" and h.source == "chat",
    ("home at the player's head block and look direction: y %s: %s"):format(tostring(h and h.y), r2))
  check(factory.chatCommand(F2, "alex", "$home miner", nil):find("can't see"), "no detector: says so")
  check(factory.chatCommand(F2, "alex", "$homes"):find("#1 miner 4,2,%-3"), "$homes lists it")
  check(F2.cfg.build.y == 70, "the build spot's Y comes from $build")
  check(factory.chatCommand(F2, "alex", "hello") == nil, "ordinary chat is ignored")
end

print("scenario: two bases, overworld and Nether, both with a Chat Box (every one hears every")
print("          line, and the Player Detector sees every dimension): a command is only for the")
print("          base whose own detector has the player near (isPlayerInRange); the other is silent")
do
  local function base()
    return factory.new({ build = { y = 64 }, homes = {}, fleet = {}, rules = {}, job = { lanes = 1, length = 16 },
                         forester = { sapling = "minecraft:oak_sapling", trees = 3, wait = 10 } },
                       { storage = F.deps.storage, now = function() return W.clock end })
  end
  local OW, NE = "minecraft:overworld", "minecraft:the_nether"
  local over, neth = base(), base()
  factory.chatCommand(over, "alex", "$build", { x = 100, y = 70, z = 200, yaw = 0, dim = OW }, true)
  -- (the live case: $build in the Nether, near only the Nether base's detector)
  local atNether = { x = 20, y = 40, z = 30, yaw = 0, dim = NE }
  local b1 = factory.chatCommand(over, "alex", "$build", atNether, false)
  local b2 = factory.chatCommand(neth, "alex", "$build", atNether, true)
  check(b1 == nil and over.anchor.wx == 100 and over.anchor.dim == OW, "overworld base: not near its detector: silent, its build spot kept")
  check(b2 and b2:find("build spot set") and neth.anchor.dim == NE, "Nether base: build spot set")
  local home = { x = 24, y = 40, z = 28, yaw = 180, dim = NE }
  check(factory.chatCommand(over, "alex", "$home miner", home, false) == nil and #over.homes == 0,
    "overworld base: $home in the Nether: silent, no home")
  local r2 = factory.chatCommand(neth, "alex", "$home miner", home, true)
  check(r2 and r2:find("home 1") and #neth.homes == 1 and neth.homes[1].x == 4, "Nether base: home 1 at its spot")
  check(factory.chatCommand(neth, "alex", "$homes", nil, false) == nil
        and factory.chatCommand(over, "alex", "$homes", nil, true) == "no homes yet",
    "$homes: only the base it was said at answers")
  check(factory.chatCommand(over, "alex", "$homes", nil, nil) ~= nil, "no detector (can't tell): answers")
end

print("scenario: the monitor shows what is on the network; a queued build can be removed")
do
  local d = storage.devices(net)
  check(#d.storage == 2 and #d.furnace == 3 and #d.drive == 1 and #d.input >= 3,
    ("devices: barrels %d furnaces %d drives %d home chests %d"):format(#d.storage, #d.furnace, #d.drive, #d.input))
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local screen = {}
  local mon = { getSize = function() return 70, 60 end, clear = function() end,
                setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                setBackgroundColor = function() end,
                write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
  local ui = { F = F, tab = "FACTORY", buttons = {}, devices = d }
  UIlib.draw(ui, mon)
  local text = ""
  for i = 1, 60 do text = text .. (screen[i] or "") .. "\n" end
  check(text:find("NETWORK") and text:find("barrels 2") and text:find("furnaces 3"), "FACTORY tab lists the network")
  check(not text:find("No storage"), "no warning when there are barrels")
  check(text:find("assembler %d") and text:find("surveyor%s+%d"), "FLEET lists assemblers and surveyors")
  ui.devices = { storage = {}, input = { "minecraft:chest_9" }, furnace = {}, drive = {}, bridge = {}, other = {} }
  screen = {}
  UIlib.draw(ui, mon)
  text = ""
  for i = 1, 60 do text = text .. (screen[i] or "") .. "\n" end
  check(text:find("No storage"), "warns when there are no barrels")
  local o = factory.orderTurtle(F, "forester", true)
  local n = #F.orders
  factory.cancelOrder(F, o.id)
  check(#F.orders == n - 1, "a queued build is removed")
end

print("scenario: the installer leaves turtles that aren't on the build spot alone")
do
  local T = newTurtleEntity(99, 10, 0, 5, 0) -- somewhere else, sees the disk over the network
  local env = turtleEnv(T)
  env.fs = newFS(T.files, { disk = DISK }) -- disk visible (wired network), drive not below
  local ran = false
  env.shell.getRunningProgram = function() return "disk/startup.lua" end
  local realRun = env.shell.run
  env.shell.run = function(p, ...) if p == "/startup.lua" then ran = true; return end; return realRun(p, ...) end
  local ok, err = pcall(assert(load(DISK["startup.lua"], "installer", "t", env)))
  check(ok, "installer exited (" .. tostring(err) .. ")")
  check(T.files["agent.cfg"] == nil and T.files["oreminer.lua"] == nil, "nothing installed on it")
end

print("scenario: a turtle the assembler put on the build spot is a new build, whatever files it")
print("          carries (live: build #3 was an old hand-installed miner from storage: skipped as")
print("          'installed', no home slot); wiped and installed fresh. One that came back to be")
print("          taken apart is left alone")
do
  local sx, sy, sz = 1900, 40, 1900
  W.set(sx, sy - 1, sz, "computercraft:disk_drive")
  local keepInstall = DISK["install.cfg"]
  DISK["install.cfg"] = ser({ base = 0, role = "miner", order = 3, version = "boot", slot = { x = 1, y = 1, z = -4, facing = "west" }, homeY = 119 })
  local function boot(files)
    local T = newTurtleEntity(140 + math.random(1, 50), sx, sy, sz, 0, files)
    local env = turtleEnv(T)
    local own = false
    env.shell.getRunningProgram = function() return "disk/startup.lua" end
    local realRun = env.shell.run
    env.shell.run = function(p, ...) if p == "/startup.lua" then own = true; return end; return realRun(p, ...) end
    local ok, err = pcall(assert(load(DISK["startup.lua"], "installer", "t", env)))
    W.turtles[T.id] = nil
    W.set(sx, sy, sz, nil)
    return T, own, ok or err == "REBOOT", err
  end
  -- the live one: agent.cfg { role = "miner" } from `bootstrap miner`, a home of an old life
  local T, own, ok, err = boot({ ["agent.cfg"] = ser({ role = "miner" }), ["startup.lua"] = "-- old",
                                 ["oreminer.home"] = ser({ y = 64, heading = 0 }), ["oreminer.state"] = ser({ done = true }) })
  local cfg = T.files["agent.cfg"] and load("return " .. T.files["agent.cfg"])() or {}
  check(ok and not own, "installed, not its own old startup: " .. tostring(err))
  check(cfg.order == 3 and cfg.needsHome and cfg.slot and cfg.slot.z == -4 and cfg.base == 0,
    "order 3's: base, home slot, needs its home: " .. tostring(T.files["agent.cfg"]))
  check(T.files["oreminer.home"] == nil and T.files["oreminer.state"] == nil, "the old life's home and state wiped")
  check(T.files["link.lua"] ~= nil and T.files["startup.lua"] == DISK["dist/startup.lua"], "fresh turtle files (the disk's)")
  -- and after its reboot, still on the spot: its own startup (no install loop)
  local T3, own3 = boot(T.files)
  check(own3 and T3.files["agent.cfg"] == T.files["agent.cfg"], "rebooted right after: runs its own startup")
  -- one coming back to be taken apart: its own startup (its items are still in it)
  local T2, own2 = boot({ ["agent.cfg"] = ser({ role = "miner", dismantling = true, order = 1 }), ["startup.lua"] = "-- mine" })
  check(own2 and T2.files["startup.lua"] == "-- mine" and T2.files["agent.cfg"]:find("dismantling"),
    "being taken apart: left alone")
  DISK["install.cfg"] = keepInstall
  W.set(sx, sy - 1, sz, nil)
  -- nothing being built, a build whose turtle never arrived (the live #3):
  -- the disk gets that build's install again, not a plain miner's
  local keepOrders = F.orders
  F.orders = { { id = 1, state = "built", arrived = true, install = { role = "miner", order = 1 } },
               { id = 3, state = "built", install = { role = "miner", order = 3, slot = { x = 1, y = 1, z = -4 } } },
               { id = 4, state = "built", install = { role = "miner", order = 4 } } }
  local d = factory.installData(F)
  check(d.order == 3 and d.slot and d.slot.z == -4, "no build: the oldest built one that never arrived: order " .. tostring(d.order))
  F.orders[2].arrived, F.orders[3].arrived = true, true
  check(factory.installData(F).order == nil, "all arrived: a plain miner's")
  F.orders = keepOrders
end

print("scenario: placing a build: a turtle item keeps its computer, so the assembler places the")
print("          turtle it just made, and never picks up a working one from the spot (live: #4")
print("          picked up #3, stuck there, and placed it again; #4 and #5 never came)")
do
  local ax, ay, az = 2100, 40, 2100              -- assembler; build spot east of it
  local A2 = newTurtleEntity(160, ax, ay, az, 1)
  A2.left, A2.right = "minecraft:crafting_table", "minecraft:diamond_pickaxe"
  for _, name in ipairs(manifest.turtle) do A2.files[name] = repoFile(name) end
  local env = turtleEnv(A2)
  local lib = assert(load(A2.files["assembler.lua"], "assembler", "t", env))("--lib")
  local function run(fn)
    local res
    local co = coroutine.create(function() res = { fn() } end)
    scheduler.cos[#scheduler.cos + 1] = { T = A2, co = co }
    runUntil(function() return coroutine.status(co) == "dead" end, 5000)
    return table.unpack(res or {})
  end
  -- 1. a working turtle on the spot (switched on, like #3 was): not picked up
  local old = newTurtleEntity(161, ax + 1, ay, az, 0, { ["agent.cfg"] = ser({ role = "miner" }) })
  old.on = true
  -- (as the last build step leaves it: the finished turtle in slot 2, selected)
  A2.inv[2] = { name = TURTLE_ITEM, count = 1, meta = { left = "advancedperipherals:geo_scanner", right = "minecraft:diamond_pickaxe" } }
  A2.sel = 2
  local ok, why = run(lib.placeTurtle)
  check(not ok and tostring(why):find("busy") and turtleAt(ax + 1, ay, az) == old and not old.dug,
    "a switched-on turtle on the spot: left there, the build waits: " .. tostring(why))
  -- 2. switched off (left by a failed build): picked up, and the NEW one placed
  old.on = false
  ok, why = run(lib.placeTurtle)
  local placed = turtleAt(ax + 1, ay, az)
  check(ok and placed and placed.id ~= 161 and placed.left == "advancedperipherals:geo_scanner",
    "a switched-off one is picked up; the turtle it made goes on the spot: #" .. tostring(placed and placed.id) .. " " .. tostring(why))
  local kept
  for i = 1, 16 do local st = A2.inv[i]; if st and st.meta and st.meta.id == 161 then kept = st end end
  check(kept and kept.meta.files["agent.cfg"], "the picked-up one is an item that still is computer 161, files and all")
  W.turtles[A2.id] = nil; W.set(ax, ay, az, nil)
  if placed then W.turtles[placed.id] = nil; W.set(ax + 1, ay, az, nil) end
end

print("scenario: the page switcher stays put: on a short last page, '<' tapped twice (the second")
print("          tap lands where '<' was) never queues mining (live: '<' sat higher on the short")
print("          page; back on page 1 that spot was an ORES row, and the tap mined it)")
do
  local oremap = baseEnv.require("oremap")
  local keepMap, keepQueue, keepY = F.map, F.queue, F.cfg.build.y
  F.map, F.queue, F.oreSummaryCache = oremap.new(), {}, nil
  F.cfg.build.y = 70
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local UI = { F = F, buttons = {}, stock = {}, tab = "ORES" }
  local mon = { getSize = function() return 57, 20 end, clear = function() end, setCursorPos = function() end,
                setTextColor = function() end, setBackgroundColor = function() end, write = function() end }
  local function find(label) for _, b in ipairs(UI.buttons) do if b.label == label then return b end end end
  local function rows()
    local n = 0
    for _, b in ipairs(UI.buttons) do if b.label:find("^mine ") then n = n + 1 end end
    return n
  end
  -- one kind first, to learn how many rows a page holds; then a page and 2 more
  oremap.scan(F.map, { x = 1, y = -21, z = 3 }, 0, { { x = 1, y = -21, z = 3, name = "mod:ore00_ore", ore = true } })
  UIlib.draw(UI, mon)
  local headerRow = find("mine ore00") and find("mine ore00").y
  local per = 20 - 2 - (headerRow or 6)
  local ores = {}
  for i = 1, per + 2 do
    for k = 1, per + 4 - i do ores[#ores + 1] = { x = i, y = -30 - k, z = 9, name = ("mod:ore%02d_ore"):format(i), ore = true } end
  end
  oremap.scan(F.map, { x = 20, y = -40, z = 9 }, 60, ores)
  F.oreSummaryCache = nil
  UIlib.draw(UI, mon)
  local nextB = find(">")
  check(nextB and nextB.y == 19 and rows() == per, ("page 1 full (%d rows), the pager above the note: row %s"):format(rows(), tostring(nextB and nextB.y)))
  UIlib.touch(UI, nextB.x1, nextB.y)
  UIlib.draw(UI, mon)
  local prevB = find("<")
  check(UI.orePage == 2 and rows() <= 3 and prevB and prevB.y == nextB.y, "page 2: short, '<' on the same row as '>' was")
  local before = #F.queue
  UIlib.touch(UI, prevB.x1, prevB.y) -- back
  UIlib.draw(UI, mon)
  UIlib.touch(UI, prevB.x1, prevB.y) -- (the same spot again: a double tap)
  UIlib.draw(UI, mon)
  check(#F.queue == before, ("'<' twice: nothing queued (%d job%s)"):format(#F.queue - before, #F.queue - before == 1 and "" or "s"))
  -- one click held a little long: Minecraft repeats the use every 4 ticks,
  -- so the monitor gets two touches 200 ms apart: only the first counts
  UIlib.touch(UI, nextB.x1, nextB.y, 10000) -- '>': page 2
  UIlib.draw(UI, mon)
  local p = UI.orePage
  local second = UIlib.touch(UI, nextB.x1, nextB.y, 10200)
  UIlib.draw(UI, mon)
  check(p == 2 and second == nil and UI.orePage == 2, "a held click's repeat (200 ms, same spot) is ignored")
  local mineB = find("mine ore01") or find("mine ore02")
  local q0 = #F.queue
  UI.orePage = 1; UIlib.draw(UI, mon); mineB = find("mine ore01")
  UIlib.touch(UI, mineB.x1, mineB.y, 20000)
  UIlib.touch(UI, mineB.x1, mineB.y, 20200)
  check(#F.queue == q0 + 1, "one held click on an ore row: one job, not two (" .. (#F.queue - q0) .. ")")
  UIlib.draw(UI, mon)
  check(UIlib.touch(UI, nextB.x1, nextB.y, 21000) == ">", "a real second click (later) works")
  F.map, F.queue, F.cfg.build.y, F.oreSummaryCache = keepMap, keepQueue, keepY, nil
end

print("scenario: drawing FINDS and QUEUE walks no ore map and reads no storage (live: FINDS took")
print("          forever: its INSPECT count walked the whole map on every redraw)")
do
  local oremap = baseEnv.require("oremap")
  local keepMap, keepQueue, keepIns = F.map, F.queue, F.inspected
  F.map, F.queue, F.findsCache, F.inspected = oremap.new(), {}, nil, {}
  local blocks = {}
  for i = 1, 400 do blocks[#blocks + 1] = { x = i, y = -20, z = i % 7, name = "minecraft:stone_bricks" } end
  for i = 1, 6 do blocks[#blocks + 1] = { x = i * 3, y = -30, z = 2, name = "minecraft:spawner" } end
  oremap.scan(F.map, { x = 200, y = -25, z = 3 }, 220, blocks)
  F.anchor = F.anchor or { wx = 0, wy = 70, wz = 0 }
  F.queue[1] = { inspect = { { x = 3, y = -30, z = 2, name = "minecraft:spawner" } }, tools = { "advancedperipherals:block_reader" },
                 lanes = 0, length = 0, id = 950 }
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local UI = { F = F, buttons = {}, stock = {}, tab = "FINDS" }
  local screen = {}
  local mon = { getSize = function() return 57, 30 end, clear = function() end,
                setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                setBackgroundColor = function() end,
                write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
  UIlib.draw(UI, mon) -- (the first draw works FINDS out once; the map hasn't changed after)
  local walks, lists = 0, 0
  local cells = F.map.cells
  setmetatable(cells, { __pairs = function(t) walks = walks + 1; return next, t, nil end })
  local realList = F.deps.storage.list
  F.deps.storage.list = function(...) lists = lists + 1; return realList(...) end
  screen = {}
  UIlib.draw(UI, mon)
  local text = ""
  for i = 1, 30 do text = text .. (screen[i] or "") .. "\n" end
  UI.tab = "QUEUE"; UIlib.draw(UI, mon)
  check(walks == 0 and lists == 0, ("redraw: no map walk, no storage read (%d walks, %d reads)"):format(walks, lists))
  check(text:find("INSPECT UNKNOWN %(5, 1 in a job%)"), "the count still right: 6 unread, 1 of them in a job")
  F.deps.storage.list = realList
  setmetatable(cells, nil)
  F.map, F.queue, F.inspected, F.findsCache = keepMap, keepQueue, keepIns, nil
end

print("scenario: QUEUE tab: every waiting job with why it waits, an X to cancel each (its held ores")
print("          freed), CANCEL ALL; the jobs out with their turtle (live: no way to see the queue)")
do
  local oremap = baseEnv.require("oremap")
  local keepQueue, keepMap, keepTurtles, keepAuto = F.queue, F.map, F.turtles, F.mineAuto
  F.map, F.queue, F.turtles = oremap.new(), {}, {}
  F.turtles[400] = { id = 400, role = "miner", state = "assigned", label = "m-400",
                     job = { id = 901, only = "iron", lanes = 1, length = 16, y = 20 } }
  local insp = { inspect = { { x = 1, y = 1, z = 1, name = "minecraft:spawner" } }, tools = { "advancedperipherals:block_reader" },
                 lanes = 0, length = 0, id = 910 }
  F.queue[1] = insp
  local quartz = factory.queueJob(F, { only = "quartz", quantity = 30, y = 55, lanes = 3, length = 64 })
  F.map.held["5,5,5"] = quartz.id
  F.mineAuto = { on = true }
  local auto = factory.queueJob(F, { y = 13, lanes = 4, length = 64, sector = 0, along = 0, area = 0, auto = "mine" })
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local UI = { F = F, buttons = {}, stock = {}, tab = "QUEUE" }
  local screen = {}
  local mon = { getSize = function() return 57, 30 end, clear = function() end,
                setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                setBackgroundColor = function() end,
                write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
  local function draw()
    UI.buttons, screen = {}, {}
    local ok, err = pcall(UIlib.draw, UI, mon)
    local text = ""
    for i = 1, 30 do text = text .. (screen[i] or "") .. "\n" end
    if os.getenv("DUMP") then print(text) end
    local b = {}
    for _, bb in ipairs(UI.buttons) do b[bb.label] = bb end
    return ok, err, text, b
  end
  local ok, err, text, b = draw()
  check(ok, "QUEUE tab draws (" .. tostring(err) .. ")")
  check(text:find("QUEUE  3 waiting") and text:find("#910 inspect 1 block") and text:find("no block reader"),
    "the inspect job, and why it waits")
  check(text:find("#" .. quartz.id .. " 30x quartz") and text:find("no free miner"), "the quartz job: no free miner")
  check(text:find("%(AUTO%)") and text:find("#901") and text:find("m%-400"), "the AUTO job marked; the job out with its turtle")
  check(b["cancel " .. quartz.id] and b["CANCEL ALL"], "an X per job, and CANCEL ALL")
  UIlib.touch(UI, b["cancel " .. quartz.id].x1, b["cancel " .. quartz.id].y)
  check(#F.queue == 2 and F.map.held["5,5,5"] == nil, "X: the quartz job is gone, the ores it held are free")
  factory.cancelJob(F, auto.id)
  check(F.note:find("AUTO is on"), "an AUTO job: says AUTO queues the next: " .. F.note)
  ok, err, text, b = draw()
  UIlib.touch(UI, b["CANCEL ALL"].x1, b["CANCEL ALL"].y)
  check(#F.queue == 0, "CANCEL ALL: nothing waiting")
  -- CANCEL last job (GATHERING) goes the same way
  local q2 = factory.queueJob(F, { only = "iron", quantity = 5, y = 20, lanes = 1, length = 16 })
  F.map.held["6,6,6"] = q2.id
  F.selected = nil
  factory.stop(F)
  check(#F.queue == 0 and F.map.held["6,6,6"] == nil, "CANCEL last job: gone, its ores free too")
  F.queue, F.map, F.turtles, F.mineAuto = keepQueue, keepMap, keepTurtles, keepAuto
end

print("scenario: a built turtle that never reports in is built again (it holds its home and counts")
print("          for the fleet only that long)")
do
  local keepOrders, keepHomes = F.orders, F.homes
  F.homes = { { id = 4, role = "miner", x = 1, y = 1, z = -5, facing = "west", owner = "order:4" } }
  F.orders = { { id = 4, role = "miner", state = "built", step = "loadout", builtAt = W.clock - 100, install = { order = 4 } } }
  factory.tick(F)
  check(F.orders[1].state == "built", "just built: waited for")
  F.orders[1].builtAt = W.clock - 1000
  factory.tick(F)
  check(F.orders[1].state == "queued" and F.homes[1].owner == nil, "never came: queued again, its home free for the rebuild")
  F.orders, F.homes = keepOrders, keepHomes
end

print("scenario: an update with a path in a file name is rejected")
do
  local env = turtleEnv(M)
  local link = env.require("link")
  local diskBefore = DISK["startup.lua"]
  local ok = pcall(link.applyUpdate, { version = "evil", files = { ["disk/startup.lua"] = "print('owned')" } })
  check(DISK["startup.lua"] == diskBefore and M.files["version"] ~= "evil", "disk and turtle untouched")
end

print("scenario: the installer disk never installs onto the base")
do
  local files = { ["startup.lua"] = "BASE_STARTUP_RAN = true" }
  local env = setmetatable({ turtle = nil }, { __index = _G })
  env.fs = newFS(files, { disk = DISK })
  env.textutils = textutils
  env.shell = { getRunningProgram = function() return "disk/startup.lua" end,
                run = function(p) BASE_STARTUP_RAN = (p == "/startup.lua") end }
  env.os = setmetatable({ reboot = function() error("REBOOT") end }, { __index = os })
  local fn = assert(load(DISK["startup.lua"], "installer", "t", env))
  BASE_STARTUP_RAN = false
  local ok, err = pcall(fn)
  check(ok, "installer exits quietly on a computer (" .. tostring(err) .. ")")
  check(BASE_STARTUP_RAN, "and runs the base's own startup instead")
  check(files["agent.cfg"] == nil and files["oreminer.lua"] == nil, "nothing copied onto the base")
end

-- The layout from the real base: computer at (ox,0,oz) with a monitor next to
-- it, the modem BEHIND it, a cable over a 4-high wall to a home (chest at
-- oz+13, home spot oz+12 facing north), a branch running out of range.
local function topLayout(ox, oz, chest)
  W.set(ox, 0, oz, "computercraft:computer_advanced")
  W.set(ox - 1, 0, oz, "computercraft:monitor_advanced")
  W.set(ox, 0, oz + 1, "computercraft:wired_modem_full")
  for z = oz + 2, oz + 6 do W.set(ox, 0, z, "computercraft:cable") end
  for x = ox - 4, ox + 4 do for y = 0, 3 do W.set(x, y, oz + 7, "minecraft:cobblestone") end end
  for y = 1, 4 do W.set(ox, y, oz + 6, "computercraft:cable") end
  W.set(ox, 4, oz + 7, "computercraft:cable")
  for y = 4, 0, -1 do W.set(ox, y, oz + 8, "computercraft:cable") end
  for z = oz + 9, oz + 10 do W.set(ox, 0, z, "computercraft:cable") end
  W.set(ox, 0, oz + 11, "computercraft:wired_modem_full")
  newInv(chest, ox, 0, oz + 13)
  for z = oz + 2, oz + 60 do W.set(ox + 1, 0, z, "computercraft:cable") end
end

local function surveyorOnTop(id, ox, oz, coal)
  local T = newTurtleEntity(id, ox, 1, oz, 0)
  T.fuel = 0
  for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
  T.files["agent.cfg"] = ser({ role = "surveyor", base = 0 })
  T.inv[1] = { name = "minecraft:cobblestone", count = 8 }
  T.inv[2] = { name = "minecraft:compass", count = 1 }
  if coal > 0 then T.inv[3] = { name = "minecraft:coal", count = coal } end
  return T
end

local function homeAt(chest)
  for _, h in ipairs(F.homes) do if h.chest == chest then return h end end
end

print("scenario: surveyor on TOP of the computer, no fuel but coal; modem behind the computer a")
print("          level down, cable over a 4-high wall to a home, a branch running out of range")
do
  topLayout(40, 40, "minecraft:chest_77")
  local T = surveyorOnTop(60, 40, 40, 16)
  local minY, maxY, maxZ = 1, 1, 40
  local homesBefore = #F.homes
  bootTurtle(T)
  local ok = runUntil(function()
    minY, maxY, maxZ = math.min(minY, T.y), math.max(maxY, T.y), math.max(maxZ, T.z)
    return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done")
  end, 400000)
  check(ok, "the survey finished")
  check(T.fuel > 0 and (not T.inv[3] or T.inv[3].count < 16), "it fuelled itself from its coal")
  check(minY <= 0, "it climbed down off the computer: lowest y " .. minY)
  check(maxY >= 5, "it climbed over the wall: highest y " .. maxY)
  check(maxZ <= 40 + 33, "stayed within range of where it started: furthest z " .. maxZ)
  local home = homeAt("minecraft:chest_77")
  check(home ~= nil and home.facing == "north", "registered the home behind the wall, facing away from its chest")
  check(#F.homes == homesBefore + 1, "one new home")
  check(T.x == 40 and T.y == 1 and T.z == 40, ("back on the computer (%d,%d,%d)"):format(T.x, T.y, T.z))
  check(W.get(40, 3, 47) == "minecraft:cobblestone" and W.get(40, 0, 41) == "computercraft:wired_modem_full", "nothing dug")
  check((T.files["surveyor.log"] or ""):find("Survey done"), "it keeps a log: surveyor.log")
end

-- take every `item` out of storage (returns a function that puts it back)
local function withoutInStorage(item)
  local held = {}
  for name, I in pairs(W.inv) do
    if name:find("barrel") then
      for slot, st in pairs(I.slots) do if st.name == item then held[#held + 1] = { I, st.count }; I.take(slot) end end
    end
  end
  return function() for _, h in ipairs(held) do h[1].insert(item, h[2]) end end
end

print("scenario: like the real base: the modem behind the computer sits INSIDE a wall (can't be")
print("          seen); the cable carries on behind the wall to a home: it follows the chain from")
print("          the computer's hidden side (its neighbours), finds the cable, no wandering")
do
  local ox, oz = 900, 900
  for x = ox - 8, ox + 8 do for z = oz - 16, oz + 6 do W.set(x, -1, z, "minecraft:stone") end end
  W.set(ox, 0, oz, "computercraft:computer_advanced")
  W.set(ox - 1, 0, oz, "computercraft:monitor_advanced")
  for x = ox - 4, ox + 4 do for y = 0, 2 do W.set(x, y, oz - 1, "minecraft:cobblestone") end end
  W.set(ox, 0, oz - 1, "computercraft:wired_modem_full")          -- in the wall, behind the computer
  for z = oz - 10, oz - 2 do W.set(ox, 0, z, "computercraft:cable") end -- on the ground behind the wall
  W.set(ox, 0, oz - 11, "computercraft:wired_modem_full")
  newInv("minecraft:chest_92", ox, 0, oz - 13)                    -- home spot (ox,0,oz-12)
  local T = surveyorOnTop(92, ox, oz, 32)
  bootTurtle(T)
  local ok = runUntil(function() return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done") end, 400000)
  check(ok, "the survey finished")
  check(homeAt("minecraft:chest_92") ~= nil, "found the home behind the wall: " .. tostring((T.files["surveyor.log"] or ""):match("Mapped:[^\n]*")))
  local st = textutils.unserialize(T.files["surveyor.state"] or "{}") or {}
  check((st.steps or 0) < 300, "without wandering around: " .. tostring(st.steps) .. " steps")
  check(T.x == ox and T.y == 1 and T.z == oz, "back on the computer")
end

print("scenario: the same with only 4 coal and none in storage: it stops exploring in time,")
print("          marks the home, gets back")
do
  local backs = {}
  for _, item in ipairs(baseEnv.require("oreconf").FUEL_ORDER) do backs[#backs + 1] = withoutInStorage(item) end
  local function putBack() for _, b in ipairs(backs) do b() end end
  topLayout(140, 40, "minecraft:chest_78")
  local T = surveyorOnTop(62, 140, 40, 4)
  local lowest = math.huge
  bootTurtle(T)
  local ok = runUntil(function()
    lowest = math.min(lowest, T.fuel)
    return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done")
  end, 400000)
  check(ok, "the survey finished")
  check(T.x == 140 and T.y == 1 and T.z == 40, ("back on the computer (%d,%d,%d)"):format(T.x, T.y, T.z))
  check(homeAt("minecraft:chest_78") ~= nil, "registered the home")
  check(lowest > 0, "never ran dry: lowest fuel " .. lowest)
  check((T.files["surveyor.log"] or ""):find("stop exploring"), "said it stopped exploring for fuel")
  check((T.files["surveyor.log"] or ""):find("No fuel from the base"), "it asked the base first (storage had none)")
  putBack()
end

print("scenario: with 2 coal it makes a fuel run: the base pushes coal into it at a modem")
do
  W.inv["minecraft:barrel_0"].insert("minecraft:coal", 64)
  topLayout(240, 40, "minecraft:chest_79")
  local T = surveyorOnTop(64, 240, 40, 2)
  local lowest, maxZ = math.huge, 40
  bootTurtle(T)
  local ok = runUntil(function()
    lowest, maxZ = math.min(lowest, T.fuel), math.max(maxZ, T.z)
    return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done")
  end, 400000)
  check(ok, "the survey finished")
  check((T.files["surveyor.log"] or ""):find("The base gave me"), "got fuel from the base")
  check(maxZ >= 40 + 30, "so it explored the whole range: furthest z " .. maxZ)
  check(homeAt("minecraft:chest_79") ~= nil, "registered the home")
  check(T.x == 240 and T.y == 1 and T.z == 40 and lowest > 0, "back on the computer, never ran dry")
end

print("scenario: fuel on request: a turtle next to a modem gets coal pushed in; one off the network is told why")
do
  local barrel = W.inv["minecraft:barrel_0"]
  barrel.insert("minecraft:coal", 64)
  barrel.insert("minecraft:charcoal", 5)
  local function stored(item)
    local n = 0
    for _, I in pairs(W.inv) do if I.name:find("barrel") then n = n + I.count(item) end end
    return n
  end
  local coalBefore, charBefore = stored("minecraft:coal"), stored("minecraft:charcoal")
  local ask = 'local link = require("link"); local got, why = link.requestFuel(500); ' ..
              'local f = fs.open("ask.out", "w"); f.write(tostring(got) .. "|" .. tostring(why)); f.close()'
  local function asker(id, x, z, extra)
    local T = newTurtleEntity(id, x, 0, z, 0)
    T.fuel = 5
    for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
    T.files["agent.cfg"] = ser({ role = "miner", base = 0 })
    T.files["ask.lua"] = ask
    if extra then extra(T) end
    local env = turtleEnv(T)
    local co = coroutine.create(function() env.shell.run("ask") end)
    scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
    runUntil(function() return coroutine.status(co) == "dead" end, 5000)
    return T
  end
  W.set(300, 0, 299, "computercraft:wired_modem_full")
  local T = asker(70, 300, 300)
  local usedChar, usedCoal = charBefore - stored("minecraft:charcoal"), coalBefore - stored("minecraft:coal")
  check(T.fuel >= 505, "on the network: fuel 5 -> " .. T.fuel .. " (" .. tostring(T.files["ask.out"]) .. ")")
  check(usedChar == math.min(charBefore, 7) and usedChar + usedCoal == 7,
    ("charcoal first, then coal: %d charcoal + %d coal for 500 asked"):format(usedChar, usedCoal))
  local T2 = asker(71, 310, 300, function(t) t.left = "computercraft:wireless_modem_normal" end)
  check(T2.fuel == 5 and (T2.files["ask.out"] or ""):find("modem is off"), "off the network: no fuel, and why: " .. tostring(T2.files["ask.out"]))
end

print("scenario: a cable buried in the ground and a chest wall nearby: the survey ends, it")
print("          doesn't try to tunnel in its head or look at chests far from the network")
do
  local ox, oz = 700, 400
  for x = ox - 20, ox + 20 do for z = oz - 20, oz + 40 do for y = -6, -1 do W.set(x, y, z, "minecraft:stone") end end end
  W.set(ox, 0, oz, "computercraft:computer_advanced")
  W.set(ox, 0, oz + 1, "computercraft:wired_modem_full")          -- behind the computer, on the ground
  W.set(ox, -1, oz + 1, "computercraft:cable")                     -- then down into the ground
  for z = oz + 1, oz + 20 do W.set(ox, -2, z, "computercraft:cable") end -- buried
  W.set(ox, -1, oz + 21, "computercraft:cable")
  W.set(ox, 0, oz + 21, "computercraft:wired_modem_full")         -- up at the home
  newInv("minecraft:chest_90", ox, 0, oz + 23)                   -- home spot (ox,0,oz+22)
  -- a player's chest wall right next to the base, not on the network
  for x = ox - 12, ox - 1 do for y = 0, 1 do W.set(x, y, oz - 1, "minecraft:chest") end end
  local T = surveyorOnTop(90, ox, oz, 32)
  local maxZ, minX = oz, ox
  bootTurtle(T)
  local ok = runUntil(function()
    maxZ, minX = math.max(maxZ, T.z), math.min(minX, T.x)
    return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done")
  end, 400000)
  local st = textutils.unserialize(T.files["surveyor.state"] or "{}") or {}
  check(ok, "the survey finished")
  check((st.steps or 0) < 400, "in a bounded number of steps: " .. tostring(st.steps))
  check(minX > ox - 6, "didn't walk along the chest wall: furthest west " .. (minX - ox))
  -- (a cable buried all the way can't be followed without digging: that home
  -- is registered with $home or `home <role>`, as SETUP says)
  check(homeAt("minecraft:chest_90") == nil, "the home behind a fully buried cable is not guessed")
  check(T.x == ox and T.y == 1 and T.z == oz, "back on the computer")
  check((T.files["surveyor.log"] or ""):find("out of reach"), "reports the buried sides as out of reach")
end

print("scenario: FORGET a turtle that will never report again: record gone, home free, job back")
do
  local h = factory.addHome(F, { x = 40, y = 0, z = 40, facing = "north", role = "miner", source = "cfg" })
  h.owner = 99
  local job = { id = 9999, only = "iron", y = 16, quantity = 8 }
  F.turtles[99] = { id = 99, label = "miner-99", role = "miner", state = "mining", job = job, seen = W.clock }
  F.stopFor[99] = true
  F.selected = 99
  factory.forget(F)
  check(F.turtles[99] == nil and h.owner == nil and F.stopFor[99] == nil and F.selected == nil,
    "record gone, its home free, no stop pending")
  check(F.queue[1] and F.queue[1].id == 9999, "its job is back at the front of the queue")
  table.remove(F.queue, 1)
  factory.removeHome(F, h.id)
end

print("scenario: the home chest is a mailbox: a turtle claims it (or the survey found it), the base")
print("          sends what a turtle asks for at its chest, says what it could not, and empties the rest")
do
  local barrel = W.inv["minecraft:barrel_0"]
  for _, p in ipairs({ { "minecraft:charcoal", 64 }, { "minecraft:oak_sapling", 64 }, { "minecraft:birch_sapling", 64 },
                       { "minecraft:bone_meal", 64 }, { "minecraft:spruce_sapling", 200 } }) do barrel.insert(p[1], p[2]) end
  local chest = newInv("minecraft:chest_95", 800, 0, 800)
  local other = newInv("minecraft:chest_96", 810, 0, 800)
  -- a forester claims chest_95 with the marker trick
  -- another turtle unloads into its own chest during the claim: no guessing
  local busy = newInv("minecraft:chest_94", 790, 0, 800)
  local r0 = factory.handle(F, 95, { type = "status", state = "mark1", role = "forester", label = "f-95" })
  chest.insert("minecraft:cobblestone", 1)
  busy.insert("minecraft:cobblestone", 1)
  local rx = factory.handle(F, 95, { type = "status", state = "mark2", role = "forester", label = "f-95",
                                     marker = "minecraft:cobblestone" })
  check(rx.type == "nomark" and F.turtles[95].chest == nil, "two chests gained a cobblestone: no guess, try again")
  busy.take(busy.firstSlot())
  -- a miner unloads ore into its chest during the claim: only the marker counts
  local r1 = factory.handle(F, 95, { type = "status", state = "mark1", role = "forester", label = "f-95" })
  chest.insert("minecraft:cobblestone", 1)
  busy.insert("minecraft:raw_iron", 12)
  local r2 = factory.handle(F, 95, { type = "status", state = "mark2", role = "forester", label = "f-95",
                                     marker = "minecraft:cobblestone" })
  check(r1.type == "ok" and r2.type == "marked" and r2.chest == "minecraft:chest_95" and F.turtles[95].chest == "minecraft:chest_95",
    "claimed: " .. tostring(r2.chest))
  factory.handle(F, 95, { type = "status", state = "resting", role = "forester", label = "f-95" }) -- (keeps it)
  check(F.turtles[95].chest == "minecraft:chest_95", "the claim survives its next status")
  local function has(I, item) return I.count(item) end
  local function ask(id, req, have) return factory.handle(F, id, { type = "status", state = "supply", role = F.turtles[id].role,
                                                                   label = "t-" .. id, supply = req, have = have or {} }) end
  -- its haul is emptied into storage; nothing is kept in the chest unasked
  chest.insert("minecraft:oak_log", 40); chest.insert("minecraft:oak_sapling", 100)
  other.insert("minecraft:oak_log", 5) -- nobody's chest: just emptied
  factory.serviceChests(F)
  check(has(chest, "minecraft:oak_log") == 0 and has(chest, "minecraft:oak_sapling") == 0
    and has(chest, "minecraft:cobblestone") == 0, "its haul went to storage, nothing kept unasked")
  check(has(other, "minecraft:oak_log") == 0, "an unclaimed chest is just emptied")
  -- at its chest the forester asks; the base sends what it lacks, per selected kind
  F.saplings = {}
  factory.toggleSapling(F, "minecraft:oak_sapling"); factory.toggleSapling(F, "minecraft:birch_sapling")
  F.boneMeal = false; factory.toggleBoneMeal(F)
  check(W.inv["minecraft:barrel_1"].insert("minecraft:dirt", 30) == 30, "30 dirt in storage")
  local r = ask(95, { fuel = 16, saplings = 16, bonemeal = 32, dirt = 50 }, { ["minecraft:oak_sapling"] = 10, ["minecraft:charcoal"] = 4 })
  check(r.type == "supplied" and r.chest == "minecraft:chest_95", "supplied into its chest: " .. tostring(r.chest))
  check(has(chest, "minecraft:oak_sapling") == 6 and has(chest, "minecraft:birch_sapling") == 16,
    ("what it lacks per selected kind: oak %d (has 10), birch %d"):format(has(chest, "minecraft:oak_sapling"), has(chest, "minecraft:birch_sapling")))
  check(has(chest, "minecraft:spruce_sapling") == 0, "not the unselected spruce")
  check(has(chest, "minecraft:bone_meal") == 32 and has(chest, "minecraft:charcoal") == 12, "bone meal 32, charcoal 12 (has 4)")
  check(has(chest, "minecraft:dirt") == 30 and r.short.dirt == 20, "all 30 dirt there is, and it says 20 are short: " .. tostring(r.short.dirt))
  check(r.plant and #r.plant == 2, "and which kinds to plant")
  factory.serviceChests(F)
  check(has(chest, "minecraft:dirt") == 30, "a delivery waits for the turtle to take it")
  factory.handle(F, 95, { type = "status", state = "resting", role = "forester", label = "f-95" }) -- (it took it)
  factory.serviceChests(F)
  check(has(chest, "minecraft:dirt") == 0, "after its next status the chest is emptied again")
  -- its turn at the chest: what is in it goes to storage first (it takes all it finds)
  chest.insert("minecraft:oak_log", 30)
  ask(95, { fuel = 16 })
  check(has(chest, "minecraft:oak_log") == 0 and has(chest, "minecraft:charcoal") == 16, "logs stored, then fuel sent")
  factory.serviceChests(F)
  -- auto (nothing selected): the kind storage has most of
  F.saplings = {}
  ask(95, { saplings = 16 })
  check(has(chest, "minecraft:spruce_sapling") == 16 and has(chest, "minecraft:oak_sapling") == 0, "auto: spruce (most in storage)")
  factory.handle(F, 95, { type = "status", state = "resting", role = "forester", label = "f-95" })
  factory.serviceChests(F)
  -- the live forester-4: the surveyor recorded its home's chest, its own claim never went through
  local hc = newInv("minecraft:chest_98", 830, 0, 800)
  F.turtles[98] = { id = 98, role = "forester", seen = W.clock } -- (no chest of its own)
  table.insert(F.homes, { id = 998, x = 830, y = 0, z = 801, facing = "north", role = "forester",
                          source = "survey", chest = "minecraft:chest_98", owner = 98 })
  r = ask(98, { fuel = 16 })
  check(r.chest == "minecraft:chest_98" and has(hc, "minecraft:charcoal") == 16, "its home's chest from the survey: 16 charcoal")
  table.remove(F.homes); F.turtles[98] = nil
  -- a turtle at a home without a chest on record claims it: the chest goes on the HOME
  local cc = newInv("minecraft:chest_93", 840, 0, 800)
  F.turtles[96] = { id = 96, role = "miner", seen = W.clock }
  table.insert(F.homes, { id = 996, x = 840, y = 0, z = 801, facing = "north", role = "miner", source = "cfg", owner = 96 })
  factory.handle(F, 96, { type = "status", state = "mark1", role = "miner", label = "m-96" })
  cc.insert("minecraft:cobblestone", 1)
  local rm = factory.handle(F, 96, { type = "status", state = "mark2", role = "miner", label = "m-96", marker = "minecraft:cobblestone" })
  check(rm.type == "marked" and F.homes[#F.homes].chest == "minecraft:chest_93" and F.turtles[96].chest == nil,
    "claimed: the chest is on its home, not on the turtle: " .. tostring(rm.type) .. " " .. tostring(F.homes[#F.homes].chest))
  table.remove(F.homes); F.turtles[96] = nil; factory.serviceChests(F)
  -- (live: Nether homes side by side, all alike) a miner one block off marks
  -- the chest of the home NEXT to its own: not claimed; it is told where it is
  local ca, cb = newInv("minecraft:chest_91", 850, 0, 800), newInv("minecraft:chest_92", 851, 0, 800)
  F.turtles[94] = { id = 94, role = "miner", seen = W.clock }
  table.insert(F.homes, { id = 994, x = 850, y = 1, z = 799, facing = "west", role = "miner", source = "chat", owner = 94,
                          chest = "minecraft:chest_91" })
  table.insert(F.homes, { id = 995, x = 850, y = 1, z = 798, facing = "west", role = "miner", source = "chat", owner = 93,
                          chest = "minecraft:chest_92" })
  factory.handle(F, 94, { type = "status", state = "mark1", role = "miner", label = "m-94" })
  cb.insert("minecraft:cobblestone", 1)
  local re = factory.handle(F, 94, { type = "status", state = "mark2", role = "miner", label = "m-94", marker = "minecraft:cobblestone" })
  check(re.type == "elsewhere" and re.offset and re.offset.x == 0 and re.offset.y == 0 and re.offset.z == -1,
    "at the next home's chest: 'elsewhere', that home 0,0,-1 from its own: " .. tostring(re.type))
  check(F.homes[#F.homes - 1].chest == "minecraft:chest_91" and F.homes[#F.homes].chest == "minecraft:chest_92",
    "neither home's chest changed hands")
  table.remove(F.homes); table.remove(F.homes); F.turtles[94] = nil; factory.serviceChests(F)
  -- a turtle whose chest the base doesn't know: it is told so (and claims it)
  F.turtles[97] = { id = 97, role = "miner", seen = W.clock }
  check(ask(97, { fuel = 16 }).type == "nochest", "no chest known: nochest")
  F.turtles[97] = nil
  -- tools for its toolbelt: one from storage; one storage hasn't is crafted
  check(W.inv["minecraft:barrel_1"].insert("advancedperipherals:geo_scanner", 1) == 1, "a Geo Scanner in storage")
  factory.handle(F, 95, { type = "status", state = "resting", role = "forester", label = "f-95" })
  factory.serviceChests(F)
  local tr = ask(95, { tools = { "advancedperipherals:geo_scanner", "advancedperipherals:environment_detector",
                                 "minecraft:diamond_block" } })
  check(has(chest, "advancedperipherals:geo_scanner") == 1, "the scanner sent to its chest")
  check(tr.short["advancedperipherals:environment_detector"] == 1, "the detector: none in storage, says so")
  check(has(chest, "minecraft:diamond_block") == 0 and not tr.short["minecraft:diamond_block"], "only real tools are asked for")
  local tc = factory.toolsToCraft(F, storage.open(net).list())
  check(#tc == 1 and tc[1][1] == "advancedperipherals:environment_detector", "the base will craft the detector")
  F.toolWants = nil
  factory.handle(F, 95, { type = "status", state = "resting", role = "forester", label = "f-95" })
  factory.serviceChests(F)
end

print("scenario: a modem that only touches a turtle goes off when it leaves; one with a barrel stays on")
do
  local function probe(id, x, withBarrel)
    W.set(x, -1, 400, "computercraft:wired_modem_full")       -- under the turtle's home spot
    if withBarrel then newInv("minecraft:barrel_" .. id, x + 1, -1, 400) end
    local T = newTurtleEntity(id, x, 0, 400, 0)
    T.fuel = 100
    local api = turtleEnv(T).turtle
    local before = storage.open(net).findTurtle(id) ~= nil
    api.forward(); api.back()                                  -- leaves home and comes back
    return before, storage.open(net).findTurtle(id) ~= nil
  end
  local b1, a1 = probe(80, 500, false)
  check(b1 and not a1, "alone: on the network at first, off after it left and came back")
  local b2, a2 = probe(81, 510, true)
  check(b2 and a2, "with a barrel against the modem: still on when it comes back")
end

print("scenario: TINY FUEL: furnaces get one tiny coal per item (blast: per two); off: coal as before")
do
  local production = baseEnv.require("production")
  local sent = {}
  local fake = {
    furnaces = function() return { { name = "furnace_a" }, { name = "blast_b", blast = true } } end,
    slots = function() return {} end,
    storeSlot = function() end,
    send = function(to, item, n, _, slot) sent[#sent + 1] = { to, item, n, slot }; return n end,
  }
  local stock = { ["minecraft:raw_gold"] = 3, ["minecraft:raw_iron"] = 5, ["utilitarian:tiny_charcoal"] = 20,
                  ["minecraft:coal"] = 100 }
  local function fuelOf(to)
    for _, x in ipairs(sent) do if x[1] == to and x[4] == 2 then return x[2], x[3] end end
  end
  production.smelt(fake, production.DEFAULTS, false, stock, true)
  local i1, n1 = fuelOf("furnace_a")
  local i2, n2 = fuelOf("blast_b")
  check(i1 == "utilitarian:tiny_charcoal" and n1 == 3, "furnace, 3 raw gold: 3 tiny (" .. tostring(i1) .. " " .. tostring(n1) .. ")")
  check(i2 == "utilitarian:tiny_charcoal" and n2 == 3, "blast furnace, 5 raw iron: 3 tiny (" .. tostring(i2) .. " " .. tostring(n2) .. ")")
  sent = {}
  production.smelt(fake, production.DEFAULTS, false, stock, false)
  i1, n1 = fuelOf("furnace_a")
  check(i1 == "minecraft:coal" and n1 == 8, "switch off: 8 coal as before (" .. tostring(i1) .. " " .. tostring(n1) .. ")")
  -- the live furnaces: coal already in the fuel slot. With TINY FUEL on it
  -- must not be topped up with more coal for ever: it goes back to storage,
  -- the furnace gets tiny pieces
  sent = {}
  local stored = {}
  local liveFake = {
    furnaces = function() return { { name = "ironfurnaces:gold_furnace_0" } } end,
    slots = function() return { [1] = { name = "alltheores:iron_dust", count = 11 },
                                [2] = { name = "minecraft:coal", count = 3 } } end,
    storeSlot = function(name, slot) stored[#stored + 1] = slot; return 3 end,
    send = function(to, item, n, _, slot) sent[#sent + 1] = { to, item, n, slot }; return n end,
  }
  local report = {}
  production.smelt(liveFake, production.DEFAULTS, false, stock, true, report)
  local fi, fn = fuelOf("ironfurnaces:gold_furnace_0")
  local tookCoal = false
  for _, sl in ipairs(stored) do if sl == 2 then tookCoal = true end end
  check(tookCoal and fi == "utilitarian:tiny_charcoal" and fn == 11,
    ("coal in the fuel slot: back to storage, 11 tiny for 11 items (%s %s, coal taken %s)"):format(tostring(fi), tostring(fn), tostring(tookCoal)))
  check(table.concat(report, "\n"):find("tiny 20"), "production.txt shows the tiny stock")
  -- the craft: wanted only with charcoal to make it from, then the REAL recipe
  local w = production.wantedTiny({ ["minecraft:charcoal"] = 3 }, production.DEFAULTS)
  check(w[1] and w[1][1] == "utilitarian:tiny_charcoal" and w[1][2] == 24, "wants 3 charcoal made into 24 tiny")
  check(#production.wantedTiny({ ["minecraft:coal"] = 10 }, production.DEFAULTS) == 0, "never eats the turtles' coal reserve")
  local job = production.plan({ ["minecraft:charcoal"] = 3 }, false, w)
  check(job and job.item == "utilitarian:tiny_charcoal" and job.grid[1] == "minecraft:charcoal", "the planner makes it a craft job")
  local CT = newTurtleEntity(72, 320, 0, 300, 0)
  CT.right = "minecraft:crafting_table"
  CT.inv[1] = { name = "minecraft:charcoal", count = 3 }
  local env = turtleEnv(CT)
  env.turtle.select(1)
  check(env.turtle.craft() and CT.inv[1] and CT.inv[1].name == "utilitarian:tiny_charcoal" and CT.inv[1].count == 24,
    "crafted by the real Utilitarian recipe: " .. textutils.serialize(CT.inv[1]))
end

print("scenario: out of charcoal, with logs and a pile of dust to smelt: a furnace makes charcoal")
print("          first (without fuel nothing smelts; dust first starved the live base of charcoal)")
do
  local production = baseEnv.require("production")
  local sent = {}
  local fake = {
    furnaces = function() return { { name = "furnace_a" }, { name = "furnace_b" } } end,
    slots = function() return {} end,
    storeSlot = function() end,
    send = function(to, item, n, _, slot) sent[#sent + 1] = { to, item, n, slot }; return n end,
  }
  local stock = { ["alltheores:iron_dust"] = 200, ["alltheores:copper_dust"] = 100,
                  ["minecraft:oak_log"] = 40, ["minecraft:coal"] = 100 }
  production.smelt(fake, production.DEFAULTS, true, stock, false)
  local logs, dust = 0, 0
  for _, x in ipairs(sent) do
    if x[4] == 1 and x[2] == "minecraft:oak_log" then logs = logs + x[3] end
    if x[4] == 1 and x[2]:find("_dust$") then dust = dust + x[3] end
  end
  check(logs > 0, "logs went into a furnace for charcoal: " .. logs)
  check(logs <= 40 - production.DEFAULTS.keepLogs, "but it keeps its logs for planks: " .. logs)
  -- with plenty of charcoal (over its target, fuel taken out too), the dust gets the furnaces
  sent = {}
  stock["minecraft:charcoal"] = 200
  production.smelt(fake, production.DEFAULTS, true, stock, false)
  logs = 0
  for _, x in ipairs(sent) do if x[4] == 1 and x[2] == "minecraft:oak_log" then logs = logs + x[3] end end
  check(logs == 0, "enough charcoal: no logs smelted: " .. logs)
end

print("scenario: logs of many kinds (a mixed forest), none over 16 alone: they still make charcoal;")
print("          16 logs in all are kept for planks")
do
  local production = baseEnv.require("production")
  local sent = {}
  local fake = {
    furnaces = function() return { { name = "furnace_a" }, { name = "furnace_b" } } end,
    slots = function() return {} end,
    storeSlot = function() end,
    send = function(to, item, n, _, slot) sent[#sent + 1] = { to, item, n, slot }; return n end,
  }
  local stock = { ["minecraft:oak_log"] = 13, ["minecraft:birch_log"] = 12, ["minecraft:cherry_log"] = 14,
                  ["minecraft:spruce_log"] = 11, ["minecraft:acacia_log"] = 10, ["minecraft:coal"] = 100 }
  local report = {}
  production.smelt(fake, production.DEFAULTS, false, stock, false, report)
  local logs = 0
  for _, x in ipairs(sent) do if x[4] == 1 and x[2]:find("_log$") then logs = logs + x[3] end end
  check(logs > 0, "60 logs of 5 kinds: charcoal is made: " .. logs)
  local text = table.concat(report, "\n")
  check(text:find("stock: logs 60 %(keep 16%), charcoal 0") and text:find("furnace_a: in %-") and text:find("given %d+ minecraft:cherry_log"),
    "the production report says so:\n" .. text)
  check(logs <= 60 - 16, "16 logs in all kept: " .. logs .. " smelted")
end

print("scenario: the ore map: scans add what they see and drop what is gone, digs remove,")
print("          jobs find the nearest of their kind (ores only, below a height), packed for disk, pruned")
do
  local oremap = baseEnv.require("oremap")
  local m = oremap.new()
  local IRON, COAL, CHEST = "minecraft:iron_ore", "minecraft:coal_ore", "minecraft:chest"
  local function at(x, y, z) return oremap.get(m, x, y, z) end
  oremap.scan(m, { x = 0, y = 0, z = 0 }, 8, { { x = 1, y = 0, z = 0, name = IRON, ore = true },
    { x = 5, y = -2, z = 3, name = COAL, ore = true }, { x = 8, y = 8, z = 8, name = CHEST } })
  oremap.scan(m, { x = 40, y = 0, z = 0 }, 8, { { x = 41, y = 1, z = 0, name = IRON, ore = true } })
  check(at(1, 0, 0) == IRON and at(8, 8, 8) == CHEST and at(41, 1, 0) == IRON and m.n == 4, "a scan adds every block it lists")
  -- the same place scanned again: the coal is gone (someone dug it)
  oremap.scan(m, { x = 0, y = 0, z = 0 }, 8, { { x = 1, y = 0, z = 0, name = IRON, ore = true }, { x = 8, y = 8, z = 8, name = CHEST } })
  check(at(5, -2, 3) == nil and at(1, 0, 0) == IRON and m.n == 3, "a later scan drops what it no longer sees")
  check(at(41, 1, 0) == IRON, "but nothing outside its cube (-8..8 on each axis)")
  local all = oremap.find(m, { x = 0, y = 0, z = 0 }, nil, 10)
  check(#all == 2 and all[1].x == 1 and all[2].x == 41, "all ores, nearest first, and no chest: " .. #all)
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, "coal", 10) == 0, "only the job's kind")
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, nil, 10, { y = 0 }) == 1, "none above a height (41,1,0 is)")
  oremap.hold(m, { all[1] }, 7)
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, "iron", 10) == 1, "an ore held for job 7 isn't handed out again")
  check(oremap.holders(m)[7], "job 7 holds something")
  -- another miner's scan over it, still seeing the iron: the hold stays
  oremap.scan(m, { x = 2, y = 0, z = 0 }, 8, { { x = 1, y = 0, z = 0, name = IRON, ore = true }, { x = 8, y = 8, z = 8, name = CHEST } })
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, "iron", 10) == 1, "a scan that still sees a held ore keeps it held")
  oremap.release(m, 7)
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, "iron", 10) == 2, "released when the job ends")
  oremap.mined(m, { { x = 1, y = 0, z = 0 } })
  check(at(1, 0, 0) == nil and m.n == 2, "dug: gone")
  -- an ore known by its tag: a job for "osmium" finds a block named otherwise
  oremap.scan(m, { x = 0, y = -30, z = 0 }, 8, { { x = 2, y = -31, z = 2, name = "mod:weird_rock", ore = true, kind = "osmium" } })
  check(#oremap.find(m, { x = 0, y = 0, z = 0 }, "osmium", 10) == 1, "an ore kind from its c:ores tag matches")
  -- disk: packed (negative coordinates too), read back the same
  for i = 1, 300 do oremap.scan(m, { x = -i * 100, y = -40, z = -7 }, 8,
    { { x = -i * 100 - 3, y = -41, z = -9, name = "alltheores:osmium_ore", ore = true, kind = "osmium" } }) end
  local text = textutils.serialize(oremap.pack(m))
  local back = oremap.load(textutils.unserialize(text))
  local same = back.n == m.n
  oremap.each(m, function(x, y, z, v) if oremap.get(back, x, y, z) ~= v then same = false end end)
  check(same and back.isOre["alltheores:osmium_ore"] == "osmium" and back.isOre["mod:weird_rock"] == "osmium"
    and not back.isOre[CHEST] and back.scans["-100,-40,-7"] == 8 and oremap.get(back, -30003, -41, -9),
    "packed and read back: the same map (negative coordinates, ore kinds)")
  -- a real scan: dozens of blocks in one cell
  local dense, ores, plain = oremap.new(), {}, {}
  for i = 0, 99 do
    local o = { x = i % 10, y = -30 - (i % 7), z = math.floor(i / 10), name = "minecraft:deepslate_iron_ore", ore = true }
    ores[#ores + 1] = o
    plain[o.x .. "," .. o.y .. "," .. o.z] = o.name
  end
  oremap.scan(dense, { x = 5, y = -33, z = 5 }, 8, ores)
  local packed, flat = textutils.serialize(oremap.pack(dense)), textutils.serialize(plain)
  check(#packed * 3 < #flat, ("packed is a third of plain or less: %d bytes vs %d"):format(#packed, #flat))
  -- too little room: the farthest go, the rest still loads
  local budget = math.max(16 * 1024 + 1, math.floor(#text / 2))
  local big = oremap.load(textutils.unserialize(text))
  for i = 1, 2000 do oremap.put(big, -i, -50, 3, "alltheores:osmium_ore") end
  local data, dropped = oremap.encode(big, budget, textutils.serialize)
  check(data and #data <= budget and dropped > 0, ("fits the room: %s bytes, %d dropped"):format(data and #data or "-", dropped or 0))
  local kept = oremap.load(textutils.unserialize(data or "{}"))
  check(oremap.get(kept, 41, 1, 0) == IRON and oremap.get(kept, -30003, -41, -9) == nil, "the nearest kept, the farthest dropped")
  -- no room at all: nothing written, nothing wiped
  local before = big.n
  local none, why = oremap.encode(big, 1000, textutils.serialize)
  check(none == nil and big.n == before, "no room at all: nothing to write (" .. tostring(why) .. "), the map untouched")
end

print("scenario: the base keeps the map in its frame: a miner's report from its home, a status")
print("          with only the map, jobs handed the nearest known ores (held), released when done")
do
  local oremap = baseEnv.require("oremap")
  F.map = oremap.new()
  F.turtles[120] = { id = 120, role = "miner", seen = W.clock, state = "assigned" }
  F.turtles[121] = { id = 121, role = "miner", seen = W.clock, state = "idle" }
  table.insert(F.homes, { id = 9120, x = 10, y = -3, z = 20, facing = "north", role = "miner", owner = 120 })
  table.insert(F.homes, { id = 9121, x = 14, y = -3, z = 20, facing = "north", role = "miner", owner = 121 })
  local rep = { scans = { { x = 0, y = -20, z = -16, r = 8, ores = {
      { x = 2, y = -21, z = -16, name = "minecraft:iron_ore", ore = true },
      { x = 3, y = -21, z = -16, name = "minecraft:iron_ore", ore = true },
      { x = -4, y = -19, z = -12, name = "minecraft:spawner" },
      -- iron just under the home: a job would dig up toward the base for it
      { x = 1, y = -2, z = 0, name = "minecraft:iron_ore", ore = true } } } },
    mined = { { x = 0, y = -20, z = -17 } } }
  local r = factory.handle(F, 120, { type = "status", state = "map", role = "miner", label = "m-120", map = rep })
  check(r and r.type == "ok" and F.turtles[120].state == "assigned", "a map status: ok, its record unchanged")
  check(oremap.get(F.map, 12, -24, 4) == "minecraft:iron_ore" and oremap.get(F.map, 6, -22, 8) == "minecraft:spawner",
    "stored in the base's frame (home 10,-3,20 + offset)")
  check(F.mapDirty, "and marked for saving")
  -- someone with no home at the base: its report can't be placed
  F.turtles[122] = { id = 122, role = "miner", seen = W.clock }
  factory.handle(F, 122, { type = "status", state = "map", role = "miner", label = "m-122", map = rep })
  check(F.map.n == 4, "a miner without a home at the base adds nothing: " .. F.map.n)
  -- an iron job for 121: it gets the two known iron ores, in its own frame
  local qBefore = #F.queue
  local job = factory.queueJob(F, { only = "iron", y = -20, quantity = 8 })
  while #F.queue > 1 do table.remove(F.queue, 1) end
  local jr = factory.handle(F, 121, { type = "status", state = "idle", role = "miner", label = "m-121", fuel = 5000 })
  check(jr.type == "job" and jr.known and #jr.known == 2,
    "job with the known iron, not the one just under home: " .. tostring(jr.known and #jr.known))
  local at = {}
  for _, o in ipairs(jr.known or {}) do at[o.x .. "," .. o.y .. "," .. o.z] = true end
  check(at["-2,-21,-16"] and at["-1,-21,-16"] and jr.known[1].x == -1,
    "in the miner's frame (from its home 14,-3,20), nearest first")
  -- a second iron job meanwhile: those are held
  factory.queueJob(F, { only = "iron", y = -20, quantity = 8 })
  F.turtles[120].state = "idle"
  local jr2 = factory.handle(F, 120, { type = "status", state = "idle", role = "miner", label = "m-120", fuel = 5000 })
  check(jr2.type == "job" and not jr2.known, "another job doesn't get the held ores")
  factory.handle(F, 121, { type = "status", state = "done", role = "miner", label = "m-121", job = jr.job, mined = 2 })
  check(next(F.map.held) == nil or (function() for _, id in pairs(F.map.held) do if id == jr.job.id then return false end end return true end)(),
    "done: its holds released")
  check(F.turtles[121].job == nil, "done: no job on its record (idle means idle)")
  factory.handle(F, 121, { type = "status", state = "idle", role = "miner", label = "m-121", job = jr.job, fuel = 5000 })
  check(F.turtles[121].state ~= "idle" or F.turtles[121].job == nil,
    "idle, with its last job in the message: still no job on its record")
  -- the build spot moves: the map (placed from homes in the old frame) is dropped
  local had = F.map.n
  local spot = F.buildSpot and { x = F.buildSpot.x, y = F.buildSpot.y, z = F.buildSpot.z } or { x = 0, y = 0, z = 0 }
  factory.setBuildSpot(F, { x = spot.x + 5, y = spot.y, z = spot.z })
  check(had > 0 and F.map.n == 0, "a new build spot clears the ore map: " .. had .. " -> " .. F.map.n)
  factory.setBuildSpot(F, spot) -- (back, for the scenarios after this one)
  -- a job that vanished (its turtle gone without "done"): the base's tick frees its ores
  oremap.hold(F.map, { { x = 12, y = -24, z = 4 } }, 4242)
  pcall(factory.tick, F)
  check(not oremap.holders(F.map)[4242], "a vanished job's held ores are freed by the tick")
  F.queue = {}
  F.turtles[120], F.turtles[121], F.turtles[122] = nil, nil, nil
  for i = #F.homes, 1, -1 do if F.homes[i].id == 9120 or F.homes[i].id == 9121 then table.remove(F.homes, i) end end
end

print("scenario: the live deadlock: both furnaces hold iron dust, no fuel anywhere, 33 logs: the")
print("          dust goes back, logs go in, and logs fuel them until there is charcoal")
do
  local production = baseEnv.require("production")
  local sent, stored = {}, {}
  local slots = { furnace_a = { [1] = { name = "alltheores:iron_dust", count = 15 } },
                  furnace_b = { [1] = { name = "alltheores:iron_dust", count = 3 } } }
  local fake = {
    furnaces = function() return { { name = "furnace_a" }, { name = "furnace_b" } } end,
    slots = function(name) return slots[name] end,
    storeSlot = function(name, slot)
      local st = slots[name][slot]
      if not st then return 0 end
      stored[#stored + 1] = { name, slot, st.name }
      slots[name][slot] = nil
      return st.count
    end,
    send = function(to, item, n, _, slot) sent[#sent + 1] = { to, item, n, slot }; return n end,
  }
  local stock = { ["alltheores:iron_dust"] = 0, ["minecraft:oak_log"] = 20, ["minecraft:birch_log"] = 13 }
  local report = {}
  production.smelt(fake, production.DEFAULTS, false, stock, false, report)
  local back, logsIn, logFuel = 0, 0, 0
  for _, x in ipairs(stored) do if x[2] == 1 and x[3] == "alltheores:iron_dust" then back = back + 1 end end
  for _, x in ipairs(sent) do
    if x[4] == 1 and x[2]:find("_log$") then logsIn = logsIn + x[3] end
    if x[4] == 2 and x[2]:find("_log$") then logFuel = logFuel + x[3] end
  end
  check(back >= 1, "the stuck dust went back to storage: " .. back .. " furnace(s)\n" .. table.concat(report, "\n"))
  check(logsIn > 0, "logs went in for charcoal: " .. logsIn)
  check(logFuel > 0, "and logs as fuel (no charcoal, no coal): " .. logFuel)
  check(logsIn + logFuel <= 33 - 16, "16 logs still kept: " .. (logsIn + logFuel) .. " used")
end

print("scenario: Iron Furnaces (any of its kinds) are furnaces too: same slots as vanilla (CC asks")
print("          without a side: the mod's full view, input 1, fuel 2, output 3, augments after)")
do
  local st = storage.open(net)
  local iron = newFurnace("ironfurnaces:diamond_furnace_0")
  iron.size = 7
  local seen = false
  for _, f in ipairs(st.furnaces()) do
    if f.name == "ironfurnaces:diamond_furnace_0" then seen = not f.blast end
  end
  check(seen, "listed among the furnaces (not a blast furnace)")
  check(storage.classify("ironfurnaces:million_furnace_3") == "furnace" and storage.classify("ironfurnaces:iron_furnace_12") == "furnace",
    "every kind, by its network name")
  check(storage.classify("ironfurnaces:wireless_energy_heater_0") == nil, "not its other blocks")
  for i = #W.furnaces, 1, -1 do if W.furnaces[i] == iron then table.remove(W.furnaces, i) end end
  W.inv["ironfurnaces:diamond_furnace_0"] = nil
end

print("scenario: an Environment Detector is planned from what storage has (any wool, sapling,")
print("          leaves, crop) and crafted by the REAL recipe")
do
  local production = baseEnv.require("production")
  local stock = { ["minecraft:red_wool"] = 4, ["minecraft:birch_sapling"] = 3, ["minecraft:oak_leaves"] = 2,
                  ["minecraft:carrot"] = 5, ["advancedperipherals:peripheral_casing"] = 1 }
  local job = production.plan(stock, false, { { "advancedperipherals:environment_detector", 1 } })
  check(job and job.item == "advancedperipherals:environment_detector", "planned: " .. tostring(job and job.item))
  local CT = newTurtleEntity(73, 330, 0, 300, 0)
  CT.right = "minecraft:crafting_table"
  for cell, item in pairs(job and job.grid or {}) do CT.inv[cell] = { name = item, count = 1 } end
  local env = turtleEnv(CT)
  env.turtle.select(1)
  check(env.turtle.craft() and CT.inv[1] and CT.inv[1].name == "advancedperipherals:environment_detector",
    "crafted by the real recipe: " .. textutils.serialize(CT.inv[1]))
end

print("scenario: no cobblestone, only coal (it was carried there and dropped its things): it marks")
print("          the home chest with a piece of coal")
do
  topLayout(340, 40, "minecraft:chest_93")
  local T = surveyorOnTop(93, 340, 40, 32)
  T.inv[1] = nil -- no cobblestone
  bootTurtle(T)
  local ok = runUntil(function() return T.files["surveyor.state"] and T.files["surveyor.state"]:find("done") end, 400000)
  check(ok and homeAt("minecraft:chest_93") ~= nil, "home registered with a coal marker")
end

print("scenario: stranded away from its start: 'surveyor survey' refuses, 'surveyor home' brings it back")
do
  W.set(200, 0, 40, "computercraft:computer_advanced")
  local T = newTurtleEntity(63, 203, 1, 40, 1) -- 3 east of its start, facing east
  T.fuel = 100
  for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
  T.files["agent.cfg"] = ser({ role = "surveyor", base = 0 })
  T.inv[2] = { name = "minecraft:compass", count = 1 }
  T.files["surveyor.state"] = ser({ pos = { x = 3, y = 0, z = 0 }, heading = 1, steps = 50, stranded = true, homes = {} })
  T.files["surveyor.map"] = ser({ ["0,0,0"] = false, ["1,0,0"] = false, ["2,0,0"] = false, ["3,0,0"] = false })
  local env = turtleEnv(T)
  local co = coroutine.create(function() env.shell.run("surveyor", "survey") end)
  scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
  runUntil(function() return coroutine.status(co) == "dead" end, 2000)
  check(T.x == 203 and (T.files["surveyor.state"] or ""):find("stranded"), "'surveyor survey' refused: map and state kept")
  co = coroutine.create(function() env.shell.run("surveyor", "home") end)
  scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
  runUntil(function() return coroutine.status(co) == "dead" end, 20000)
  check(T.x == 200 and T.y == 1 and T.z == 40, ("'surveyor home' took it back (%d,%d,%d)"):format(T.x, T.y, T.z))
  check((T.files["surveyor.state"] or ""):find("done") and not T.files["surveyor.state"]:find("stranded"), "and marked the survey done")
end

print("scenario: a new turtle's home is a pocket under a cable (like the live miner): it can't go")
print("          straight down; it goes down a neighbouring column and walks in sideways")
do
  local ox, oy, oz = 500, 10, 500              -- the build spot
  for x = ox - 2, ox + 8 do for z = oz - 2, oz + 8 do W.set(x, oy - 4, z, "minecraft:stone") end end -- floor
  local tx, tz = ox + 3, oz + 2                -- home: (3,-3,2) from the build spot
  -- a roof over the home and its straight neighbours (at -1 and -2), open only diagonally
  for _, c in ipairs({ { 0, 0 }, { -1, 0 }, { 1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { -1, 1 }, { 1, -1 } }) do
    W.set(tx + c[1], oy - 1, tz + c[2], c[1] == 0 and c[2] == 0 and "computercraft:cable" or "minecraft:dirt")
    W.set(tx + c[1], oy - 2, tz + c[2], "minecraft:dirt")
  end
  -- the way in: down at (-1,-1) from the home, then x+1, then z+1 (the rest of row tz-1 stays shut)
  local T = newTurtleEntity(95, ox, oy, oz, 0)
  T.fuel = 500
  T.right = "minecraft:compass"
  for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
  T.files["agent.cfg"] = ser({ role = "miner", base = 0, needsHome = true,
                               slot = { x = 3, y = -3, z = 2, facing = "south" }, homeY = 10 })
  T.files["fly.lua"] = 'require("travel").toHomeSlot()'
  local env = turtleEnv(T)
  local co = coroutine.create(function() env.shell.run("fly") end)
  scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
  runUntil(function() return coroutine.status(co) == "dead" end, 20000)
  check(T.x == tx and T.y == oy - 3 and T.z == tz, ("reached the home pocket (%d,%d,%d)"):format(T.x - ox, T.y - oy, T.z - oz))
  check(W.get(tx, oy - 1, tz) == "computercraft:cable" and W.get(tx - 1, oy - 1, tz) == "minecraft:dirt", "never dug")
end

-- a base in a cave (the live Nether base): rock over the build spot, a wall
-- of barrels with one gap, a cable; home (1,1,-2) facing west, its chest
-- behind it. `T` fitted with `left`/`right`, `cfg` its install. Returns T and
-- how many blocks changed (it never digs).
local function caveTrip(id, ox, oy, oz, left, right, cfg)
  for x = ox - 9, ox + 9 do for z = oz - 9, oz + 9 do
    W.set(x, oy - 1, z, "minecraft:netherrack")  -- floor
    W.set(x, oy + 2, z, "minecraft:netherrack")  -- the cave's roof
    W.set(x, oy + 3, z, "minecraft:bedrock")
  end end
  for z = oz - 4, oz + 4 do if z ~= oz - 3 then W.set(ox + 1, oy, z, "minecraft:barrel") end end
  W.set(ox + 1, oy + 1, oz, "computercraft:cable")
  W.set(ox + 2, oy + 1, oz - 2, "minecraft:chest")
  local T = newTurtleEntity(id, ox, oy, oz, 0)
  T.fuel = 500
  T.left, T.right = left, right
  for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
  T.files["agent.cfg"] = ser(cfg)
  T.files["fly.lua"] = 'require("travel").toHomeSlot()'
  local before = {}
  for x = ox - 9, ox + 9 do for y = oy - 1, oy + 3 do for z = oz - 9, oz + 9 do
    before[x .. "," .. y .. "," .. z] = W.get(x, y, z)
  end end end
  local env = turtleEnv(T)
  local co = coroutine.create(function() env.shell.run("fly") end)
  scheduler.cos[#scheduler.cos + 1] = { T = T, co = co }
  runUntil(function() return coroutine.status(co) == "dead" end, 40000)
  local dug = 0
  for k, v in pairs(before) do
    local x, y, z = k:match("^(-?%d+),(-?%d+),(-?%d+)$")
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    local moved = (x == T.x and y == T.y and z == T.z) or (x == ox and y == oy and z == oz) -- (the turtle itself)
    if W.get(x, y, z) ~= v and not moved then dug = dug + 1 end
  end
  return T, dug
end

print("scenario: a base in a cave (live: the Nether base under its roof): rock 2 above the build")
print("          spot, no sky to fly over; the new miner scans, plans through the open cells")
print("          and gets to its home slot (1,1,-2), never digging (it crashed 3 up)")
do
  local ox, oy, oz = 700, 10, 700
  local T, dug = caveTrip(96, ox, oy, oz, "advancedperipherals:geo_scanner", "minecraft:diamond_pickaxe",
    { role = "miner", base = 0, needsHome = true, slot = { x = 1, y = 1, z = -2, facing = "west" }, homeY = 10 })
  check(T.x == ox + 1 and T.y == oy + 1 and T.z == oz - 2,
    ("reached its home slot under the roof (%d,%d,%d): %s"):format(T.x - ox, T.y - oy, T.z - oz, tostring(T.files["crash.log"])))
  check(dug == 0, "never dug: " .. dug .. " blocks changed")
  check(T.h == 3, "facing west: " .. tostring(T.h))
end

print("scenario: the same cave, a turtle with no scanner (a GPS host: compass, modem): it learns")
print("          the walls by bumping into them, plans again, and gets there; never digs")
do
  local ox, oy, oz = 760, 10, 760
  local T, dug = caveTrip(97, ox, oy, oz, "minecraft:compass", "computercraft:wireless_modem_normal",
    { role = "miner", base = 0, needsHome = true, slot = { x = 1, y = 1, z = -2, facing = "west" }, homeY = 10 })
  check(T.x == ox + 1 and T.y == oy + 1 and T.z == oz - 2,
    ("no scanner: reached it too (%d,%d,%d): %s"):format(T.x - ox, T.y - oy, T.z - oz, tostring(T.files["crash.log"])))
  check(dug == 0, "never dug: " .. dug .. " blocks changed")
end

print("scenario: a GPS host whose point is solid rock (the cave's wall): it hosts right beside it,")
print("          at where it IS (GPS must know a host's real position)")
do
  local ox, oy, oz = 820, 10, 820
  -- its point: 4 west, 1 up: in the rock wall at x-4 (the room is 3 wide there)
  local T = nil
  W.set(ox - 4, oy + 1, oz, "minecraft:netherrack")
  for y = oy, oy + 1 do for z = oz - 9, oz + 9 do W.set(ox - 4, y, z, "minecraft:netherrack") end end
  local dug
  T, dug = caveTrip(98, ox, oy, oz, "minecraft:compass", "computercraft:wireless_modem_normal",
    { role = "gps", base = 0, needsHome = true, slot = { x = -4, y = 1, z = 0, facing = "north" }, homeY = 10,
      host = { x = 96, y = 21, z = 100 } }) -- (its point in the home frame: build spot 100,20,100)
  local cfg = load("return " .. T.files["agent.cfg"])()
  local hx, hy, hz = 100 + (T.x - ox), 20 + (T.y - oy), 100 + (T.z - oz)
  check(not (T.x == ox - 4 and T.y == oy + 1) and cfg.host and cfg.host.x == hx and cfg.host.y == hy and cfg.host.z == hz,
    ("hosts where it is: %s at %d,%d,%d (frame %d,%d,%d)"):format(textutils.serialize(cfg.host), T.x - ox, T.y - oy, T.z - oz, hx, hy, hz))
  check(math.abs(T.x - (ox - 4)) + math.abs(T.y - (oy + 1)) + math.abs(T.z - oz) <= 2, "right beside its point")
  check(dug == 0, "never dug")
end

print("scenario: GPS for a Nether base at Y 119: the four points go under the bedrock roof (Y 123),")
print("          together, still at different heights (live: they were at 139 and 145)")
do
  local keepHomes, keepDim, keepY, keepWanted, keepFleet = F.homes, F.dim, F.cfg.build.y, F.gpsWanted, F.cfg.fleet.gps
  F.homes, F.dim, F.cfg.build.y = {}, "minecraft:the_nether", 119
  factory.wantGps(F)
  local b = F.buildSpot or { x = 0, y = 0, z = 0 }
  local ys = {}
  for _, h in ipairs(F.homes) do if h.role == "gps" then ys[#ys + 1] = 119 + (h.y - b.y) end end
  table.sort(ys)
  check(#ys == 4 and ys[4] <= 122 and ys[4] - ys[1] == 6, "under the roof, 6 apart: " .. table.concat(ys, ","))
  F.homes, F.dim = {}, "minecraft:overworld"
  F.cfg.build.y = 70
  factory.wantGps(F)
  local high = math.huge
  for _, h in ipairs(F.homes) do if h.role == "gps" then high = math.min(high, h.y - b.y) end end
  check(high == 20, "the overworld: high above the base as before (+" .. tostring(high) .. ")")
  F.homes, F.dim, F.cfg.build.y, F.gpsWanted, F.cfg.fleet.gps = keepHomes, keepDim, keepY, keepWanted, keepFleet
end

print("scenario: a surveyor with no fuel and nothing to burn says so and waits")
do
  W.set(60, 0, 60, "computercraft:computer_advanced")
  local T = newTurtleEntity(61, 60, 1, 60, 0)
  T.fuel = 0
  for _, name in ipairs(manifest.turtle) do T.files[name] = repoFile(name) end
  T.files["agent.cfg"] = ser({ role = "surveyor", base = 0 })
  T.inv[1] = { name = "minecraft:cobblestone", count = 8 }
  T.inv[2] = { name = "minecraft:compass", count = 1 }
  bootTurtle(T)
  runUntil(function() return false end, 2000)
  check(T.x == 60 and T.y == 1 and T.z == 60, "did not move")
  check(not (T.files["surveyor.state"] or ""):find("done"), "not marked done: it carries on after it gets fuel")
end

print("scenario: every mining preset is a level a miner can work at (live: emerald at Y 236)")
do
  local Cf = baseEnv.require("oreconf")
  local bad = {}
  for _, p in ipairs(Cf.PRESETS) do
    -- above the bedrock floor; below a base (miners only work below home)
    if p.y < -58 or p.y > 64 then bad[#bad + 1] = p.name .. " Y " .. p.y end
  end
  check(#bad == 0, "presets between Y -58 and 64: " .. table.concat(bad, ", "))
end

print("scenario: a turtle's picked accessories survive its status messages (the record is rebuilt each time)")
do
  F.turtles[310] = { id = 310, role = "miner", state = "idle", label = "m-310" }
  F.selected = 310
  factory.toggleAccessory(F, "MODEM")
  F.selected = nil
  factory.handle(F, 310, { type = "status", state = "idle", role = "miner", label = "m-310", fuel = 10 })
  check(factory.hasAccessory(F, 310, "MODEM"), "MODEM still picked after it talked")
  F.turtles[310] = nil
end

print("scenario: what a structure is, from what turtles can see: telltale blocks, a decisive block, loot tables")
do
  local oremap = baseEnv.require("oremap")
  local keepMap, keepIns = F.map, F.inspected
  F.map, F.findsCache, F.inspected = oremap.new(), nil, nil
  local blocks = {}
  local function add(x, y, z, name) blocks[#blocks + 1] = { x = x, y = y, z = z, name = name } end
  -- A: stone bricks and a portal frame beside them: a stronghold, sure
  for i = 1, 30 do add(i % 10, -30, math.floor(i / 10), "minecraft:stone_bricks") end
  add(5, -31, 6, "minecraft:end_portal_frame")
  -- B: mossy cobblestone round a spawner: a dungeon (a guess)
  for i = 1, 6 do add(200 + i, -20, 0, "minecraft:mossy_cobblestone") end
  add(203, -19, 1, "minecraft:spawner")
  -- C: tuff bricks and a vault: trial chambers, sure
  for i = 1, 5 do add(0, -40, 300 + i, "minecraft:tuff_bricks") end
  add(1, -40, 302, "minecraft:vault")
  -- D: stone bricks and a chest whose loot table says stronghold (read by an inspection)
  for i = 1, 30 do add(-300 + i % 10, -25, math.floor(i / 10), "minecraft:stone_bricks") end
  add(-296, -24, 1, "lootr:lootr_chest")
  -- E: mossy cobblestone, no spawner anywhere near: nothing it fits (no row)
  for i = 1, 6 do add(500 + i, -20, 500, "minecraft:mossy_cobblestone") end
  oremap.scan(F.map, { x = 0, y = -20, z = 0 }, 1000, blocks)
  F.inspected = { ["-296,-24,1"] = { name = "lootr:lootr_chest", loot = "betterstrongholds:chests/library", opened = false } }
  F.inspectedRev = (F.inspectedRev or 0) + 1
  local at = {}
  for _, f in ipairs(factory.finds(F)) do if f.kind == "structure" then at[#at + 1] = f.label .. "@" .. f.x end end
  table.sort(at)
  local got = table.concat(at, " ")
  check(got:find("stronghold@5") ~= nil, "bricks + a portal frame: a stronghold (sure: no ?): " .. got)
  check(got:find("dungeon%?@20") ~= nil, "mossy cobblestone round a spawner: a dungeon? (a guess): " .. got)
  check(got:find("trial chambers@0") ~= nil, "tuff bricks + a vault: trial chambers: " .. got)
  check(got:find("stronghold@%-29") ~= nil, "bricks + a chest with stronghold loot: a stronghold: " .. got)
  check(not got:find("@50"), "mossy cobblestone alone (no spawner): not a dungeon, no row: " .. got)
  -- the classifier itself, in order: a decisive block beats more telltale blocks of another
  check(factory.classifyStructure({ ["minecraft:stone_bricks"] = 100, ["minecraft:vault"] = 1 }, {}) == "trial chambers",
    "a vault settles it, however many bricks")
  local n, sure = factory.classifyStructure({ ["minecraft:rail"] = 12, ["minecraft:cobweb"] = 3 }, {})
  check(n == "mineshaft" and sure == false, "rails and cobwebs: a mineshaft, a guess")
  check(factory.classifyStructure({ ["minecraft:red_bed"] = 1, ["minecraft:campfire"] = 2 }, {}) == "campsite", "beds + a campfire: a campsite")
  check(factory.classifyStructure({ ["minecraft:dirt"] = 50 }, {}) == nil, "nothing telltale: nothing")
  check(factory.classifyStructure({ ["lootr:suspicious_gravel"] = 2 }, { ["minecraft:archaeology/trail_ruins_rare"] = 1 })
        == "trail ruins", "a suspicious gravel's loot table: trail ruins")
  check(factory.classifyStructure({ ["minecraft:polished_basalt"] = 9, ["allthemodium:suspicious_clay"] = 1 }, {}) == "ancient city",
    "suspicious clay: only in ancient cities (allthemodium's processor list)")
  check(factory.classifyStructure({ ["minecraft:nether_bricks"] = 30, ["minecraft:nether_brick_fence"] = 4 }, {}) == "nether fortress",
    "nether bricks and fences: a nether fortress (a guess)")
  check(factory.classifyStructure({ ["minecraft:blackstone"] = 10, ["minecraft:gilded_blackstone"] = 1 }, {}) == "bastion",
    "gilded blackstone: a bastion")
  F.map, F.inspected, F.findsCache = keepMap, keepIns, nil
end

print("scenario: the floor, asked of the world: scout levels from the highest bedrock a miner found")
do
  local keep, keepY, keepDim, keepAnchor, keepSel = F.floorY, F.cfg.build.y, F.dim, F.anchor, F.sel.scoutY
  F.floorY, F.dim, F.anchor, F.sel.scoutY = nil, nil, nil, nil
  F.cfg.build.y = 70
  check(table.concat(factory.scoutLevels(F), " ") == "-51 -35 -19 -3 13 29 45", "no floor known: the overworld's levels")
  -- up to 16 below the base: a base at Y 119 (the live Nether base)
  F.cfg.build.y = 119
  F.floorY = 4 -- (the Nether's, measured)
  check(table.concat(factory.scoutLevels(F), " ") == "13 29 45 61 77 93", "the Nether's floor, up to under the base: 13 .. 93")
  -- (live) no miner has been down yet: the Nether base showed the overworld's
  -- -51 .. 45; its dimension is known from a command said at it
  F.floorY = nil
  check(factory.scoutLevels(F)[1] == -51, "dimension unknown: still the overworld's guess")
  factory.chatCommand(F, "alex", "$homes", { x = 0, y = 119, z = 0, dim = "minecraft:the_nether" }, true)
  check(F.dim == "minecraft:the_nether" and table.concat(factory.scoutLevels(F), " ") == "13 29 45 61 77 93",
    "said at the base, in the Nether: its floor's levels: " .. table.concat(factory.scoutLevels(F), " "))
  factory.chatCommand(F, "alex", "$homes", { x = 0, y = 70, z = 0, dim = "minecraft:overworld" }, false)
  check(F.dim == "minecraft:the_nether", "said at another base: its dimension isn't this one's")
  check(factory.scoutYOf(F) == 13, "SCOUT starts at one of its levels (13), not the overworld's -24: " .. factory.scoutYOf(F))
  factory.scoutY(F, -16)
  check(factory.scoutYOf(F) == 13, "and never goes below them")
  F.floorY, F.cfg.build.y, F.dim, F.anchor, F.sel.scoutY = keep, keepY, keepDim, keepAnchor, keepSel
end

print("scenario: INSPECT UNKNOWN: any miner reads spawners and chests with a block reader the job brings")
print("          (from storage, else crafted first); FINDS shows what it read")
do
  local oremap = baseEnv.require("oremap")
  local keepMap, keepAnchor, keepQueue = F.map, F.anchor, F.queue
  F.map, F.findsCache, F.inspected, F.queue = oremap.new(), nil, nil, {}
  F.anchor = { wx = 100, wy = 70, wz = -200 }
  oremap.scan(F.map, { x = 0, y = -20, z = 0 }, 200, {
    { x = 10, y = -20, z = 10, name = "minecraft:spawner" },
    { x = 14, y = -21, z = 12, name = "lootr:lootr_chest" },
    { x = 90, y = -20, z = 90, name = "apotheosis:boss_spawner" },
    { x = -30, y = -40, z = 5, name = "minecraft:budding_amethyst" }, -- (nothing to read)
  })
  table.insert(F.homes, { id = 7001, x = 2, y = 0, z = 0, facing = "north", role = "miner", source = "cfg", owner = 300 })
  table.insert(F.homes, { id = 7002, x = 4, y = 0, z = 0, facing = "north", role = "miner", source = "cfg", owner = 301 })
  F.turtles[300] = { id = 300, role = "miner", state = "idle", label = "m-300" }
  F.turtles[301] = { id = 301, role = "miner", state = "idle", label = "m-301" }
  local READER = "advancedperipherals:block_reader"
  F.toolWants = nil
  F.deps.storage.forget()
  local job = factory.inspectUnknown(F)
  check(job and #job.inspect == 3 and job.inspect[1].name == "minecraft:spawner" and job.inspect[3].name == "apotheosis:boss_spawner",
    "queued: the 3 readable blocks, nearest first (not the geode), no READER picked anywhere")
  check(job.tools and job.tools[1] == READER, "the job brings a block reader")
  check(F.toolWants and F.toolWants[READER] and F.note:find("crafting"), "none in storage: one is crafted first: " .. F.note)
  -- (live: "Nothing left to inspect" while all were in a job no miner could take)
  check(factory.inspectUnknown(F) == nil and F.note:find("Already queued: #%d+ inspect 3 blocks") and F.note:find("no block reader"),
    "asked again: they're in a queued job, and why it waits: " .. F.note)
  local r1 = factory.handle(F, 301, { type = "status", state = "idle", role = "miner", label = "m-301", fuel = 9000 })
  check(r1.type ~= "job", "no block reader anywhere yet: no miner takes it")
  -- the reader is made (or put in storage): the next idle miner takes the job
  W.inv["minecraft:barrel_1"].insert(READER, 1)
  F.deps.storage.forget()
  local states = {}
  for id, t in pairs(F.turtles) do states[id] = t.state; t.state = "assigned" end
  local _, why = factory.inspectWaiting(F)
  check(why and why:find("no free miner"), "a reader, every miner out (live: all on AUTO MINE): " .. tostring(why))
  for id, st in pairs(states) do F.turtles[id].state = st end
  local r0 = factory.handle(F, 300, { type = "status", state = "idle", role = "miner", label = "m-300", fuel = 9000 })
  check(r0.type == "job" and r0.job.tools and r0.job.tools[1] == READER, "a reader in storage: the job goes out, with its tool list")
  -- a miner that couldn't get it after all hands it back: the front of the queue
  F.toolWants = nil
  factory.handle(F, 300, { type = "status", state = "no tool", role = "miner", label = "m-300", job = r0.job, need = { READER } })
  check(F.queue[1] == r0.job and F.turtles[300].job == nil, "handed back ('no tool'): first in the queue again")
  check(not (F.toolWants or {})[READER], "one is in storage: no other crafted for it (live: 3 crafted, one per hand-back)")
  r0 = factory.handle(F, 300, { type = "status", state = "idle", role = "miner", label = "m-300", fuel = 9000 })
  check(r0.type == "job" and r0.inspect and r0.inspect[1].x == 8 and r0.inspect[1].y == -20 and r0.inspect[1].z == 10,
    "the miner with one takes it, blocks in its own frame (from its home 2,0,0)")
  check(factory.jobText(r0.job) == "inspect 3 blocks", "job text: " .. factory.jobText(r0.job))
  -- it comes back with what it read (its frame)
  factory.handle(F, 300, { type = "status", state = "done", role = "miner", label = "m-300", job = r0.job, mined = 0,
    inspected = {
      { x = 8, y = -20, z = 10, name = "minecraft:spawner", mob = "minecraft:zombie" },
      { x = 12, y = -21, z = 12, name = "lootr:lootr_chest", loot = "minecraft:chests/simple_dungeon", opened = false },
      { x = 88, y = -20, z = 90, name = "apotheosis:boss_spawner", boss = "random" } } })
  check(F.inspected["10,-20,10"] and F.inspected["10,-20,10"].mob == "minecraft:zombie", "stored in the base's frame")
  local byKind = {}
  for _, f in ipairs(factory.finds(F)) do byKind[f.kind] = byKind[f.kind] or f end
  local sp = byKind.spawner
  check(sp and sp.detail and sp.detail:find("zombie") and sp.detail:find("simple dungeon"),
    "FINDS: the spawner's mob, and the structure from the chest beside it: " .. tostring(sp and sp.detail))
  check(byKind.loot and byKind.loot.detail:find("1 never opened"), "the chest: never opened (by anyone): " .. tostring(byKind.loot and byKind.loot.detail))
  check(factory.findWaypoint(F, sp):find('name:"spawner zombie 1"'), "the waypoint names the mob: " .. factory.findWaypoint(F, sp))
  local unknown = 0
  for _, f in ipairs(factory.finds(F)) do unknown = unknown + (f.unknown or 0) end
  check(unknown == 0, "nothing unknown left: " .. unknown)
  check(F.turtles[300].job == nil, "(done: idle means idle)")
  for _, id in ipairs({ 300, 301 }) do F.turtles[id] = nil end
  for q, st in pairs(W.inv["minecraft:barrel_1"].slots) do if st.name == READER then W.inv["minecraft:barrel_1"].slots[q] = nil end end
  F.deps.storage.forget()
  F.toolWants = nil
  for i = #F.homes, 1, -1 do if F.homes[i].id == 7001 or F.homes[i].id == 7002 then table.remove(F.homes, i) end end
  F.map, F.anchor, F.queue, F.findsCache, F.inspected = keepMap, keepAnchor, keepQueue, nil, nil
end

print("scenario: ORES tab: every ore the scans found, by kind, most first; MINE queues a job for them")
do
  local oremap = baseEnv.require("oremap")
  local keepMap = F.map
  F.map = oremap.new()
  -- the map is in the base's frame (relative to the build spot); world Y is
  -- the build spot's Y plus that (live: a job went to Y -139 below bedrock)
  local keepBuildY, keepSpot, keepFloor = F.cfg.build.y, F.buildSpot, F.floorY
  F.cfg.build.y, F.buildSpot = 70, { x = 0, y = 0, z = 0 }
  F.floorY = nil -- (the overworld's levels: the whole-factory run found its own shallow sim floor)
  F.oreSummaryCache = nil
  -- what miners reported: iron as two block kinds, gold, one amethyst (not an ore)
  local ores = {}
  for i = 1, 5 do ores[#ores + 1] = { x = i, y = -20 - i, z = 3, name = "minecraft:iron_ore", ore = true } end
  for i = 1, 4 do ores[#ores + 1] = { x = i, y = -40 - i, z = 5, name = "minecraft:deepslate_iron_ore", ore = true } end
  for i = 1, 2 do ores[#ores + 1] = { x = i, y = -50, z = 7, name = "minecraft:gold_ore", ore = true, kind = "gold" } end
  ores[#ores + 1] = { x = 9, y = -30, z = 9, name = "minecraft:amethyst_block" }
  oremap.scan(F.map, { x = 4, y = -30, z = 5 }, 30, ores)
  -- two iron already held by a running job
  F.map.held[oremap.key(1, -21, 3)] = 99
  F.map.held[oremap.key(2, -22, 3)] = 99
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local UI = { F = F, buttons = {}, stock = {}, tab = "ORES" }
  local screen = {}
  local mon = { getSize = function() return 57, 30 end, clear = function() end,
                setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                setBackgroundColor = function() end,
                write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
  local ok, err = pcall(UIlib.draw, UI, mon)
  local text = ""
  for i = 1, 30 do text = text .. (screen[i] or "") .. "\n" end
  if os.getenv("DUMP") then print(text) end
  check(ok, "ORES tab draws (" .. tostring(err) .. ")")
  check(text:find("iron%s+9%s+2") ~= nil, "iron: 9 known (both block kinds), 2 in a job")
  check(text:find("in job") ~= nil and not text:find("held"), "the column says 'in job'")
  check(text:find("gold%s+2%s+%-") ~= nil, "gold: 2 known")
  check(not text:find("amethyst"), "only ores listed")
  local ironRow = text:find("iron") and text:find("gold") and text:find("iron") < text:find("gold")
  check(ironRow, "most first")
  local mine
  for _, b in ipairs(UI.buttons) do if b.label == "mine iron" then mine = b end end
  check(mine ~= nil and mine.x1 == 1 and mine.x2 == 57 and text:find("tap a row"),
    "the whole iron row is a button (tap to mine its 7 free)")
  local hit = UIlib.touch(UI, 30, mine and mine.y or 0)
  check(hit == "mine iron", "a tap anywhere on the row hits it: " .. tostring(hit))
  local before = #F.queue
  if mine then mine.action() end
  local job = F.queue[#F.queue]
  check(#F.queue == before + 1 and job.only == "iron" and job.quantity == 7 and job.y <= 70 - 21 and job.y >= 70 - 44,
    ("queued: only iron, 7, at the WORLD Y where they are (70 + frame y): %s"):format(tostring(F.note)))
  check(text:find("26%.%.%s*49") ~= nil, "the Y range shown is world Y (70-44 .. 70-21)")
  if #F.queue > before then table.remove(F.queue) end
  -- AUTO MINE: AUTO SCOUT that digs: one job waiting, all ores, the next
  -- lanes not covered; lanes already scouted are skipped
  -- area 1 scouted at every level, nothing mined anywhere yet (live): AUTO
  -- MINE still starts in area 1 (its ores are still in the ground)
  F.mineAuto, F.scoutAuto, F.minedLanes = nil, nil, nil
  F.scouted = {}
  for _, y in ipairs(factory.scoutLevels(F)) do F.scouted[y .. "|0"] = { [0] = true, [1] = true, [2] = true, [3] = true } end
  factory.toggleAutoMine(F)
  local qa = #F.queue
  factory.tick(F)
  local fj = F.queue[#F.queue]
  check(#F.queue == qa + 1 and fj.auto == "mine" and fj.sector == 0 and fj.along == 0,
    "area 1 only scouted, nothing mined yet: AUTO MINE starts in area 1: " .. factory.jobText(fj))
  table.remove(F.queue)
  factory.toggleAutoMine(F)
  F.mineAuto, F.scoutAuto, F.scouted = nil, nil, nil
  local amBtn
  for _, b in ipairs(UI.buttons) do if b.label:find("^AUTO MINE") then amBtn = b end end
  check(amBtn ~= nil, "an AUTO MINE button")
  if amBtn then amBtn.action() end
  local q0 = #F.queue
  factory.tick(F); factory.tick(F)
  local mj = F.queue[#F.queue]
  check(#F.queue == q0 + 1 and mj.auto == "mine" and not mj.scout and not mj.only and not mj.quantity
        and mj.y == -51 and mj.sector == 0 and mj.along == 0 and mj.lanes == 4,
    ("AUTO MINE: one job, all ores, area 1 at Y -51, scan and dig: %s"):format(factory.jobText(mj)))
  -- done (all 4 lanes): the next level; a level only SCOUTED is mined too
  -- (its ores are still in the ground): area 1 first
  table.remove(F.queue)
  factory.scoutDone(F, mj, 4)
  F.scouted["-35|0"] = { [0] = true, [1] = true, [2] = true, [3] = true }
  factory.tick(F)
  local mj2 = F.queue[#F.queue]
  check(mj2 and mj2.auto == "mine" and mj2.y == -35 and mj2.sector == 0,
    "then Y -35 of area 1 (scouted, not mined: its ores are still there): " .. tostring(mj2 and mj2.y))
  -- and AUTO SCOUT skips what was mined (it was scanned)
  local sbefore = #F.queue
  F.scoutAuto = { on = true }
  factory.tick(F)
  local sj2 = F.queue[#F.queue]
  check(#F.queue == sbefore + 1 and sj2.scout and not (sj2.y == -51 and sj2.sector == 0) and not (sj2.y == -35 and sj2.sector == 0),
    ("AUTO SCOUT skips lanes already mined or scouted: %s"):format(factory.jobText(sj2)))
  table.remove(F.queue)
  F.scoutAuto = nil
  check(factory.scoutCell(F, 0, -51) == "#" and factory.scoutCell(F, 0, -35) == "~" and factory.scoutCell(F, 0, 45) == ".",
    "coverage map: -51 mined (#), -35 being mined (~), 45 nothing (.)")
  table.remove(F.queue)
  factory.toggleAutoMine(F)
  factory.tick(F)
  local anyAuto = false
  for _, j in ipairs(F.queue) do if j.auto == "mine" then anyAuto = true end end
  check(not anyAuto, "AUTO MINE off: nothing queued")
  F.mineAuto, F.scouted, F.minedLanes = nil, nil, nil
  -- AUTO SHARE: the autos take a share of the free miners (idle, or on an
  -- auto job), split between the ones on. 10 free at 50%: AUTO MINE alone
  -- sends 5; with AUTO SCOUT too, ceil(2.5) = 3 each. A miner takes the job
  -- waiting (as the dispatcher does) until the queue stays empty.
  do
    local keepTurtles, keepQueue, keepShare = F.turtles, F.queue, F.autoShare
    F.turtles, F.queue, F.scouted, F.minedLanes = {}, {}, nil, nil
    for i = 1, 10 do F.turtles[900 + i] = { id = 900 + i, role = "miner", state = "idle" } end
    -- (one more on a job of its own: not free, not counted)
    F.turtles[950] = { id = 950, role = "miner", state = "mining", job = { id = 1, only = "iron" } }
    local function run()
      for _ = 1, 30 do
        factory.tick(F)
        local j = table.remove(F.queue, 1)
        if not j then break end
        for _, t in pairs(F.turtles) do
          if t.state == "idle" then t.state, t.job = "mining", j; break end
        end
      end
      local n = { scout = 0, mine = 0 }
      for _, t in pairs(F.turtles) do if t.job and t.job.auto then n[t.job.auto] = n[t.job.auto] + 1 end end
      return n
    end
    F.mineAuto, F.scoutAuto, F.autoShare = { on = true }, nil, 50
    local n = run()
    check(n.mine == 5 and n.scout == 0, ("AUTO MINE at 50%% of 10 free: 5 sent: %d"):format(n.mine))
    F.scoutAuto = { on = true }
    n = run()
    local stopping = 0
    for _ in pairs(F.stopFor) do stopping = stopping + 1 end
    check(n.mine == 5 and n.scout == 3 and stopping == 2,
      ("+ AUTO SCOUT: 3 each (2.5 up); mine is 2 over: its 2 newest stop at their next stop home: %d mine, %d scout, %d stopping"):format(n.mine, n.scout, stopping))
    -- the miners come home: mine is over its share now, so it sends none
    for _, t in pairs(F.turtles) do if t.job and t.job.auto == "mine" then t.state, t.job = "idle", nil end end
    n = run()
    check(n.mine == 3 and n.scout == 3, ("back home, again: 3 and 3: %d mine, %d scout"):format(n.mine, n.scout))
    F.autoShare = 0
    for _, t in pairs(F.turtles) do if t.job and t.job.auto then t.state, t.job = "idle", nil end end
    n = run()
    check(n.mine == 0 and n.scout == 0, "0%: the autos send nobody")
    -- (live) lowered while AUTO MINE is on: the waiting auto job is dropped,
    -- the newest miners out are told to stop at their next stop home
    F.stopFor, F.scoutAuto, F.autoShare = {}, nil, 100
    n = run()
    check(n.mine == 10, "100%, AUTO MINE alone: all 10 out: " .. n.mine)
    F.queue[#F.queue + 1] = { id = 9990, auto = "mine", y = 13, lanes = 4, length = 64, sector = 0, along = 0, area = 0 }
    F.autoShare = 50
    factory.tick(F)
    local stops, waitingAuto, newest = 0, 0, true
    for id in pairs(F.stopFor) do stops = stops + 1 end
    for _, j in ipairs(F.queue) do if j.auto == "mine" then waitingAuto = waitingAuto + 1 end end
    local maxKept, minStopped = 0, math.huge
    for id, t in pairs(F.turtles) do
      if t.job and t.job.auto == "mine" then
        if F.stopFor[id] then minStopped = math.min(minStopped, t.job.id or 0) else maxKept = math.max(maxKept, t.job.id or 0) end
      end
    end
    check(stops == 5 and waitingAuto == 0 and minStopped > maxKept,
      ("lowered to 50%%: the waiting job dropped, the 5 newest told to stop (%d stopping, %d waiting)"):format(stops, waitingAuto))
    -- AUTO MINE off: its waiting job goes; the ones out finish theirs
    F.stopFor = {}
    F.queue[#F.queue + 1] = { id = 9991, auto = "mine", y = 13, lanes = 4, length = 64, sector = 0, along = 0, area = 0 }
    F.mineAuto.on = false
    factory.tick(F)
    local left = 0
    for _, j in ipairs(F.queue) do if j.auto == "mine" then left = left + 1 end end
    check(left == 0 and next(F.stopFor) == nil, "AUTO MINE off: the waiting job dropped, nobody stopped")
    F.mineAuto.on = true
    for _, t in pairs(F.turtles) do t.state, t.job = "idle", nil end
    -- the share buttons on the ORES tab
    F.autoShare = 50
    UI.buttons = {}
    screen = {}
    pcall(UIlib.draw, UI, mon)
    local plus
    for _, b in ipairs(UI.buttons) do if b.label == "+10" then plus = b end end
    if plus then plus.action() end
    local shown = ""
    for i = 1, 30 do shown = shown .. (screen[i] or "") .. "\n" end
    check(plus and F.autoShare == 60 and shown:find("Auto share%s+50%%") ~= nil, "AUTO SHARE shown, +10 makes it 60%")
    F.turtles, F.queue, F.autoShare = keepTurtles, keepQueue, keepShare
    F.mineAuto, F.scoutAuto, F.scouted, F.minedLanes = nil, nil, nil, nil
  end
  -- SCOUT: a scan-only job at the chosen level, 16 apart
  local scoutBtn, down
  for _, b in ipairs(UI.buttons) do
    if b.label:find("^SCOUT %d") then scoutBtn = b end
    if b.label == "-16" then down = b end
  end
  check(scoutBtn and down, "SCOUT and its level buttons are there")
  if down then down.action() end
  if scoutBtn then scoutBtn.action() end
  local sj = F.queue[#F.queue]
  check(sj and sj.scout == true and sj.y == -40 and sj.lanes == 4 and sj.length == 64 and not sj.only,
    "SCOUT queued a scan-only job at Y -40 (4 lanes of 64): " .. tostring(F.note))
  if sj and sj.scout then table.remove(F.queue) end
  -- SCOUT ALL Y: one area at every level; the next press, the next area
  F.scoutAuto, F.scouted = nil, nil
  local qn = #F.queue
  factory.scoutAllLevels(F)
  local levels, area0 = {}, true
  for i = qn + 1, #F.queue do
    local j = F.queue[i]
    levels[#levels + 1] = j.y
    if not (j.scout and j.sector == 0 and j.along == 0 and j.lanes == 4 and j.length == 64) then area0 = false end
  end
  check(#levels == 7 and levels[1] == -51 and levels[7] == 45 and area0,
    "SCOUT ALL Y: area 1 at 7 levels, Y -51 .. 45: " .. table.concat(levels, ","))
  factory.scoutAllLevels(F) -- (area 1 is under way: the next one)
  local nj = F.queue[qn + 8]
  check(nj and nj.sector == 4 and nj.along == 0, "the next press: the area beside it (sector 4)")
  for _ = qn + 1, #F.queue do table.remove(F.queue) end
  -- AUTO: one scout job waiting at a time, level after level, then the next
  -- area; each taken and reported done (all 4 lanes)
  F.scoutAuto, F.scouted = nil, nil
  factory.toggleAutoScout(F)
  local seen = {}
  for _ = 1, 9 do
    factory.tick(F)
    factory.tick(F) -- (a second tick adds nothing while one waits)
    local waiting = {}
    for i, j in ipairs(F.queue) do if j.scout then waiting[#waiting + 1] = i end end
    if #waiting ~= 1 then seen.bad = true end
    local j = table.remove(F.queue, waiting[1])
    if j then factory.scoutDone(F, j, j.lanes) end
    seen[#seen + 1] = (j and j.y or "?") .. "/" .. (j and j.sector or "?") .. "/" .. (j and j.along or "?")
  end
  check(not seen.bad, "always exactly one scout job waiting")
  check(seen[1] == "-51/0/0" and seen[7] == "45/0/0" and seen[8] == "-51/4/0" and seen[9] == "-35/4/0",
    "AUTO: every level of area 1, then area 2 beside it: " .. table.concat(seen, " "))
  factory.toggleAutoScout(F)
  factory.tick(F)
  local any = false
  for _, j in ipairs(F.queue) do if j.scout then any = true end end
  check(not any, "AUTO off: nothing more queued")
  -- a job cut short (2 of its 4 lanes): the next one is for the other 2 only
  F.scoutAuto, F.scouted, F.minedLanes = nil, nil, nil
  F.queue = {}
  factory.toggleAutoScout(F)
  factory.tick(F)
  local first = table.remove(F.queue)
  factory.scoutDone(F, first, 2)
  factory.tick(F)
  local rest = F.queue[#F.queue]
  check(rest and rest.scout and rest.y == first.y and rest.sector == 2 and rest.lanes == 2,
    ("lanes 1-2 scouted: the next job is lanes 3-4 only (sector %s, %s lanes)"):format(tostring(rest and rest.sector), tostring(rest and rest.lanes)))
  -- the coverage map: a row per level, # done, + partly, ~ under way
  local screen2 = {}
  local mon2 = { getSize = function() return 57, 40 end, clear = function() end,
                 setCursorPos = function(_, y) screen2.y = y end, setTextColor = function() end,
                 setBackgroundColor = function() end,
                 write = function(t) screen2[screen2.y] = (screen2[screen2.y] or "") .. t end }
  F.scouted["-35|0"] = { [0] = true, [1] = true, [2] = true, [3] = true }
  UIlib.draw({ F = F, buttons = {}, stock = {}, tab = "ORES" }, mon2)
  local t2 = ""
  for i = 1, 40 do t2 = t2 .. (screen2[i] or "") .. "\n" end
  if os.getenv("DUMP") then print(t2) end
  check(t2:find("Y %-35 s") and t2:find("Y %-51 ~") and t2:find("Y  45 %."),
    "coverage map: Y -35 area 1 scouted (s), Y -51 under way (~), Y 45 not yet (.)")
  factory.toggleAutoScout(F)
  F.queue, F.scoutAuto, F.scouted = {}, nil, nil
  F.cfg.build.y, F.buildSpot, F.floorY = keepBuildY, keepSpot, keepFloor
  F.map = keepMap
  F.oreSummaryCache = nil
end

print("scenario: FINDS: spawners, loot, geodes, structures the scouts saw; a tap puts a JourneyMap waypoint in chat")
do
  local oremap = baseEnv.require("oremap")
  local keepMap, keepAnchor = F.map, F.anchor
  F.map, F.findsCache = oremap.new(), nil
  F.anchor = { wx = 100, wy = 70, wz = -200 } -- (world position of the frame's 0,0,0: $build)
  local blocks = {
    { x = 10, y = -20, z = 10, name = "minecraft:spawner" },
    { x = 12, y = -20, z = 11, name = "minecraft:spawner" },          -- (the same dungeon)
    { x = 90, y = -20, z = 90, name = "apotheosis:boss_spawner" },    -- (another, further)
    { x = 14, y = -21, z = 12, name = "lootr:lootr_chest" },
    { x = -30, y = -40, z = 5, name = "minecraft:budding_amethyst" },
    { x = -30, y = -40, z = 6, name = "minecraft:budding_amethyst" },
    { x = -120, y = -50, z = 5, name = "ae2:flawless_budding_quartz" }, -- (another mod's geode)
    { x = 400, y = 30, z = 0, name = "allthemodium:suspicious_clay" },    -- (archaeology: brush it)
    { x = 3, y = -2, z = 1, name = "minecraft:chest" },               -- (a plain chest: not loot)
    { x = 60, y = -30, z = -60, name = "minecraft:end_portal_frame" },
  }
  for i = 1, 30 do blocks[#blocks + 1] = { x = -50 + i % 6, y = -16, z = 20 + math.floor(i / 6), name = "minecraft:mossy_stone_bricks" } end
  for i = 1, 5 do blocks[#blocks + 1] = { x = 70 + i, y = 0, z = 70, name = "minecraft:stone_bricks" } end -- (too few: not a site)
  oremap.scan(F.map, { x = 0, y = -20, z = 0 }, 200, blocks)
  local list = factory.finds(F)
  local kinds = {}
  for _, f in ipairs(list) do kinds[#kinds + 1] = f.kind .. f.n end
  local geodes = {}
  for _, f in ipairs(list) do if f.kind == "geode" then geodes[#geodes + 1] = f.detail end end
  check(geodes[1] == "amethyst x2" and geodes[2] == "quartz", "geodes say their kind: " .. table.concat(geodes, " / "))
  local dig
  for _, f in ipairs(list) do if f.kind == "dig" then dig = f end end
  check(dig and dig.detail and dig.detail:find("allthemodium smithing template"),
    "suspicious clay: what it holds, without an inspection (fixed in the jar): " .. tostring(dig and dig.detail))
  check(dig and dig.label == "archaeology", "(an archaeology site)")
  check(table.concat(kinds, " ") == "portal1 spawner2 spawner1 loot1 geode2 geode1 dig1 structure30",
    "by kind (portal room first), nearest first, one site per cluster: " .. table.concat(kinds, " "))
  local sp = list[2]
  -- (the middle of the two: 11,-20,10.5 -> 111,50,-189)
  check(sp.wx == 111 and sp.wy == 50 and sp.wz == -189, ("world position, the site's middle: %s %s %s"):format(sp.wx, sp.wy, sp.wz))
  local wp = factory.findWaypoint(F, sp)
  check(wp == '[name:"spawner 2", x:111, y:50, z:-189]', "the waypoint: " .. tostring(wp))
  -- as JourneyMap 6.0.9 reads it: [ ... ] of "key:value" pairs, each value
  -- letters/digits/spaces/quotes after an optional leading minus
  local okJM = true
  for _, f in ipairs(list) do
    local w = factory.findWaypoint(F, f)
    local body = w:match("^%[(.*)%]$")
    if not body then okJM = false else
      for pair in (body .. ","):gmatch("%s*([^,]+),") do
        if not pair:match("^%w+%s*:%s*%-?[%w%s'\"]+$") then okJM = false end
      end
    end
  end
  check(okJM, "every waypoint is one JourneyMap parses (no '-' in a name)")
  F.anchor.dim = "minecraft:the_nether"
  local wd = factory.findWaypoint(F, sp)
  -- JourneyMap: split on ",", each on ":"; 3 parts with "dim:" -> the dimension
  local dimOk
  for pair in (wd:match("^%[(.*)%]$") .. ","):gmatch("%s*([^,]+),") do
    local parts = {}
    for p in pair:gmatch("[^:]+") do parts[#parts + 1] = p end
    if #parts == 3 and pair:find("dim:", 1, true) then dimOk = parts[2] .. ":" .. parts[3] end
  end
  check(dimOk == "minecraft:the_nether", "the waypoint carries the base's dimension: " .. wd)
  F.anchor.dim = nil
  -- a scan that finds more: the view follows
  oremap.scan(F.map, { x = 0, y = -20, z = 0 }, 1, { { x = 0, y = -20, z = 1, name = "minecraft:trial_spawner" } })
  local again = factory.finds(F)
  local spawners = 0
  for _, f in ipairs(again) do if f.kind == "spawner" then spawners = spawners + f.n end end
  check(spawners == 4, "a later scan's spawner shows up (the map changed): " .. spawners)
  -- the tab: a row a site, a tap sends its waypoint near the base
  local UIlib = assert(load(baseFiles["base.lua"], "base", "t", baseEnv))("--lib")
  local said = {}
  local UI = { F = F, buttons = {}, stock = {}, tab = "FINDS", sayNear = function(t) said[#said + 1] = t; return true end }
  local screen = {}
  local mon = { getSize = function() return 57, 30 end, clear = function() end,
                setCursorPos = function(_, y) screen.y = y end, setTextColor = function() end,
                setBackgroundColor = function() end,
                write = function(t) screen[screen.y] = (screen[screen.y] or "") .. t end }
  local ok, err = pcall(UIlib.draw, UI, mon)
  local text = ""
  for i = 1, 30 do text = text .. (screen[i] or "") .. "\n" end
  if os.getenv("DUMP") then print(text) end
  check(ok, "FINDS tab draws (" .. tostring(err) .. ")")
  check(text:find("stronghold portal room") and text:find("loot chest") and text:find("geode")
        and text:find("stone brick structure%?"), "lists the sites (the bricks: a guess, with a ?)")
  local btn
  for _, bb in ipairs(UI.buttons) do if bb.label == "find spawner" and not btn then btn = bb end end
  check(btn and btn.x1 == 1 and btn.x2 == 57, "a whole row is the button")
  check(UIlib.touch(UI, 30, btn and btn.y or 0) == "find spawner" and said[1] and said[1]:find("^%[name:\"spawner"),
    "a tap puts its waypoint in chat: " .. tostring(said[1]))
  -- COLLECT SPAWNERS and the mob filter: one read zombie spawner
  oremap.scan(F.map, { x = 3, y = -20, z = 3 }, 0, { { x = 3, y = -20, z = 3, name = "minecraft:spawner" } })
  F.inspected = F.inspected or {}
  F.inspected["3,-20,3"] = { name = "minecraft:spawner", mob = "minecraft:zombie" }
  F.findsCache, F.mobsOff = nil, nil
  local function redraw()
    UI.buttons, screen = {}, {}
    UIlib.draw(UI, mon)
    local b = {}
    for _, bb in ipairs(UI.buttons) do b[bb.label] = bb end
    return b
  end
  local bs = redraw()
  check(bs["COLLECT SPAWNERS (1)"] and bs["zombie 1"], "COLLECT SPAWNERS (1) and a 'zombie 1' mob button (on)")
  if bs["zombie 1"] then UIlib.touch(UI, bs["zombie 1"].x1, bs["zombie 1"].y) end
  bs = redraw()
  check(F.mobsOff and F.mobsOff.zombie and bs["COLLECT SPAWNERS (0)"], "tapped: zombies off, nothing to collect")
  F.inspected["3,-20,3"], F.mobsOff, F.findsCache = nil, nil, nil
  oremap.del(F.map, 3, -20, 3)
  -- $finds in chat: the nearest of each kind, as waypoints
  local reply = factory.chatCommand(F, "someone", "$finds")
  check(reply and reply:find('%[name:"stronghold portal room 1", x:160, y:40, z:%-260%]'), "$finds: " .. tostring(reply))
  local only = factory.chatCommand(F, "someone", "$finds geode")
  check(only and only:find("geode") and not only:find("spawner"), "$finds geode: only geodes")
  -- no world position yet: says so, sends nothing
  F.anchor, F.findsCache = nil, nil
  check(factory.findWaypoint(F, factory.finds(F)[1]) == nil, "no anchor: no waypoint")
  check(factory.chatCommand(F, "someone", "$finds"):find("%$build"), "no anchor: $finds says to $build")
  F.map, F.anchor, F.findsCache = keepMap, keepAnchor, nil
end

print("scenario: a collect job's supply: empty Cardboard Boxes only, never one holding a spawner")
do
  newInv("minecraft:chest_81")
  F.turtles[81] = { id = 81, role = "miner", label = "miner-81", chest = "minecraft:chest_81", state = "idle" }
  local B = W.inv["minecraft:barrel_1"]
  local function freeSlot() for i = 1, B.size do if not B.slots[i] then return i end end end
  local full = freeSlot()
  B.slots[full] = { name = "mekanism:cardboard_box", count = 1, nbt = "SPAWNER-IN-IT" } -- (first: a careless pick takes it)
  B.slots[freeSlot()] = { name = "mekanism:cardboard_box", count = 3 }
  F.held = nil; F.deps.storage.forget()
  local r = factory.supply(F, 81, { items = { ["mekanism:cardboard_box"] = 2 } }, {})
  local got, fullSent = 0, false
  for _, st in pairs(W.inv["minecraft:chest_81"].slots) do
    if st.name == "mekanism:cardboard_box" then got = got + st.count; if st.nbt then fullSent = true end end
  end
  check(r and r.type == "supplied" and got == 2 and not fullSent, ("2 empty boxes sent, the full one kept: %d%s"):format(got, fullSent and ", a full one!" or ""))
  check(B.slots[full] and B.slots[full].nbt == "SPAWNER-IN-IT", "the box with the spawner is still in storage")
  W.inv["minecraft:chest_81"].slots, B.slots[full] = {}, nil
  for i, st in pairs(B.slots) do if st.name == "mekanism:cardboard_box" then B.slots[i] = nil end end
  F.turtles[81], F.held = nil, nil; F.deps.storage.forget()
end

print("scenario: SHEAR for one forester: its supply brings shears and a Weak Automata Core and says so;")
print("          off again: nothing sent, it is told to stop")
do
  local id = 77
  newInv("minecraft:chest_77")
  F.turtles[id] = { role = "forester", label = "forester-77", chest = "minecraft:chest_77", state = "idle" }
  local B = W.inv["minecraft:barrel_1"]
  B.insert("minecraft:shears", 1); B.insert("advancedperipherals:weak_automata_core", 1)
  F.selected = id
  factory.toggleShear(F)
  check(factory.hasAccessory(F, id, "SHEAR"), "SHEAR on for forester-77: " .. tostring(F.note))
  F.deps.storage.forget()
  local r = factory.supply(F, id, { fuel = 0 }, {})
  local chest = W.inv[r.chest] -- (its home's chest, if it has a home)
  check(r.shear == true and chest.count("minecraft:shears") == 1 and chest.count("advancedperipherals:weak_automata_core") == 1,
    "the shears and the core went to its chest, and it is told to shear")
  -- it has them now: not sent again
  F.held = nil
  F.deps.storage.forget()
  local r2 = factory.supply(F, id, { fuel = 0 }, { ["minecraft:shears"] = 1, ["advancedperipherals:weak_automata_core"] = 1 })
  check(not (r2.sent or {})["minecraft:shears"], "not sent again while it has them")
  -- the core isn't craftable: never on the base's craft list
  check(not (F.toolWants or {})["advancedperipherals:weak_automata_core"], "the core is not queued for crafting")
  factory.toggleShear(F)
  F.held = nil
  F.deps.storage.forget()
  local r3 = factory.supply(F, id, { fuel = 0 }, {})
  check(r3.shear == false and not (r3.sent or {})["minecraft:shears"], "SHEAR off: told to stop, nothing sent")
  -- another role can't be set to shear
  F.turtles[78] = { role = "miner", label = "miner-78" }
  F.selected = 78
  factory.toggleShear(F)
  check(not factory.hasAccessory(F, 78, "SHEAR"), "a miner can't be set to shear")
  -- a miner's MODEM: sent with its supply and named in the answer; unpicked,
  -- the answer no longer names it (the turtle puts it back)
  F.turtles[78].chest = "minecraft:chest_77"
  local B2 = W.inv["minecraft:barrel_1"]
  B2.insert("computercraft:wireless_modem_normal", 1)
  factory.toggleAccessory(F, "MODEM")
  F.held = nil; F.deps.storage.forget()
  local rm = factory.supply(F, 78, { fuel = 0 }, {})
  local mchest = W.inv[rm.chest]
  check(mchest.count("computercraft:wireless_modem_normal") == 1 and rm.accessories[1] == "computercraft:wireless_modem_normal",
    "MODEM picked: a wireless modem sent to the miner's chest, and it is told to keep it")
  factory.toggleAccessory(F, "MODEM")
  F.held = nil; F.deps.storage.forget()
  local rm2 = factory.supply(F, 78, { fuel = 0 }, { ["computercraft:wireless_modem_normal"] = 1 })
  check(#rm2.accessories == 0, "MODEM unpicked: it is told to carry none (so it puts it back)")
  F.selected, F.turtles[id], F.turtles[78] = nil, nil, nil
end

print("scenario: DEFRAG packs storage: copper takes the upgraded barrel's slots, the redstone moves out;")
print("          drawers, a double chest and pearls as the mods do them; nothing lost")
do
  -- (only DEFRAG moves items here: no builds from earlier scenarios)
  local keepOrders = F.orders
  F.orders = {}
  local storageNames = {}
  local function storageTotals()
    local total, used, seenInv = {}, 0, {}
    for name, I in pairs(W.inv) do
      if storage.classify(name) == "storage" and not seenInv[I] then
        seenInv[I] = true
        for slot, st in pairs(I.slots) do
          if not (I.drawerSlots and slot > I.drawerSlots) then
            local k2 = st.name .. "|" .. tostring(st.nbt)
            total[k2] = (total[k2] or 0) + st.count
            used = used + 1
          end
        end
      end
    end
    return total, used
  end
  -- a Sophisticated iron barrel with an x8 stack upgrade: 3 slots of 512
  local big = newInv("sophisticatedstorage:iron_barrel_0", nil, nil, nil, 3, { limit = 512, loose = true })
  big.insert("minecraft:redstone", 64)
  -- a plain barrel with 20 stacks of copper and 20 pearls in two slots
  local plain = newInv("minecraft:barrel_7", nil, nil, nil, 27)
  for i = 1, 20 do plain.slots[i] = { name = "minecraft:copper_ingot", count = 64 } end
  plain.slots[21] = { name = "minecraft:ender_pearl", count = 10 }
  plain.slots[22] = { name = "minecraft:ender_pearl", count = 10 }
  -- an oak drawer (1 slot of 32 stacks) holding iron; an empty 2-drawer the
  -- player locked to gold (CC doesn't list it; it takes nothing else)
  local drawer = newInv("functionalstorage:oak_1_0", nil, nil, nil, 2, { limit = 64 * 32, drawer = true })
  drawer.drawerSlots = 1 -- (slot 2: the void upgrade's slot, never used)
  drawer.voidSlot = 2
  drawer.slots[1] = { name = "minecraft:iron_ingot", count = 100 }
  plain.slots[23] = { name = "minecraft:iron_ingot", count = 64 }
  newInv("functionalstorage:oak_2_0", nil, nil, nil, 2, { limit = 64 * 16, drawer = true, locked = { "minecraft:gold_ingot", "minecraft:gold_ingot" } })
  -- a Sophisticated double chest: both halves are the same inventory
  local chest = newInv("sophisticatedstorage:chest_0", nil, nil, nil, 27, { loose = true })
  W.inv["sophisticatedstorage:chest_1"] = chest
  chest.slots[5] = { name = "minecraft:cobblestone", count = 20 }
  chest.slots[9] = { name = "minecraft:cobblestone", count = 20 }
  -- the live gold barrel (81 slots): diamonds in two stacks, redstone and
  -- the rest scattered between gaps
  local gold = newInv("sophisticatedstorage:gold_barrel_0", nil, nil, nil, 81, { loose = true })
  gold.slots[3] = { name = "minecraft:diamond", count = 3 }
  gold.slots[70] = { name = "minecraft:diamond", count = 30 }
  for _, i in ipairs({ 12, 14, 19, 25, 40, 44 }) do gold.slots[i] = { name = "minecraft:redstone_block", count = 64 } end
  gold.slots[20] = { name = "minecraft:sugar", count = 5 }
  gold.slots[61] = { name = "minecraft:sugar", count = 9 }
  gold.slots[33] = { name = "minecraft:bone", count = 1 }
  gold.slots[77] = { name = "minecraft:apple", count = 4 }
  -- a storage controller would show all of it again: never storage
  check(storage.classify("functionalstorage:storage_controller_0") == nil
    and storage.classify("sophisticatedstorage:controller_0") == nil
    and storage.classify("functionalstorage:compacting_drawer_0") == nil, "controllers and compacting drawers are not storage")
  local before, usedBefore = storageTotals()
  local storageSlots = 0
  for name, I in pairs(W.inv) do
    if storage.classify(name) == "storage" then storageSlots = storageSlots + (I.drawerSlots or I.size) end
  end
  F.deps.storage.forget()
  local seen = F.deps.storage.list()["minecraft:cobblestone"]
  check(seen == before["minecraft:cobblestone|nil"],
    ("the base counts the double chest once: it sees %s cobblestone, there are %s"):format(tostring(seen), tostring(before["minecraft:cobblestone|nil"])))
  F.deps.storage.forget()
  net.calls, net.maxBatch = {}, 0
  factory.toggleDefrag(F)
  check(F.defrag ~= nil, "DEFRAG pressed: " .. tostring(F.note))
  local defragTicks = 0
  runUntil(function()
    if F.defrag then defragTicks = defragTicks + 1 end
    return F.defrag == nil
  end, 20000)
  -- cost: every slot's limit read once a run (not every tick), and side by
  -- side in chunks (CC's parallel costs n^2 a batch)
  check((net.calls.getItemLimit or 0) <= storageSlots,
    ("slot limits read once: %d reads for %d slots, over %d ticks"):format(net.calls.getItemLimit or 0, storageSlots, defragTicks))
  check(storageSlots > storage.BATCH and net.maxBatch <= storage.BATCH,
    ("reads in chunks: biggest batch %d (%d slots)"):format(net.maxBatch, storageSlots))
  local after, usedAfter = storageTotals()
  local same = true
  for k2, n in pairs(before) do if after[k2] ~= n then same = false; print("    changed", k2, n, after[k2]) end end
  for k2 in pairs(after) do if not before[k2] then same = false; print("    new", k2) end end
  check(F.defrag == nil and (F.note or ""):find("Defrag done"), "finished: " .. tostring(F.note))
  check(same, "nothing lost or made (the double chest counted once)")
  check(usedAfter < usedBefore - 15, ("fewer slots used: %d -> %d"):format(usedBefore, usedAfter))
  local copperBig = 0
  for _, st in pairs(big.slots) do if st.name == "minecraft:copper_ingot" then copperBig = copperBig + st.count end end
  check(copperBig >= 1024, "the upgraded barrel holds the copper: " .. copperBig)
  local ironElsewhere = 0
  for name, I in pairs(W.inv) do
    if I ~= drawer then for _, st in pairs(I.slots) do if st.name == "minecraft:iron_ingot" then ironElsewhere = ironElsewhere + st.count; print("    iron in", name, st.count) end end end
  end
  check(drawer.slots[1].count >= 164 and not drawer.slots[2],
    ("the iron went into its drawer (%d; %d elsewhere), nothing into the void slot"):format(drawer.slots[1].count, ironElsewhere))
  local pearlsOk = true
  for _, I in pairs(W.inv) do
    for _, st in pairs(I.slots) do
      if st.name == "minecraft:ender_pearl" and st.count > I.cap(st.name) then pearlsOk = false end
    end
  end
  check(pearlsOk, "no slot over its limit for pearls")
  -- stacked: no inventory holds an item in more slots than it needs; sorted:
  -- each inventory (not drawers) by item name from its first slot, no gaps
  local unstacked, unsorted = {}, {}
  for name, I in pairs(W.inv) do
    if storage.classify(name) == "storage" and not I.drawer and W.inv[name] == I and name ~= "sophisticatedstorage:chest_1" then
      local per = {}
      for _, st in pairs(I.slots) do
        local k2 = st.name .. "|" .. tostring(st.nbt)
        per[k2] = per[k2] or { slots = 0, count = 0, name = st.name }
        per[k2].slots = per[k2].slots + 1
        per[k2].count = per[k2].count + st.count
      end
      for k2, v in pairs(per) do
        if v.slots > math.ceil(v.count / I.cap(v.name)) then unstacked[#unstacked + 1] = name .. ":" .. k2 end
      end
      local last, gap = "", false
      for i = 1, I.size do
        local st = I.slots[i]
        if st then
          if gap or st.name < last then unsorted[#unsorted + 1] = name; break end
          last = st.name
        else gap = true end
      end
    end
  end
  table.sort(unstacked); table.sort(unsorted)
  check(#unstacked == 0, "every item stacked: " .. table.concat(unstacked, ", "))
  check(#unsorted == 0, "every inventory sorted by name from its first slot: " .. table.concat(unsorted, ", "))
  check(not drawer.voided, "nothing went into the drawer's void slot: " .. tostring(drawer.voided))
  local cobbleSlots = 0
  for _, st in pairs(chest.slots) do if st.name == "minecraft:cobblestone" then cobbleSlots = cobbleSlots + 1 end end

  F.orders = keepOrders
end

print("scenario: DEFRAG with storage nearly full (2 free slots): every inventory still ends SORTED from")
print("          its first slot, no gaps (live: the big barrels came last, no room left to empty them)")
do
  -- a fresh storage network of its own: only these inventories count
  local keepInv = W.inv
  W.inv = {}
  -- scattered like the live gold barrels: items mixed, gaps between them
  local names = { "minecraft:stone", "minecraft:redstone", "minecraft:apple", "minecraft:gold_ingot",
                  "minecraft:bone", "minecraft:diamond", "minecraft:sugar", "minecraft:cobblestone", "minecraft:dirt" }
  local plain = newInv("sophisticatedstorage:barrel_20", nil, nil, nil, 27, { loose = true })
  local big = newInv("sophisticatedstorage:gold_barrel_5", nil, nil, nil, 81, { loose = true })
  local big2 = newInv("sophisticatedstorage:gold_barrel_6", nil, nil, nil, 81, { loose = true })
  local n = 0
  for _, I in ipairs({ plain, big, big2 }) do
    for i = 1, I.size do
      n = n + 1
      if n % 7 ~= 3 then I.slots[i] = { name = names[n % #names + 1], count = (n % 5 == 0) and 64 or (n % 40 + 1) } end
    end
  end
  -- fill every gap but 2: almost no room to empty anything
  local free = {}
  for _, I in ipairs({ plain, big, big2 }) do for i = 1, I.size do if not I.slots[i] then free[#free + 1] = { I, i } end end end
  for j = 3, #free do free[j][1].slots[free[j][2]] = { name = "minecraft:sand", count = 64 } end
  local function totals()
    local t = {}
    for _, I in ipairs({ plain, big, big2 }) do for _, st in pairs(I.slots) do t[st.name] = (t[st.name] or 0) + st.count end end
    return t
  end
  local t0 = totals()
  F.deps.storage.forget()
  factory.toggleDefrag(F)
  F.defragResult = nil
  runUntil(function() return F.defrag == nil end, 20000)
  local doneNote = F.defragResult
  local t1, same = totals(), true
  for k2, v in pairs(t0) do if t1[k2] ~= v then same = false end end
  check(same, "nothing lost or made")
  check((doneNote or ""):find("Defrag done") ~= nil and not (doneNote or ""):find("no room"), "finished, all sorted: " .. tostring(doneNote))
  local bad = {}
  for _, I in ipairs({ plain, big, big2 }) do
    local last, gap = "", false
    for i = 1, I.size do
      local st = I.slots[i]
      if st then
        if gap or st.name < last then bad[#bad + 1] = I.name .. "@" .. i; break end
        last = st.name
      else gap = true end
    end
  end
  check(#bad == 0, "every inventory sorted from its first slot, no gaps: " .. table.concat(bad, ", "))
  W.inv = keepInv
  F.deps.storage.forget()
end

print("scenario: DEFRAG with many FULL barrels and the free room at the far end: it still gets on")
print("          (live: it sorted one barrel, then hung trying the full ones every step)")
do
  local keepInv = W.inv
  W.inv = {}
  local invs = {}
  -- 24 full plain barrels (sorted already: one item each), then a messy one, then room
  for b = 1, 24 do
    local I = newInv(("sophisticatedstorage:barrel_%02d"):format(b), nil, nil, nil, 27, { loose = true })
    for i = 1, 27 do I.slots[i] = { name = ("minecraft:item_%02d"):format(b), count = 64 } end
    invs[#invs + 1] = I
  end
  local messy = newInv("sophisticatedstorage:barrel_25", nil, nil, nil, 27, { loose = true })
  local mix = { "minecraft:zinc", "minecraft:apple", "minecraft:yew", "minecraft:bone" }
  for i = 1, 27 do messy.slots[i] = { name = mix[i % #mix + 1], count = 10 + i } end
  local room = newInv("sophisticatedstorage:barrel_99", nil, nil, nil, 27, { loose = true })
  invs[#invs + 1] = messy; invs[#invs + 1] = room
  F.deps.storage.forget()
  factory.toggleDefrag(F)
  local steps = 0
  runUntil(function() if F.defrag then steps = steps + 1 end; return F.defrag == nil end, 6000)
  check(F.defrag == nil and (F.note or ""):find("Defrag done") ~= nil, ("finished in %d steps: %s"):format(steps, tostring(F.note)))
  local last, gap, ok = "", false, true
  for i = 1, messy.size do
    local st = messy.slots[i]
    if st then if gap or st.name < last then ok = false end; last = st.name else gap = true end
  end
  check(ok, "the messy barrel sorted")
  local logText = table.concat(F.defragPlan or {}, "\n") .. "\n" .. table.concat(F.defragLog or {}, "\n")
  check(logText:find("plan: %d+ moves") and logText:find("move %d+/%d+: "),
    "it logs its plan and every step (/defrag.log): " .. #(F.defragLog or {}) .. " lines")
  F.defrag = nil
  W.inv = keepInv
  F.deps.storage.forget()
end

print("scenario: the live 6 barrels: the plan packed the first ones full and the big last barrel had no")
print("          room outside to move its own items through; it gave up. Free room is spread out now")
do
  local keepInv = W.inv
  W.inv = {}
  local small = {}
  for b = 0, 3 do small[b] = newInv("sophisticatedstorage:barrel_" .. b, nil, nil, nil, 27, { loose = true }) end
  local b4 = newInv("sophisticatedstorage:barrel_4", nil, nil, nil, 81, { loose = true })
  local b5 = newInv("sophisticatedstorage:barrel_5", nil, nil, nil, 81, { loose = true })
  -- items a..z spread over all six; b5 scattered with its part stacks at the end
  local n = 0
  local function item(i) return ("minecraft:item_%03d"):format(i) end
  for b = 0, 3 do for i = 1, 25 do n = n + 1; small[b].slots[i] = { name = item(n), count = 64 } end end
  for i = 1, 70 do n = n + 1; b4.slots[i] = { name = item(n), count = 64 } end
  -- b5: the items after them, every 3rd slot empty, small stacks last
  local k = n
  for i = 1, 60 do if i % 3 ~= 0 then k = k + 1; b5.slots[i] = { name = item(k), count = 64 } end end
  b5.slots[76] = { name = item(k + 1), count = 12 }     -- wanted earlier on (sorted after k)
  b5.slots[80] = { name = item(n + 1), count = 3 }      -- a part stack of the first b5 item
  local function totals()
    local t = {}
    for _, I in pairs(W.inv) do for _, st in pairs(I.slots) do t[st.name] = (t[st.name] or 0) + st.count end end
    return t
  end
  local t0 = totals()
  F.deps.storage.forget()
  net.calls = {}
  factory.toggleDefrag(F)
  F.defragResult = nil
  runUntil(function() return F.defrag == nil end, 20000)
  local doneNote = F.defragResult
  local moves = net.calls.pushItems or 0
  -- (planned at once, items kept where most of them are: 78; sorting A..Z
  -- across barrels, one step at a time, took 358-411)
  check(moves <= 100, "few moves: " .. moves)
  check((doneNote or ""):find("Defrag done") ~= nil and not (doneNote or ""):find("no room"), "all sorted: " .. tostring(doneNote))
  local bad = {}
  for _, I in pairs(W.inv) do
    local last, gap = "", false
    for i = 1, I.size do
      local st = I.slots[i]
      if st then
        if gap or st.name < last then bad[#bad + 1] = I.name .. "@" .. i; break end
        last = st.name
      else gap = true end
    end
  end
  table.sort(bad)
  check(#bad == 0, "every barrel sorted from its first slot: " .. table.concat(bad, ", "))
  local t1, same = totals(), true
  for k2, v in pairs(t0) do if t1[k2] ~= v then same = false end end
  check(same, "nothing lost or made")
  local gaveUp = false
  for _, l in ipairs(F.defragLog or {}) do if l:find("gave up") then gaveUp = true end end
  check(not gaveUp, "never stuck on a slot")
  F.defrag = nil
  W.inv = keepInv
  F.deps.storage.forget()
end

print("scenario: the live storage: an upgraded gold barrel (512 a slot) full of 64-stacks, four plain")
print("          barrels full, 5 free slots: its stacks are merged to 512s; nothing stuck")
do
  local keepInv = W.inv
  W.inv = {}
  local plain = {}
  local n = 0
  for b = 0, 3 do
    plain[b] = newInv("sophisticatedstorage:barrel_" .. b, nil, nil, nil, 27, { loose = true })
    for i = 1, (b == 0) and 22 or 27 do n = n + 1; plain[b].slots[i] = { name = ("minecraft:item_%03d"):format(n), count = 30 } end
  end
  local gold = newInv("sophisticatedstorage:gold_barrel_4", nil, nil, nil, 81, { loose = true, limit = 512 })
  -- (made-up items: the base's own work doesn't take them while it runs)
  local kinds = { "minecraft:thing_a", "minecraft:thing_b", "minecraft:thing_c", "minecraft:thing_d" }
  for i = 1, 81 do gold.slots[i] = { name = kinds[(i - 1) % #kinds + 1], count = 64 } end
  local function totals()
    local t = {}
    for _, I in pairs(W.inv) do for _, st in pairs(I.slots) do t[st.name] = (t[st.name] or 0) + st.count end end
    return t
  end
  local t0 = totals()
  F.deps.storage.forget()
  F.defragResult = nil
  factory.toggleDefrag(F)
  runUntil(function() return F.defrag == nil end, 20000)
  local doneNote = F.defragResult
  check((doneNote or ""):find("Defrag done") ~= nil, "done: " .. tostring(doneNote))
  local goldSlots = 0
  for _ in pairs(gold.slots) do goldSlots = goldSlots + 1 end
  -- (1344 + 3 x 1280 at 512 a slot: 3 + 3 + 3 + 3)
  check(goldSlots <= 12, "the gold barrel's 81 stacks of 64 merged into 512s: " .. goldSlots .. " slots")
  local t1, same = totals(), true
  for k2, v in pairs(t0) do if t1[k2] ~= v then same = false end end
  check(same, "nothing lost or made")
  F.defrag = nil
  W.inv = keepInv
  F.deps.storage.forget()
end

print("scenario: live now: a barrel of 4096 a slot full of single items, copper 64 a slot in plain")
print("          barrels: the copper goes into the big barrel, the singles into the plain ones")
do
  local keepInv = W.inv
  W.inv = {}
  local big = newInv("sophisticatedstorage:barrel_5", nil, nil, nil, 81, { loose = true, limit = 4096 })
  for i = 1, 81 do big.slots[i] = { name = ("minecraft:odd_%02d"):format(i), count = (i % 3) + 1 } end
  local p0 = newInv("sophisticatedstorage:barrel_0", nil, nil, nil, 27, { loose = true })
  local p1 = newInv("sophisticatedstorage:barrel_1", nil, nil, nil, 27, { loose = true })
  local p2 = newInv("sophisticatedstorage:barrel_2", nil, nil, nil, 27, { loose = true })
  local p3 = newInv("sophisticatedstorage:barrel_3", nil, nil, nil, 27, { loose = true })
  for i = 1, 20 do p0.slots[i] = { name = "minecraft:copperish", count = 64 } end
  for i = 1, 10 do p2.slots[i] = { name = "minecraft:darkish", count = 64 } end
  local function totals()
    local t = {}
    for _, I in pairs(W.inv) do for _, st in pairs(I.slots) do t[st.name] = (t[st.name] or 0) + st.count end end
    return t
  end
  local t0 = totals()
  F.deps.storage.forget()
  F.defragResult = nil
  factory.toggleDefrag(F)
  runUntil(function() return F.defrag == nil end, 40000)
  local doneNote = F.defragResult
  check((doneNote or ""):find("Defrag done") ~= nil, "done: " .. tostring(doneNote or F.note))
  local inBig, singlesInBig = 0, 0
  for _, st in pairs(big.slots) do
    if st.name == "minecraft:copperish" or st.name == "minecraft:darkish" then inBig = inBig + st.count
    else singlesInBig = singlesInBig + 1 end
  end
  check(inBig == 1280 + 640, "copper and the other bulk item are in the big barrel: " .. inBig)
  check(singlesInBig == 0, "no single items left in the big barrel: " .. singlesInBig)
  local used = 0
  for _, I in pairs(W.inv) do for _ in pairs(I.slots) do used = used + 1 end end
  check(used <= 81 + 2, "81 singles + 1 slot each for the bulk items: " .. used .. " slots")
  local t1, same = totals(), true
  for k2, v in pairs(t0) do if t1[k2] ~= v then same = false end end
  check(same, "nothing lost or made")
  F.defrag = nil
  W.inv = keepInv
  F.deps.storage.forget()
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILURE(S)"))
os.exit(failures == 0 and 0 or 1)
