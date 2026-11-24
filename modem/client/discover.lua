-- 主机发现原型：广播扫描局域网内所有 v6 守护
--
-- 原理：向 8100 端口广播 "v6|<id>|ping|"，收集所有回复。
-- 每个守护回 "v6|<id>|pong|ok"，从 modem_message 的 from 字段拿到地址。
--
-- 用法（在游戏机/主控机上跑）：
--   local discover = require("discover")
--   local hosts = discover.scan({ timeout = 3 })
--   for _, h in ipairs(hosts) do print(h.addr, h.host) end

local M = {}

local component = require("component")
local event = require("event")
local computer = require("computer")

local function find_modem(want)
  if want then
    local ok, ctype = pcall(component.type, want)
    if ok and ctype == "modem" then return want end
    return nil
  end
  for addr, ctype in component.list("modem") do
    return addr
  end
  return nil
end

-- 扫描局域网内的 v6 守护
-- opts:
--   port     目标端口，默认 8100
--   timeout  收集时长（秒），默认 3
--   modem    指定 modem 地址
--   token    若守护需要认证，提供 token（会逐个尝试 auth）
-- 返回: { {addr=..., host=..., info=...}, ... }
function M.scan(opts)
  opts = opts or {}
  local port = opts.port or 8100
  local timeout = opts.timeout or 3
  local modem_addr = find_modem(opts.modem)
  if not modem_addr then
    return nil, "no modem component"
  end

  local ok_open, err = pcall(component.invoke, modem_addr, "open", port)
  if not ok_open then
    return nil, "cannot open port " .. port .. ": " .. tostring(err)
  end

  -- 广播探测帧。用固定 id=1，各守护会原样回带。
  local probe_id = 1
  local frame = string.format("v6|%d|ping|", probe_id)
  local ok_send, err_send = pcall(component.invoke, modem_addr, "broadcast", port, frame)
  if not ok_send then
    return nil, "broadcast failed: " .. tostring(err_send)
  end

  -- 收集回复
  local seen = {}
  local hosts = {}
  local deadline = computer.uptime() + timeout

  while true do
    local remain = deadline - computer.uptime()
    if remain <= 0 then break end
    local ev = table.pack(event.pull(remain, "modem_message"))
    if ev.n == 0 or ev[1] ~= "modem_message" then break end
    -- modem_message: localAddr, remoteAddr, port, distance, message
    local from = ev[3]
    local rport = ev[4]
    local msg = ev[6]
    if rport == port and type(msg) == "string" and not seen[from] then
      -- 解析 "v6|<id>|pong|<status>"
      local id, op, payload = msg:match("^v6|(%d+)|([^|]*)|(.*)$")
      if id and op == "pong" then
        seen[from] = true
        table.insert(hosts, {
          addr = from,
          status = payload,
          port = port,
        })
      end
    end
  end

  return hosts
end

-- 扫描并逐个取 info（更慢但信息全）
function M.scan_info(opts)
  opts = opts or {}
  local hosts, err = M.scan(opts)
  if not hosts then return nil, err end

  local remote = require("remote_client")
  for _, h in ipairs(hosts) do
    local handle, cerr = remote.connect(h.addr, {
      port = h.port,
      modem = opts.modem,
      token = opts.token,
      probe_timeout = 3,
    })
    if handle then
      local info = handle:info()
      if info and info.ok then
        h.host = info.info and info.info.host
        h.info = info.info
      end
      handle:close()
    else
      h.connect_error = cerr
    end
  end
  return hosts
end

return M
