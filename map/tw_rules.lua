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

-- 分時段禁行（例如忠孝西路 06:00-23:00）：離線不看時間，一律當成禁行
local function tw_time_ban(v)
  return v ~= nil and string.match(string.lower(v), "^%s*no%s*@") ~= nil and string.find(v, "%d%d:%d%d") ~= nil
end

local function tw_has(s, list)
  for _, w in ipairs(list) do
    if string.find(s, w, 1, true) then return true end
  end
  return false
end

local TW_FAST = { "快速道路", "快速公路", "高架道路", "環快" }
local TW_SIDE = { "側車", "平面", "便道", "輔道", "慢車" }

local TW_BUS = { "公車專用", "客車專用", "客運專用", "客運車專用", "巴士專用", "計程車專用", "接客專用", "下客專用", "洗車專用" }   -- 名稱就寫明不是給機車走的
local TW_LANE = { "機車道", "機慢車", "機車專用", "機踏車" }

function tw_scooter(kv)
  local hw = kv["highway"]
  if hw == nil then return end
  if kv["tw_deck"] == "soft" or kv["tw_deck"] == "side" then
    -- 旁邊就有機車道或同名慢車道的主線：圖上的機車道常有斷點，所以不擋死，改成「要多花成本」
    -- （借用收費道路的標記；台灣只有國道收費，機車本來就不能走。搭配 use_tolls=0）
    kv["motorcycle"], kv["toll"] = "designated", "yes"
    if kv["tw_deck"] == "soft" then kv["maxspeed"] = "30" end   -- 橋：機車道的入口常和主線不同，再多避開一點
    kv["motorcycle:conditional"], kv["motorroad"] = nil, nil
    return
  end
  local tag, name = kv["motorcycle"], kv["name"] or ""
  local mp = kv["moped"] or kv["mofa"]          -- 台灣的圖常用 moped 表示一般機車
  if mp and string.find(mp, "|", 1, true) then mp = nil end
  local small = tw_cc_rule(kv["motorcycle:conditional"]) or tw_cc_rule(tag)
  local ban, allow = false, false
  if hw == "motorway" or hw == "motorway_link" then
    ban = true
  elseif mp == "designated" or mp == "yes" then
    allow = true                                 -- 機慢車道常標 motorcycle=no（禁大型重機）＋ moped=designated
  elseif small == "yes" then
    allow = true
  elseif small == "no" or mp == "no" or kv["motorroad"] == "yes" or tw_time_ban(kv["motorcycle:conditional"]) then
    ban = true
  elseif tw_has(name, TW_BUS) and not tw_has(name, { "機車", "機慢車" }) then
    ban = true
  elseif tag == nil and tw_has(name, TW_LANE) then
    allow = true                                 -- 名稱是機車道，但只標 vehicle=no
  elseif tag ~= "designated" then
    -- 快速公路、市區快速道路（trunk）只有標明機車專用才放行；標 yes 的多半是指大型重機
    ban = hw == "trunk" or hw == "trunk_link" or (tw_has(name, TW_FAST) and not tw_has(name, TW_SIDE))
  end
  local car = kv["motorcar"] or kv["motor_vehicle"] or kv["vehicle"]
  if not ban and kv["service"] == nil and kv["access"] ~= "private"
     and (tw_has(name, TW_LANE) or (car == "no" and (mp == "designated" or mp == "yes" or tag == "designated" or tag == "yes")))
     and (hw == "service" or hw == "unclassified" or hw == "residential" or hw == "living_street") then
    kv["highway"] = "tertiary"                   -- 機車道常畫成 service，速度會被低估，改用一般道路計算
    if kv["maxspeed"] == nil then kv["maxspeed"] = "40" end
  end
  if ban or allow then
    kv["motorcycle"] = ban and "no" or "designated"
    kv["motorcycle:forward"] = nil
    kv["motorcycle:backward"] = nil
    kv["motorcycle:conditional"] = nil
  end
end

local tw_orig_ways_proc = ways_proc
function ways_proc(kv, nokeys)
  if nokeys ~= 0 then tw_scooter(kv) end
  return tw_orig_ways_proc(kv, nokeys)
end
