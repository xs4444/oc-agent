-- 环境诊断：机器人周围六面（按世界方向）+ 单步移动能力测试
-- 只探测/单步，不放置、不破坏。用于查清 audit 里 MOVE_BLOCKED forward 的原因。
--
--   TOK=$(cat .oc-remote-token)
--   python3 tools/remote_server.py client --base http://127.0.0.1:8765 \
--     --token "$TOK" --lua "$(cat tools/check_env.lua)" --wait 200

local remote = dofile("/home/remote_client.lua")
local ROBOT = "84f13777-676d-4c8d-b608-6f5f1346b602"
local MOD = "3272384f-0749-4530-8b60-73eaf963d3ed"
local h, err = remote.connect(ROBOT, {modem=MOD, port=8100, probe_timeout=20})
if not h then
  return "FATAL: connect failed: " .. tostring(err)
end

local code = [==[
package.path = "/home/beemaster/?.lua;" .. package.path

local component = require("component")
local robot = require("robot")
local ic = component.inventory_controller

local okSides, sides = pcall(require, "sides")
local names = {"down", "up", "north", "south", "west", "east"}

local function dump(tag)
  if okSides and type(sides) == "table" then
    for _, n in ipairs(names) do
      local id = sides[n]
      if id then
        local f, nm = robot.detect(id)
        print(string.format("%s SIDE %-5s(id=%s) -> %s %s", tag, n, tostring(id), tostring(f), tostring(nm)))
      end
    end
  else
    for id = 0, 5 do
      local f, nm = robot.detect(id)
      print(string.format("%s SIDE id=%s -> %s %s", tag, tostring(id), tostring(f), tostring(nm)))
    end
  end
end

print("sides_lib=" .. tostring(okSides))
print("DOWN_NOW=" .. tostring(ic.getInventoryName(0)))
dump("Y1")

local up = robot.up()
print("STEP_UP=" .. tostring(up))
print("DOWN_AFTER_UP=" .. tostring(ic.getInventoryName(0)))
dump("Y2")

local fwd = robot.forward()
print("STEP_FWD=" .. tostring(fwd))
if fwd then
  print("STEP_BACK=" .. tostring(robot.back()))
end

local dn = robot.down()
print("STEP_DOWN=" .. tostring(dn))
if dn then
  print("STEP_UP2=" .. tostring(robot.up()))
end

print("DOWN_FINAL=" .. tostring(ic.getInventoryName(0)))
print("ENV_DONE")
]==]

local w = h:write("/home/check_env.lua", code, 20)
if not w.ok then
  h:close()
  return "WRITE FAILED: " .. tostring(w.err)
end
local e = h:exec("lua /home/check_env.lua", 200)
h:delete("/home/check_env.lua", 10)
h:close()
if e.offline then return "ROBOT OFFLINE: " .. tostring(e.err) end
local out = tostring(e.out or "")
if e.stderr and e.stderr ~= "" then out = out .. "\n[STDERR] " .. e.stderr end
if e.err then out = out .. "\n[ERR] " .. e.err end
return out
