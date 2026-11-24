-- ═══════════════════════════════════════════════════════════════
-- ocremote.clock — 墙钟辅助
--
-- 为什么单独成模块（2026-11-24 内聚审计）：
--   `computer.uptime()` 的包装此前散落在 remote_host.lua /
--   remote_client.lua / src/agent/patch.lua 三处，各自 pcall 兜底，
--   且**回退链不一致**（agent 有 realTime 回退，ocremote 没有）。
--
-- ★ 硬规则（docs/REMOTE_PROTOCOL.md §8 实证坑清单）：
--   所有 deadline 必须用**墙钟**，**绝不可用 os.clock()** ——
--   它是 CPU 时间。等回复时线程挂起、CPU 时间不走 → deadline
--   永不触发 → 探测线程永久挂起（c110 事故：机器人没电，主控侧
--   探测线程挂死到世界重载）。
--
-- 回退链（与 src/agent/patch.lua 逐字一致，勿分叉）：
--   computer.uptime()  → 游戏世界墙钟（Machine.upTime，世界暂停不走）
--   computer.realTime() → GTNH 新增真实墙钟（世界暂停也走）
--   os.clock()          → CPU 时间（仅测试环境兜底）
--
-- 部署形态：由 scripts/build_ocremote.py 内联进单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

local NOW = nil

local function resolve_now()
  local ok_c, comp = pcall(require, "computer")
  if ok_c and comp and comp.uptime then
    return function() return comp.uptime() end
  end
  if ok_c and comp and comp.realTime then
    return function() return comp.realTime() end
  end
  return os.clock
end

-- 墙钟秒数（浮点）。首次调用时解析一次并缓存。
function M.now()
  if not NOW then NOW = resolve_now() end
  return NOW()
end

-- 是否已过 deadline（now() >= deadline）
function M.expired(deadline)
  return M.now() >= deadline
end

-- 剩余秒数（可为负）
function M.remaining(deadline)
  return deadline - M.now()
end

return M
