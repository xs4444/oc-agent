-- 只读状态探针：电量 / 下方 / 六面 / ME 里的蜂箱与 WA 数量
--   不移动、不 require("bot")（避免装充电定时器、避免踩持久化的代理绑定）
local remote = dofile("/home/remote_client.lua")
local ROBOT = "84f13777-676d-4c8d-b608-6f5f1346b602"
local MOD = "3272384f-0749-4530-8b60-73eaf963d3ed"
local h, err = remote.connect(ROBOT, {modem=MOD, port=8100, probe_timeout=20})
if not h then
  return "FATAL: connect failed: " .. tostring(err)
end

local code = [==[
local component = require("component")
local computer = require("computer")
local robot = require("robot")
local ic = component.inventory_controller
local upgrade_me = component.upgrade_me

print("ENERGY=" .. math.floor(computer.energy()) .. "/" .. math.floor(computer.maxEnergy()))
print("DOWN=" .. tostring(ic.getInventoryName(0)))
print("ME_LINKED=" .. tostring(upgrade_me.isLinked()))

local okSides, sides = pcall(require, "sides")
if okSides and type(sides) == "table" then
  local names = {"down", "up", "north", "south", "west", "east"}
  for _, n in ipairs(names) do
    local f, k = robot.detect(sides[n])
    print("SIDE " .. n .. " -> " .. tostring(f) .. " " .. tostring(k))
  end
end

-- 机器人手上
local n = 0
for i = 1, robot.inventorySize() do
  local s = ic.getStackInInternalSlot(i)
  if s then
    n = n + 1
    print(string.format("SLOT %2d %s dmg=%s x%s", i, tostring(s.name), tostring(s.damage), tostring(s.size)))
  end
end
if n == 0 then print("INV empty") end

local function summ(filter)
  local ok, t = pcall(upgrade_me.getItemsInNetwork, filter)
  if not ok then return "ERROR: " .. tostring(t) end
  if not t then return "nil (超出ME范围)" end
  local c = 0
  for _, s in ipairs(t) do c = c + (s.size or 0) end
  return "stacks=" .. #t .. " total=" .. c
end
print("ME_蜂箱_dmg0    = " .. summ({name = "Forestry:apiculture", damage = 0}))
print("ME_WA_dmg11103  = " .. summ({name = "gregtech:gt.blockmachines", damage = 11103}))
print("ME_金刚杵        = " .. summ({name = "gregtech:gt.Tool_Vajra"}))
print("PROBE_DONE")
]==]

local w = h:write("/home/state_probe.lua", code, 20)
if not w.ok then
  h:close()
  return "WRITE FAILED: " .. tostring(w.err)
end
local e = h:exec("lua /home/state_probe.lua", 120)
h:delete("/home/state_probe.lua", 10)
h:close()
if e.offline then return "ROBOT OFFLINE: " .. tostring(e.err) end
local out = tostring(e.out or "")
if e.stderr and e.stderr ~= "" then out = out .. "\n[STDERR] " .. e.stderr end
if e.err then out = out .. "\n[ERR] " .. e.err end
return out
