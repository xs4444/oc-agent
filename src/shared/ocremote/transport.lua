-- ═══════════════════════════════════════════════════════════════
-- ocremote.transport — 传输层参数（把物理约束从协议层剥离）
--
-- 为什么需要（2026-11-25 架构审计）：
--   此前 `CHUNK = 3800` / `send_reply` 的 8000 截断 / `MAX_WRITE_SIZE`
--   等常量**硬编码**在协议代码里，且注释写明"为 modem 算的"。这是
--   **传输层约束泄漏到协议层** —— 换传输（如 internet 卡 + 隧道）就必须
--   改协议代码。
--
--   分层应该是：
--     协议层：信封 v6|id|op|payload、转义、消息 ID  —— 与传输无关
--     传输层：chunk_size / max_frame / 并发数      —— 随传输而变
--
-- ★ 关键区分：哪些限制来自**传输**，哪些来自**内存**
--   | 常量              | 来源          | 换传输会变吗 |
--   |-------------------|---------------|--------------|
--   | chunk_size        | 传输单包      | ✅ 会变      |
--   | max_frame         | 传输单帧      | ✅ 会变      |
--   | max_file          | 内存 + 磁盘   | ⚠️ 部分      |
--   | max_transfers     | 内存          | ❌ 不会      |
--   | max_execs         | 内存 + CPU    | ❌ 不会      |
--   | exec_output_max   | 磁盘          | ❌ 不会      |
--
--   所以本模块同时接受**传输类型**和**可用内存/磁盘**两个维度。
--
-- 部署形态：由 scripts/build_ocremote.py 内联进单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- ── 传输 profile ────────────────────────────────────────────────
--
-- modem 的 3800 是怎么来的（实证，勿随意改）：
--   OC `NetworkCard` 单包上限 8192 字节。payload 里的 `|` 和 `\` 要转义
--   （最坏 2x 膨胀），故 chunk_size 必须满足：
--       2 * chunk_size + 信封(约 34B) <= 8192
--   ->  chunk_size <= 4079，取 3800 留余量。
--   真机实测安全边界：转义后 8001 码元 OK / 8021 截断。
--   ⚠ 历史教训（2026-09-15）：7000 字节的 '|' 经 write_chunk 发送，
--     服务端只收到 3991B —— 静默截断，且 size 校验查不出。
--
-- tcp（internet 卡 + 隧道）没有单包限制，TCP 协议栈自动分片。但：
--   1. OC 的 internet 卡只能**主动外联**（internet.request），不能 listen，
--      所以 tcp 模式必须配合外部控制服务器（long-poll 或请求-响应）。
--   2. 单帧过大时，OC 的 Lua 侧拼字符串会吃内存，故仍设 64KB 上限。
M.profiles = {
  modem = {
    chunk_size = 3800,        -- 单块原始字节（转义后 <=7600 码元）
    max_frame = 8000,         -- 单帧 payload 上限（信封 + 转义余量）
    gap_timeout = 120,        -- 分块间隙超时（秒）
  },
  tcp = {
    chunk_size = 65536,       -- TCP 无单包限制，取 64KB 平衡内存
    max_frame = 1048576,      -- 1MB
    gap_timeout = 60,         -- TCP 有连接状态，超时可短
  },
}

-- ── 内存相关基线（与传输无关，按可用内存缩放）────────────────────
--
-- 基线按 1MB 机器定（最保守）。内存更大时按倍数放宽。
local MEM_BASE = 1048576  -- 1MB：所有 memory_* 常量按此标定

M.base = {
  -- 1MB 机器上：单文件 1MB、并发 4、exec 输出 256KB
  max_file = 1048576,
  max_transfers = 4,
  max_execs = 4,
  exec_output_max = 262144,
  lua_max_bytes = 262144,   -- lua 脚本上限的绝对帽（freeMemory/8 之外）
}

-- 计算当前机器的传输参数。
--
-- opts:
--   kind      "modem" | "tcp"（默认 modem）
--   free_mem  可用内存字节数（不传则不缩放）
--   free_disk 可用磁盘字节数（不传则不缩放）
--
-- 返回一个 table，含 chunk_size / max_frame / gap_timeout /
-- max_file / max_transfers / max_execs / exec_output_max / lua_max_bytes。
function M.resolve(opts)
  opts = opts or {}
  local kind = opts.kind or "modem"
  local prof = M.profiles[kind] or M.profiles.modem

  local t = {
    kind = kind,
    chunk_size = prof.chunk_size,
    max_frame = prof.max_frame,
    gap_timeout = prof.gap_timeout,
    max_file = M.base.max_file,
    max_transfers = M.base.max_transfers,
    max_execs = M.base.max_execs,
    exec_output_max = M.base.exec_output_max,
    lua_max_bytes = M.base.lua_max_bytes,
  }

  local mem = tonumber(opts.free_mem) or 0
  if mem > 0 then
    -- 内存倍数：1MB → 1x，2MB → 2x，4MB → 4x（上限 8x 防呆）
    local mult = mem / MEM_BASE
    if mult < 1 then mult = 1 end
    if mult > 8 then mult = 8 end

    t.max_file = math.floor(M.base.max_file * mult)
    -- 并发数按 sqrt 缩放：并发吃的是"每路的状态"，不是线性
    local sq = math.sqrt(mult)
    t.max_transfers = math.max(2, math.floor(M.base.max_transfers * sq))
    t.max_execs = math.max(2, math.floor(M.base.max_execs * sq))
    t.exec_output_max = math.floor(M.base.exec_output_max * mult)
    t.lua_max_bytes = math.floor(M.base.lua_max_bytes * mult)
  end

  -- 磁盘约束：任何单个文件/输出都不能超过可用磁盘的一半，
  -- 否则一次操作就能把盘写满（守护心跳就没地方写了）。
  local disk = tonumber(opts.free_disk) or 0
  if disk > 0 then
    local half = math.floor(disk / 2)
    if t.max_file > half then t.max_file = half end
    if t.exec_output_max > half then t.exec_output_max = half end
  end

  return t
end

-- 从运行时环境探测（host/client 启动时调一次）。
-- 返回 M.resolve({kind=..., free_mem=..., free_disk=...})，探测失败则用基线。
function M.detect(opts)
  opts = opts or {}
  local free_mem, free_disk = 0, 0

  local ok_c, comp = pcall(require, "computer")
  if ok_c and comp and comp.freeMemory then
    local ok_m, m = pcall(comp.freeMemory)
    if ok_m and type(m) == "number" then free_mem = m end
  end

  local ok_fs, fs = pcall(require, "filesystem")
  if ok_fs and fs and fs.spaceAvailable then
    local dir = opts.dir or "/home"
    local ok_d, d = pcall(fs.spaceAvailable, dir)
    if ok_d and type(d) == "number" then free_disk = d end
  end

  local t = M.resolve({
    kind = opts.kind or "modem",
    free_mem = free_mem,
    free_disk = free_disk,
  })
  t.free_mem = free_mem
  t.free_disk = free_disk
  return t
end

return M
