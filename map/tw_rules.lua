-- 台灣白牌機車（250cc 以下，本車 150cc）規則。接在 Valhalla 原版 graph.lua 後面使用。
local TW_CC = 150

local function tw_hit(op, num)
  if op == ">=" then return TW_CC >= num end
  if op == ">" then return TW_CC > num end
  if op == "<=" then return TW_CC <= num end
  return TW_CC < num
end

-- "no"＝這台不能走、"yes"＝明確可以走、nil＝和排氣量無關
local function tw_cc_rule(v)
  if v == nil then return nil end
  v = string.lower(v)
  if not (string.find(v, "cc", 1, true) or string.find(v, "displacement", 1, true)) then return nil end
  local op, num = string.match(v, "([<>]=?)%s*(%d+)")
  if op == nil then return nil end
  local hit = tw_hit(op, tonumber(num))
  local verb = string.match(v, "^%s*(%a+)%s*@")
  if verb == "no" then
    if hit then return "no" else return nil end
  end
  if hit then return "yes" else return "no" end
end

local function tw_has(s, list)
  for _, w in ipairs(list) do
    if string.find(s, w, 1, true) then return true end
  end
  return false
end

local TW_FAST = { "快速道路", "快速公路", "高架道路" }
local TW_SIDE = { "側車", "平面", "便道", "輔道", "慢車" }

function tw_scooter(kv)
  local hw = kv["highway"]
  if hw == nil then return end
  local tag = kv["motorcycle"]
  local small = tw_cc_rule(kv["motorcycle:conditional"]) or tw_cc_rule(tag)
  local ban = false
  if hw == "motorway" or hw == "motorway_link" then
    ban = true
  elseif small == "no" then
    ban = true
  elseif small == "yes" then
    kv["motorcycle"] = "yes"
  elseif kv["motorroad"] == "yes" then
    ban = true
  elseif tag ~= "yes" and tag ~= "designated" then
    local name = kv["name"] or ""
    ban = tw_has(name, TW_FAST) and not tw_has(name, TW_SIDE)
  end
  if ban then
    kv["motorcycle"] = "no"
    kv["motorcycle:forward"] = nil
    kv["motorcycle:backward"] = nil
  end
  if ban or small then kv["motorcycle:conditional"] = nil end
end

local tw_orig_ways_proc = ways_proc
function ways_proc(kv, nokeys)
  if nokeys ~= 0 then tw_scooter(kv) end
  return tw_orig_ways_proc(kv, nokeys)
end
