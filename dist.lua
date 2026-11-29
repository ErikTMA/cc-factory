-- dist: the turtle code release the base hands out.
--
-- bootstrap.lua downloads the turtle files into /dist. The base loads them,
-- versions them by content (a hash, so any change is a new version), sends
-- them to turtles that report an older version, and keeps the installer disk
-- in sync so newly built turtles start on the same version.

local M = {}

local function read(path)
  local f = fs.open(path, "r")
  if not f then return nil end
  local s = f.readAll()
  f.close()
  return s
end

local function write(path, content)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local f = fs.open(path, "w")
  f.write(content)
  f.close()
end

-- djb2 over the file names and contents, as 8 hex digits
local function hash(s, h)
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return h
end

-- Load the release from `dir` using the manifest's turtle file list.
-- Returns nil if /dist is missing (base installed by hand, no bootstrap yet).
function M.load(manifest, dir)
  local files, h = {}, 5381
  for _, name in ipairs(manifest.turtle) do
    local content = read(fs.combine(dir, name))
    if not content then return nil end
    files[name] = content
    h = hash(name .. "\0" .. content, h)
  end
  return { files = files, version = ("%08x"):format(h), boot = manifest.boot or manifest.turtle,
           programs = manifest.programs or {},
           installer = read(fs.combine(dir, manifest.installer)) }
end

-- `names` and every release file they require (require("x") in the source:
-- the code says what it needs, no second list to keep in step), each once.
local function withRequires(files, names)
  local seen, out = {}, {}
  local function add(n)
    if seen[n] or not files[n] then return end
    seen[n] = true
    out[#out + 1] = n
    for m in files[n]:gmatch('require%("([%w_]+)"%)') do add(m .. ".lua") end
  end
  for _, n in ipairs(names) do add(n) end
  return out
end
M.withRequires = withRequires

-- Write the installer onto every disk in a drive the base can see: the disk's
-- startup.lua, the boot files in dist/, and install.cfg for the next turtle.
-- A floppy is too small for every turtle file: the disk carries the boot
-- files and the program of the role in `install` (with what they require);
-- the turtle starts with version "boot", so its first status brings it the
-- whole release.
-- `api` is CC's peripheral API (injected for the harness).
function M.writeDisk(api, release, install)
  local written = 0
  for _, n in ipairs(api.getNames()) do
    if api.hasType(n, "drive") and api.call(n, "hasData") then
      local mount = api.call(n, "getMountPath")
      fs.delete(fs.combine(mount, "dist")) -- (older, larger releases)
      write(fs.combine(mount, "startup.lua"), release.installer)
      local names = { table.unpack(release.boot) }
      names[#names + 1] = release.programs[install.role]
      for _, name in ipairs(withRequires(release.files, names)) do write(fs.combine(mount, "dist/" .. name), release.files[name]) end
      local cfg = {}
      for k, v in pairs(install) do cfg[k] = v end
      cfg.version = "boot"
      write(fs.combine(mount, "install.cfg"), textutils.serialize(cfg))
      written = written + 1
    end
  end
  return written
end

return M
