-- BeeMasterXXL 16+4 布局摆放（自定义，不使用金刚杵）
--
-- 坐标依据 vendor/BeeMasterXXL/apiary.lua:37-38：
--   蜂箱位 apiaryLocationList     16 个（下标 = config.apiary 下标）
--   WA 位   worldAcceleratorLocationList 4 个，恰好是 4 个菱形蜂箱群的正中心
-- 1 号位 (1,1) 按用户要求**故意留空**，用作坐标系原点标记。
--
-- 用法（改下面的 MODE / THETA 后运行）：
--   TOK=$(cat .oc-remote-token)
--   python3 tools/remote_server.py client --base http://127.0.0.1:8765 \
--     --token "$TOK" --lua "$(cat tools/place_layout.lua)" --wait 900
--
-- MODE  = "one"  ：只摆 PROBE_INDEX 指定的那一个蜂箱（用于核对坐标系/左右手）
-- MODE  = "full" ：摆 2..16 号蜂箱（15 个）+ 4 个 WA（已占的格子自动跳过）
-- THETA = 机器人**实际朝向**相对假定 direction={x=0,z=-1}（bot.lua:83 硬编码，
--         无法探测）的顺时针 90° 数（0..3）。实测后填入。
--
-- 目标 (x,z) 是"假定坐标系"里的坐标；实际下发的移动指令会做 rotate(x,z,-THETA)。
-- 目标格若已有方块则跳过（不报错），便于探针留下的那一块直接复用。

local MODE  = "one"
local PROBE_INDEX = 2
-- 实测基准（2026-09-28）：机器人停在充电器上，绝对位置 (-88, 52, 70)；
-- 以 THETA=0 下指令 (0,2)（2 号位）时，蜂箱落在绝对 (-86, 52, 70)，即相对原点 Δ(+2,0)。
-- 说明机器人实际朝向 = 西(-X)，故 THETA = 3。
-- 世界坐标换算（已含 THETA=3）：世界X = -88 - x，世界Z = 70 + z，蜂箱/WA 都在 y=52。
local THETA = 0

local remote = dofile("/home/remote_client.lua")
local ROBOT = "84f13777-676d-4c8d-b608-6f5f1346b602"
local MOD = "3272384f-0749-4530-8b60-73eaf963d3ed"
local h, err = remote.connect(ROBOT, {modem=MOD, port=8100, probe_timeout=20})
if not h then
  return "FATAL: connect failed: " .. tostring(err)
end

local code = [==[
package.path = "/home/beemaster/?.lua;" .. package.path

local MODE  = "__MODE__"
local PROBE_INDEX = __PROBE_INDEX__
local THETA = __THETA__

local APIARY = {name = "Forestry:apiculture", damage = 0}
local WA     = {name = "gregtech:gt.blockmachines", damage = 11103}
local APIARY_POS = {
  [1]={1,1},[2]={0,2},[3]={1,3},[4]={2,2},
  [5]={2,3},[6]={1,4},[7]={2,5},[8]={3,4},
  [9]={4,2},[10]={3,3},[11]={4,4},[12]={5,3},
  [13]={3,0},[14]={2,1},[15]={3,2},[16]={4,1},
}
local WA_POS = {[1]={1,2},[2]={2,4},[3]={4,3},[4]={3,1}}

local component = require("component")
local computer = require("computer")
local robot = require("robot")
local ic = component.inventory_controller
local upgrade_me = component.upgrade_me
local database = component.database

-- 0) 安全阀：包住原始移动函数（bot.lua:84 会捕获它们）。
--    这样撞墙只会报错，不会像 mod 的 `while not f() do os.sleep(0) end` 那样永久挂起。
local MOVE_TIMEOUT = 6
local function guard(name, raw)
  return function(...)
    local deadline = computer.uptime() + MOVE_TIMEOUT
    while not raw(...) do
      if computer.uptime() > deadline then
        error("MOVE_BLOCKED " .. name .. " (>" .. MOVE_TIMEOUT .. "s)", 2)
      end
      os.sleep(0)
    end
    return true
  end
end
robot.forward = guard("forward", robot.forward)
robot.back    = guard("back",    robot.back)
robot.up      = guard("up",      robot.up)
robot.down    = guard("down",    robot.down)

-- 1) 起点校验（bot.lua 假定起点就是充电器正上方）
local down = ic.getInventoryName(0)
if down ~= "tile.oc.charger" then
  print("ABORT: 机器人不在充电器上，下方=" .. tostring(down))
  return
end

local bot = require("bot")   -- 载入后 position={0,1,0} direction={0,-1}；此刻物品栏应为空
print("START MODE=" .. MODE .. " THETA=" .. tostring(THETA) .. " charger_ok")

-- 2) 原始接口工具（绕开 bot.inventory 缓存竞态）
local size = robot.inventorySize()
local function scan(filter)
  local n, first = 0, nil
  for i = 1, size do
    local s = ic.getStackInInternalSlot(i)
    if s and s.name == filter.name and (not filter.damage or s.damage == filter.damage) then
      n = n + (s.size or 0)
      first = first or i
    end
  end
  return n, first
end
local function emptySlot()
  for i = 1, size do
    if not ic.getStackInInternalSlot(i) then return i end
  end
end

-- 3) 从 ME 取货：轮询原始接口，超时即报错，绝不无限循环
local function pull(filter, want)
  local have = scan(filter)
  if have >= want then return have end
  local net = upgrade_me.getItemsInNetwork(filter)
  if not net then error("ME 不可达（getItemsInNetwork 返回 nil）") end
  if not net[1] then
    error("ME 无此物: " .. filter.name .. " dmg=" .. tostring(filter.damage))
  end
  local avail = 0
  for _, s in ipairs(net) do avail = avail + (s.size or 0) end
  if avail < want then
    error(string.format("ME 储量不足 %s: 需 %d 有 %d", filter.name, want, avail))
  end
  if not emptySlot() then error("物品栏无空槽") end
  database.clear(1)
  upgrade_me.store(filter, database.address, 1)
  if not database.get(1) then error("database 写入失败") end
  upgrade_me.requestItems(database.address, 1, want - have)
  local deadline = computer.uptime() + 30
  while computer.uptime() < deadline do
    os.sleep(0.25)
    have = scan(filter)
    if have >= want then return have end
  end
  error(string.format("取货超时 %s: %d/%d", filter.name, have, want))
end

-- 4) 旋转校正
local function rotate(x, z, n)
  n = ((n % 4) + 4) % 4
  if n == 1 then return z, -x end
  if n == 2 then return -x, -z end
  if n == 3 then return -z, x end
  return x, z
end

-- 放置一个：先到位再看是否已占（已占则跳过，不消耗物品），空位才按需取 1 个
-- 返回 "placed" / "skipped"
local function placeAt(filter, x, z, label)
  local cx, cz = rotate(x, z, -THETA)
  bot.moveYTo(2)
  bot.moveXZTo(cx, cz)
  if robot.detectDown() then
    print(string.format("  SKIP %s 目标(%d,%d) 指令(%d,%d) 已有方块", label, x, z, cx, cz))
    return "skipped"
  end
  pull(filter, 1)
  local slot = select(2, scan(filter))
  if not slot then error("没有可放置的 " .. label) end
  robot.select(slot)
  local ok = robot.placeDown()
  print(string.format("  place %s 目标(%d,%d) 指令(%d,%d) -> %s", label, x, z, cx, cz, tostring(ok)))
  if not ok then error("placeDown 失败: " .. label) end
  return "placed"
end

local function goHome()
  local ok, e = pcall(function()
    bot.moveYTo(2)
    bot.moveXZTo(0, 0)
    bot.moveYTo(1)
  end)
  print("HOME " .. (ok and "ok" or ("fail: " .. tostring(e))))
end

-- 5) 执行
if MODE == "one" then
  local p = APIARY_POS[PROBE_INDEX]
  if not p then error("PROBE_INDEX 非法: " .. tostring(PROBE_INDEX)) end
  local ok, e = pcall(placeAt, APIARY, p[1], p[2], "蜂箱" .. PROBE_INDEX)
  if not ok then
    print("PROBE_FAIL " .. tostring(e))
  else
    print("PROBE_OK 序号" .. PROBE_INDEX .. " 目标(" .. p[1] .. "," .. p[2] .. ") 已处理")
  end
elseif MODE == "audit" then
  -- 逐个走到目标格正上方，报告下方是否有方块（核查用，不放置、不破坏）
  local function check(label, x, z)
    local cx, cz = rotate(x, z, -THETA)
    local ok, e = pcall(function()
      bot.moveYTo(2)
      bot.moveXZTo(cx, cz)
    end)
    if not ok then
      print(string.format("AUDIT %s 目标(%d,%d) 指令(%d,%d) MOVE_FAIL %s",
        label, x, z, cx, cz, tostring(e)))
      return
    end
    local found, name = robot.detectDown()
    print(string.format("AUDIT %s 目标(%d,%d) 指令(%d,%d) 下方=%s name=%s",
      label, x, z, cx, cz, tostring(found), tostring(name)))
  end
  for i = 1, 16 do
    local p = APIARY_POS[i]
    check("蜂箱" .. i, p[1], p[2])
  end
  for g = 1, 4 do
    local p = WA_POS[g]
    check("WA" .. g, p[1], p[2])
  end
  -- 首次探针（THETA=0）的落点：世界 (-86,52,70) ⇔ 原始指令 (0,2) ⇔ 表坐标 (-2,0)
  check("残留?", -2, 0)
else
  local function netCount(filter)
    local ok, net = pcall(upgrade_me.getItemsInNetwork, filter)
    if not ok or not net then return "?" end
    local n = 0
    for _, s in ipairs(net) do n = n + (s.size or 0) end
    return n
  end
  print("手上 蜂箱=" .. scan(APIARY) .. " WA=" .. scan(WA) ..
        " | ME 蜂箱=" .. netCount(APIARY) .. " WA=" .. netCount(WA))
  -- 按 (z,x) 排序，少来回横跳
  local order = {}
  for i = 2, 16 do table.insert(order, i) end
  table.sort(order, function(a, b)
    local pa, pb = APIARY_POS[a], APIARY_POS[b]
    if pa[2] ~= pb[2] then return pa[2] < pb[2] end
    return pa[1] < pb[1]
  end)
  local done = 0
  for _, i in ipairs(order) do
    local p = APIARY_POS[i]
    local ok, e = pcall(placeAt, APIARY, p[1], p[2], "蜂箱" .. i)
    if not ok then print("FAIL 蜂箱" .. i .. ": " .. tostring(e)) break end
    done = done + 1
  end
  print("APIARY_DONE " .. done .. "/15")
  if done == 15 then
    for g = 1, 4 do
      local p = WA_POS[g]
      local ok, e = pcall(placeAt, WA, p[1], p[2], "WA" .. g)
      if not ok then print("FAIL WA" .. g .. ": " .. tostring(e)) break end
    end
  end
  -- 剩余物品送回 ME
  for _, f in ipairs({APIARY, WA}) do
    local n, slot = scan(f)
    if n > 0 and slot then
      local ok, e = pcall(function()
        robot.select(slot)
        upgrade_me.sendItems()
        os.sleep(1)
      end)
      print("RETURN " .. f.name .. " 剩余 " .. n .. " -> " .. (ok and "ok" or tostring(e)))
    end
  end
  print("REMAIN_APIARY=" .. scan(APIARY) .. " REMAIN_WA=" .. scan(WA))
end
goHome()
print("ALL_DONE")
]==]

code = code:gsub("__MODE__", MODE)
code = code:gsub("__THETA__", tostring(THETA))
code = code:gsub("__PROBE_INDEX__", tostring(PROBE_INDEX))

local w = h:write("/home/place_layout.lua", code, 20)
if not w.ok then
  h:close()
  return "WRITE FAILED: " .. tostring(w.err)
end
local e = h:exec("lua /home/place_layout.lua", 900)
h:delete("/home/place_layout.lua", 10)
h:close()
if e.offline then return "ROBOT OFFLINE: " .. tostring(e.err) end
local out = tostring(e.out or "")
if e.stderr and e.stderr ~= "" then out = out .. "\n[STDERR] " .. e.stderr end
if e.err then out = out .. "\n[ERR] " .. e.err end
return out
