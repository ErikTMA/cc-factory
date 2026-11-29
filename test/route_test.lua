-- route planner, pure: the legs an inspect job walks.
-- Usage: lua route_test.lua ..
package.path = (arg[1] or "..") .. "/?.lua;" .. package.path
local R = require("route")

local failures = 0
local function check(ok, what)
  print((ok and "  ok   " or "  FAIL ") .. what)
  if not ok then failures = failures + 1 end
end
local O = { x = 0, y = 0, z = 0 }
local function P(x, y, z) return { x = x, y = y or 0, z = z or 0 } end

print("scenario: points on a line, listed out of order: walked in order, outwards")
do
  local pts = { P(5), P(1), P(9), P(3), P(7) }
  local order = R.leg(O, pts, 5)
  local xs = {}
  for i, k in ipairs(order) do xs[i] = pts[k].x end
  check(table.concat(xs, ",") == "1,3,5,7,9", "1,3,5,7,9: " .. table.concat(xs, ","))
  check(R.length(O, pts, order) == 9 and R.length(O, pts, order, O) == 18, "9 out, 18 there and back")
end

print("scenario: a leg is at most k stops, each once")
do
  local pts = {}
  for i = 1, 20 do pts[i] = P(i * 3 % 17, 0, i * 7 % 11) end
  local order = R.leg(O, pts, 8)
  local seen, dup = {}, false
  for _, k in ipairs(order) do if seen[k] then dup = true end; seen[k] = true end
  check(#order == 8 and not dup, "8 distinct stops")
  check(#R.leg(O, { P(1), P(2) }, 8) == 2, "fewer left than k: all of them")
end

print("scenario: where nearest-neighbour crosses itself, 2-opt untangles it")
do
  -- nearest first goes 1 east, then the far west point, then back east
  local pts = { P(2), P(-3), P(9), P(10) }
  local order = R.leg(O, pts, 4)
  local nn = 2 + 5 + 12 + 1 -- 0->2->-3->9->10
  check(R.length(O, pts, order) < nn, "shorter than nearest-neighbour's " .. nn .. ": " .. R.length(O, pts, order))
end

print("scenario: random sites: never longer than nearest-neighbour, never than the base's nearest-to-home order")
do
  math.randomseed(7)
  local worse = 0
  for _ = 1, 200 do
    local pts = {}
    for i = 1, 10 do pts[i] = P(math.random(-200, 200), math.random(-40, 10), math.random(-200, 200)) end
    local order = R.leg(O, pts, 10)
    local byHome = {}
    for i = 1, 10 do byHome[i] = i end
    table.sort(byHome, function(a, b) return R.dist(O, pts[a]) < R.dist(O, pts[b]) end)
    if R.length(O, pts, order) > R.length(O, pts, byHome) then worse = worse + 1 end
  end
  check(worse == 0, "200 random sets, the route is never longer than home-distance order: " .. worse .. " worse")
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILURE(S)"))
