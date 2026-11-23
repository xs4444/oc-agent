-- 在机器人上执行一组 shell 命令（只读诊断：进程表 / 目录）
--   TOK=$(cat .oc-remote-token)
--   python3 tools/remote_server.py client --base http://127.0.0.1:8765 \
--     --token "$TOK" --lua "$(cat tools/robot_shell.lua)" --wait 200

local remote = dofile("/home/remote_client.lua")
local ROBOT = "84f13777-676d-4c8d-b608-6f5f1346b602"
local MOD = "3272384f-0749-4530-8b60-73eaf963d3ed"
local h, err = remote.connect(ROBOT, {modem=MOD, port=8100, probe_timeout=20})
if not h then
  return "FATAL: connect failed: " .. tostring(err)
end

local cmds = {
  "ls -l /home",
  "cat /home/start_all.lua",
  "cat /home/.shrc",
}

local out = {}
for _, c in ipairs(cmds) do
  local e = h:exec(c, 30)
  local s = tostring(e.out or "")
  if e.offline then s = s .. " [OFFLINE] " .. tostring(e.err) end
  if e.err and not e.offline then s = s .. " [ERR] " .. tostring(e.err) end
  if e.stderr and e.stderr ~= "" then s = s .. " [STDERR] " .. tostring(e.stderr) end
  table.insert(out, "### " .. c .. "\n" .. s)
end
h:close()
return table.concat(out, "\n")
