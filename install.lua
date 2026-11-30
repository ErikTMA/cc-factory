-- cc-factory installer: the startup.lua of the installer disk.
--
-- The disk drive sits under the assembler's build spot. A computer boots from
-- an attached disk *instead of* its own startup, so this runs on every boot of
-- anything attached to the drive:
--   * a turtle on the build spot      -> the assembler put it there: a new
--     build, whatever files it carries. Wiped and installed fresh, then
--     reboot. (A turtle from storage keeps its computer and files; live:
--     build #3 was an old hand-installed miner, skipped as "installed" for
--     its old agent.cfg, and never got its home slot.) Runs its own startup
--     instead: the turtle this disk install made (agent.cfg `installed`, the
--     install.cfg's fingerprint: it reboots on the spot right after), and one
--     that came back to be taken apart (link.dismantle marks it: its items
--     are still in it).
--   * the base (sees the drive over wired modems) or any other computer
--                                     -> run its own startup, touch nothing

local function runOwnStartup()
  if fs.exists("/startup.lua") then shell.run("/startup.lua") end
end

local mount = fs.getDir(shell.getRunningProgram())

-- Install only on a turtle sitting right on top of this drive (the build
-- spot). Computers on the base's wired network see the drive too, and CC boots
-- them from it: they just run their own startup.
local onBuildSpot = turtle and peripheral.getType("bottom") == "drive"
                    and disk.getMountPath("bottom") == mount
if not onBuildSpot then
  runOwnStartup()
  return
end

local function readTable(path)
  if not fs.exists(path) then return nil end
  local h = fs.open(path, "r")
  local t = textutils.unserialize(h.readAll())
  h.close()
  return type(t) == "table" and t or nil
end

local cfgFile = fs.combine(mount, "install.cfg")
local inst = readTable(cfgFile)
local own = readTable("/agent.cfg")
-- which install: djb2 of install.cfg as written (an order is one base's, once)
local stamp
if inst then
  local h, raw = 5381, fs.open(cfgFile, "r")
  local text = raw.readAll()
  raw.close()
  for i = 1, #text do h = (h * 33 + text:byte(i)) % 4294967296 end
  stamp = ("%08x"):format(h)
end
if own and (own.dismantling or (stamp and own.installed == stamp)) then
  runOwnStartup()
  return
end
if not inst then
  print("Installer disk has no install.cfg yet; the base writes it.")
  if own then runOwnStartup() end
  return
end

-- a turtle from storage may carry an old life's files (state, home,
-- journal): it starts clean. (Not the ROM, not a disk.)
for _, name in ipairs(fs.list("/")) do
  local path = "/" .. name
  local keep = name == "rom" or name == mount or fs.isReadOnly(path) or (fs.isDriveRoot and fs.isDriveRoot(path))
  if not keep then fs.delete(path) end
end

-- copy the turtle files
local dist = fs.combine(mount, "dist")
for _, name in ipairs(fs.list(dist)) do
  local to = "/" .. name
  if fs.exists(to) then fs.delete(to) end
  fs.copy(fs.combine(dist, name), to)
end

local function writeTable(path, t)
  local h = fs.open(path, "w")
  h.write(textutils.serialize(t))
  h.close()
end

writeTable("/agent.cfg", { base = inst.base, role = inst.role, order = inst.order,
                           trees = inst.trees, wait = inst.wait, needsHome = type(inst.slot) == "table",
                           slot = inst.slot, homeY = inst.homeY, host = inst.host, installed = stamp })
local v = fs.open("/version", "w")
v.write(inst.version)
v.close()
os.setComputerLabel(("%s-%d"):format(inst.role, os.getComputerID()))
print(("Installed as %s (order %s). Rebooting."):format(inst.role, tostring(inst.order)))
os.reboot()
