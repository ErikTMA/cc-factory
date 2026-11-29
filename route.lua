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

return M
