-- ═══════════════════════════════════════════════════════════════
-- discover.lua — 局域网服务发现（v6 协议）
--
-- 移植来源（2026-11-25，用户要求"参考并作移植"）
-- ─────────────────────────────────────────────────────────────
-- 参考 1: OC 官方 network 软盘
--   src/main/resources/assets/opencomputers/loot/network/data/lib/network.lua
--   - `network.icmp.ping(addr, payload)` 把 compid/pingid/payload 拼进数据串
--   - 应答原样透传 payload（`internal.icmp.handle`）
--   - 用 pingid 递增区分多次 ping 的回复
--   借鉴: pong 携带服务自描述（不只是 "ok"）+ seq 递增
--
-- 参考 2: CoffeeLink_OC-Sockets 的 SDP
--   repos/CoffeeLink_OC-Sockets/src/socket.lua:469-503
--   - `getAllSocketsOnNetwork(timeout)` 广播 SDP_REQUEST，收集 SDP_RESPONSE
--   - SDP_RESPONSE 回 {name, socketType, localPort}，客户端拼上 senderAddress
--   - 返回 {name, type, address, port} 结构
--   借鉴: 字段集与返回结构
--
-- 为什么不直接用它们
-- ─────────────────
-- - OC network 软盘: 完整 TCP/IP 栈（217 行 + 驱动 + ARP + 路由），
--   且 `modem.lua:74` 无分片（超 8192 字节失败），端口固定 1（与 8100 冲突），
--   还需软盘安装。远超服务发现需求。
-- - OC-Sockets: SDP 与整个 socket 库耦合（连接管理 + 协议栈），
--   引入它等于引入整个库。
-- 故只移植设计，不引入依赖。
--
-- 用法（在游戏机/主控机上跑）
-- ──────────────────────────
--   local discover = dofile("/home/discover.lua")
--   local hosts = discover.scan({ timeout = 3 })
--   for _, h in ipairs(hosts) do
--     print(h.addr, h.name, h.type, h.port, h.ver)
--   end
--
--   -- 只要机器人
--   local robots = discover.scan({ timeout = 3, type = "robot" })
-- ═══════════════════════════════════════════════════════════════

local M = {}

local component = require("component")
local event = require("event")
local computer = require("computer")

-- 解析 "key=value;key=value" 形式的 pong 载荷。
-- 借鉴 OC network 的 payload 透传：字段由服务端自描述，客户端不硬编码。
local function parse_kv(payload)
  local out = {}
  if type(payload) ~= "string" then return out end
  for pair in payload:gmatch("[^;]+") do
    local k, v = pair:match("^([^=]+)=(.*)$")
    if k then out[k] = v end
  end
  return out
end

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

-- 扫描局域网内的 v6 守护。
--
-- opts:
--   port     目标端口，默认 8100
--   timeout  收集时长（秒），默认 3
--   modem    指定 modem 地址
--   type     只返回该类型的服务（"robot" / "computer"），可选
--
-- 返回: { {addr, name, type, port, ver, mem, status}, ... }
--       失败返回 nil, err
function M.scan(opts)
  opts = opts or {}
  local port = opts.port or 8100
  local timeout = opts.timeout or 3
  local modem_addr = find_modem(opts.modem)
  if not modem_addr then
    return nil, "no modem component"
  end

  -- open 返回 false 表示端口**已经开着**（不是失败）。
  -- 记录是否由本次调用打开，结束时只关自己开的，避免影响调用方的监听。
  local ok_open, was_opened = pcall(component.invoke, modem_addr, "open", port)
  if not ok_open then
    return nil, "cannot open port " .. port .. ": " .. tostring(was_opened)
  end
  local opened_by_us = (was_opened == true)

  -- 广播探测帧。
  -- 借鉴 OC network 的 pingid：用递增 seq 区分多次扫描的回复，
  -- 避免上一轮迟到的 pong 被误认为本轮结果。
  local seq = (M._seq or 0) + 1
  M._seq = seq
  local frame = string.format("v6|%d|ping|", seq)
  local ok_send, err_send = pcall(component.invoke, modem_addr, "broadcast", port, frame)
  if not ok_send then
    return nil, "broadcast failed: " .. tostring(err_send)
  end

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
      -- 解析 "v6|<id>|pong|<payload>"
      local id, op, payload = msg:match("^v6|(%d+)|([^|]*)|(.*)$")
      -- 只接受本轮 seq 的回复（借鉴 OC network 的 pingid 校验）
      if id and tonumber(id) == seq and op == "pong" then
        seen[from] = true
        local kv = parse_kv(payload)
        local entry = {
          addr = from,
          name = kv.name or "-",
          type = kv.type or "unknown",
          port = tonumber(kv.port) or port,
          ver = kv.ver or "?",
          mem = tonumber(kv.mem),
          status = payload,
        }
        -- 类型过滤（借鉴 SDP 的 socketType 字段用途）
        if not opts.type or entry.type == opts.type then
          hosts[#hosts + 1] = entry
        end
      end
    end
  end

  -- 只关自己开的端口（2026-11-25 review 修正：此前从不关闭）
  if opened_by_us then
    pcall(component.invoke, modem_addr, "close", port)
  end

  return hosts
end

-- 扫描并逐个取完整 info（更慢但信息全）。
-- 需要 client.lua 在同一目录（dofile 加载）。
function M.scan_info(opts)
  opts = opts or {}
  local hosts, err = M.scan(opts)
  if not hosts then return nil, err end

  -- client.lua 与本文件同目录部署时用相对路径；否则调用方传 opts.client_path
  local client_path = opts.client_path or "/home/client.lua"
  local ok_load, remote = pcall(dofile, client_path)
  if not ok_load or type(remote) ~= "table" or not remote.connect then
    -- 没有 client.lua 就只返回 scan 的结果，不报错
    return hosts
  end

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
