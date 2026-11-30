-- A route through points, one leg at a time (a turtle visiting many blocks:
-- an inspect job's spawners and chests). Pure: no turtle API.
--
-- A leg is the next `k` stops from where the turtle stands: nearest neighbour
-- to pick and order them, then 2-opt to untangle the order (an open path: the
-- start is fixed, the end is free, as the next leg is planned from there).
-- Planning a leg at a time keeps it cheap (k^2 per pass) and lets the turtle
-- replan from wherever it really is after a trip home.
-- Distance is Manhattan: a turtle moves along the axes.
local M = {}

function M.dist(a, b)
  return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs(a.z - b.z)
end

-- the length of from -> pts[order[1]] -> ... -> pts[order[#order]] (-> back)
function M.length(from, pts, order, back)
  local d, at = 0, from
  for _, i in ipairs(order) do d = d + M.dist(at, pts[i]); at = pts[i] end
  if back then d = d + M.dist(at, back) end
  return d
end

-- 2-opt on an open path with a fixed start: reverse order[i..j] while that
-- shortens it. (The end is free, so reversing a tail only costs its first edge.)
local function untangle(from, pts, order)
  local n = #order
  local function p(i) if i == 0 then return from end return pts[order[i]] end
  local better = true
  local passes = 0
  while better and passes < 50 do
    better, passes = false, passes + 1
    for i = 1, n - 1 do
      for j = i + 1, n do
        local before = M.dist(p(i - 1), p(i)) + (j < n and M.dist(p(j), p(j + 1)) or 0)
        local after = M.dist(p(i - 1), p(j)) + (j < n and M.dist(p(i), p(j + 1)) or 0)
        if after < before then
          local a, b = i, j
          while a < b do order[a], order[b] = order[b], order[a]; a, b = a + 1, b - 1 end
          better = true
        end
      end
    end
  end
  return order
end

-- The next leg from `from`: up to k indices into pts, in visiting order.
function M.leg(from, pts, k)
  local used, order, at = {}, {}, from
  for _ = 1, math.min(k or #pts, #pts) do
    local bi, bd = nil, math.huge
    for i, q in ipairs(pts) do
      if not used[i] then
        local d = M.dist(at, q)
        if d < bd then bi, bd = i, d end
      end
    end
    used[bi] = true
    order[#order + 1] = bi
    at = pts[bi]
  end
  return untangle(from, pts, order)
end

-- "x,y,z": the key of a cell (blocked sets, A* bookkeeping)
local function key(x, y, z) return x .. "," .. y .. "," .. z end
M.key = key

-- The shortest way from `from` to `to` through cells not known to be
-- blocked (everything else is assumed diggable, or open: a turtle that
-- never digs replans when it finds out), inside the box around both
-- plus `margin`: a list of { kind, h } moves, or nil if there is none. A*
-- with a binary heap; ties go up first when going up, down last when going
-- down (so it mostly travels through open tunnels).
function M.path(from, to, blocked, margin)
  local lo = { x = math.min(from.x, to.x) - margin, y = math.min(from.y, to.y) - margin, z = math.min(from.z, to.z) - margin }
  local hi = { x = math.max(from.x, to.x) + margin, y = math.max(from.y, to.y) + margin, z = math.max(from.z, to.z) + margin }
  local MOVES = { { "up", nil, 0, 1, 0 }, { "fwd", 0, 0, 0, -1 }, { "fwd", 1, 1, 0, 0 },
                  { "fwd", 2, 0, 0, 1 }, { "fwd", 3, -1, 0, 0 }, { "down", nil, 0, -1, 0 } }
  local function h(p) return math.abs(p.x - to.x) + math.abs(p.y - to.y) + math.abs(p.z - to.z) end
  local heap, size = {}, 0
  local function push(n)
    size = size + 1; heap[size] = n
    local i = size
    while i > 1 do
      local pa = math.floor(i / 2)
      if heap[pa].f <= n.f then break end
      heap[i], heap[pa] = heap[pa], n; i = pa
    end
  end
  local function pop()
    local top = heap[1]
    heap[1] = heap[size]; heap[size] = nil; size = size - 1
    local i = 1
    while true do
      local l, r, m = 2 * i, 2 * i + 1, i
      if l <= size and heap[l].f < heap[m].f then m = l end
      if r <= size and heap[r].f < heap[m].f then m = r end
      if m == i then break end
      heap[i], heap[m] = heap[m], heap[i]; i = m
    end
    return top
  end
  local startK = key(from.x, from.y, from.z)
  local best, prev = { [startK] = 0 }, {}
  push({ x = from.x, y = from.y, z = from.z, g = 0, f = h(from), k = startK })
  local goal = key(to.x, to.y, to.z)
  local expanded = 0
  while size > 0 do
    local n = pop()
    if n.k == goal then
      local moves, k = {}, goal
      while prev[k] do table.insert(moves, 1, prev[k].move); k = prev[k].from end
      return moves
    end
    expanded = expanded + 1
    if expanded > 60000 then return nil end
    if n.g == best[n.k] then
      for i, m in ipairs(MOVES) do
        local p = { x = n.x + m[3], y = n.y + m[4], z = n.z + m[5] }
        if p.x >= lo.x and p.x <= hi.x and p.y >= lo.y and p.y <= hi.y and p.z >= lo.z and p.z <= hi.z then
          local k = key(p.x, p.y, p.z)
          if not blocked[k] then
            local g = n.g + 1
            if not best[k] or g < best[k] then
              best[k], prev[k] = g, { from = n.k, move = { kind = m[1], h = m[2] } }
              -- (tie-break: up first when going up, down last when going down)
              local tie = (m[1] == "up" and to.y > n.y) and 0 or (m[1] == "down" and 0.002 or 0.001)
              p.g, p.f, p.k = g, g + h(p) + tie, k
              push(p)
            end
          end
        end
      end
    end
  end
end

return M
