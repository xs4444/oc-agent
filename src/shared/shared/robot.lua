-- ═══════════════════════════════════════════════════════════════
-- shared.robot — 机器人语义化 API（`lua` op 里注入为 `robot_api`）
--
-- 为什么需要（2026-11-25）：
--   `lua` op 已经能跑任意脚本，但脚本里只能用 OC 的**裸组件方法**：
--     robot.forward()        -- 返回 true 或 (nil, "blocked by stone")
--     robot.detect()         -- 返回 (bool, "minecraft:stone")
--     robot.position()       -- ❌ 不存在！位置要导航升级卡
--   写"走 10 格，遇石就挖"要自己处理返回值、自己判断、自己重试。
--
--   本模块把这些包成语义化调用：
--     robot_api.move({forward = 10, dig = true})
--     robot_api.state()      -- 一次拿全：位置/朝向/燃料/背包/血量
--
-- ★ API 依据（repos/opencomputers 源码实证，非记忆）：
--   - `robot.lua`（OpenOS 库）：
--     src/main/resources/assets/opencomputers/lua/component/robot/lib/robot.lua
--     函数清单：name/level/getLightColor/setLightColor/detect{,Up,Down}/
--     inventorySize/select/count/space/compareTo/transferTo/compare{,Up,Down}/
--     drop{,Up,Down}/place{,Up,Down}/suck{,Up,Down}/durability/swing{,Up,Down}/
--     use{,Up,Down}/forward/back/up/down/turnLeft/turnRight/turnAround/
--     tankCount/selectTank/tankLevel/tankSpace/compareFluidTo/transferFluidTo/
--     compareFluid{,Up,Down}/drain{,Up,Down}/fill{,Up,Down}
--   - `move` 返回值（server/component/Robot.scala:85-113）：
--       成功 → true
--       失败 → (nil, reason)，reason ∈ {"already moving", "<block name>",
--               "not enough energy", "impossible move"}
--     **注意**：失败时第一个返回值是 nil 而非 false。
--   - `turn` 返回值：成功 true；失败 (nil, "not enough energy")
--   - `detect` 返回值（server/component/traits/WorldControl.scala:9-13）：
--       (boolean, string) —— 有东西吗 + 是什么（方块名或实体名）
--   - **位置/朝向不在 robot 组件上**，在**导航升级卡**：
--       server/component/UpgradeNavigation.scala
--       getPosition() → (x, y, z) 三个数，**或 (nil, "out of range")**
--       getFacing()   → 朝向（sides 常量）
--       getRange()    → 范围
--       findWaypoints(range) → 路点列表
--     没有导航卡时 state() 的 pos/facing 为 nil（不报错）。
--
--   ★ 坐标语义（ocdoc 实证，wiki/reference/component/component_navigation.txt）：
--     getPosition() 返回的是**相对坐标** —— 相对于制作升级卡时用的地图中心，
--     **不是世界坐标**。超出地图范围时返回 (nil, "out of range")。
--     要世界坐标必须自己加地图原点偏移（原点需玩家记录）。
--
-- 部署形态：由 scripts/build_modem.py 内联进 host 单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- 方向名 → robot.lua 函数名
local DIR_FN = {
  forward = "forward", back = "back", up = "up", down = "down",
}

-- 方向名 → detect 函数名
local DETECT_FN = {
  forward = "detect", up = "detectUp", down = "detectDown",
  back = nil,  -- robot.lua 没有 detectBack（OC 限制）
}

-- 方向名 → swing 函数名
local SWING_FN = {
  forward = "swing", up = "swingUp", down = "swingDown",
}

-- 方向名 → suck 函数名
local SUCK_FN = {
  forward = "suck", up = "suckUp", down = "suckDown",
}

-- 方向名 → place 函数名
local PLACE_FN = {
  forward = "place", up = "placeUp", down = "placeDown",
}

-- 方向名 → drop 函数名
local DROP_FN = {
  forward = "drop", up = "dropUp", down = "dropDown",
}

-- 把 OC 的 (nil, reason) 失败形式统一成 (false, reason)。
-- ★ 关键：move/turn 失败时第一个返回值是 **nil**，不是 false ——
--   直接 `if not ok then` 能工作，但 `ok == false` 判断会漏。
local function norm(ok, reason)
  if ok then return true, nil end
  return false, reason or "unknown"
end

-- 创建语义化 API。robot 是 component.robot 的代理（robot.lua 已加载时
-- 直接用它的函数；否则用裸组件方法）。
function M.make(robot, opts)
  opts = opts or {}
  local api = {}

  -- ── 状态查询 ──────────────────────────────────────────────────
  --
  -- 一次拿全：位置/朝向/燃料/血量/背包/选中槽。
  -- 位置和朝向来自**导航升级卡**（robot 组件本身没有），没有卡时为 nil。
  function api.state()
    local st = {}

    -- 位置/朝向（导航升级卡）
    --
    -- ★ 语义（ocdoc 实证，wiki/reference/component/component_navigation.txt）：
    --   getPosition() → (x, y, z) 或 **(nil, "out of range")**
    --     **相对坐标**：相对于制作升级卡时用的地图中心，不是世界坐标。
    --     超出地图范围时返回 nil + "out of range" —— 必须处理，否则
    --     st.pos 会变成 {x=nil, y="out of range", z=nil} 这种垃圾。
    --   getFacing() → sides 常量（数字）
    --   getRange()  → 有效范围（|x| 或 |z| 超过它就 getPosition 失败）
    local ok_nav, nav = pcall(function() return component.navigation end)
    if ok_nav and nav then
      local ok_p, x, y, z = pcall(nav.getPosition)
      if ok_p and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        st.pos = { x = x, y = y, z = z }
      elseif ok_p and x == nil then
        -- 超出范围：把原因带出去，别静默丢
        st.pos_error = tostring(y or "out of range")
      end
      local ok_f, facing = pcall(nav.getFacing)
      if ok_f and type(facing) == "number" then st.facing = facing end
      local ok_r, range = pcall(nav.getRange)
      if ok_r and type(range) == "number" then st.range = range end
    end

    -- 燃料/能量（computer.energy，不是 robot 的）
    local ok_c, comp = pcall(require, "computer")
    if ok_c and comp then
      local ok_e, e = pcall(comp.energy)
      if ok_e and type(e) == "number" then st.energy = e end
      local ok_m, m = pcall(comp.maxEnergy)
      if ok_m and type(m) == "number" then st.max_energy = m end
    end

    -- 血量（robot 组件没有 health；用 computer.health 若存在）
    if ok_c and comp and comp.health then
      local ok_h, h = pcall(comp.health)
      if ok_h and type(h) == "number" then st.health = h end
    end

    -- 背包
    if robot then
      local ok_s, size = pcall(robot.inventorySize)
      if ok_s and type(size) == "number" then
        st.inventory_size = size
        local items = {}
        for i = 1, size do
          local ok_c2, cnt = pcall(robot.count, i)
          if ok_c2 and type(cnt) == "number" and cnt > 0 then
            local ok_n, nm = pcall(robot.name)  -- 占位，下面用 getStackInSlot
            items[#items + 1] = { slot = i, count = cnt }
          end
        end
        st.inventory = items
      end
    end

    -- 选中槽
    if robot then
      local ok_sel, sel = pcall(function() return robot.selectedSlot end)
      if ok_sel and type(sel) == "number" then st.selected_slot = sel end
    end

    return st
  end

  -- ── 语义化移动 ────────────────────────────────────────────────
  --
  -- move({forward = 10, dig = true, retry = 3})
  --   forward/back/up/down = 步数
  --   dig = true 时遇到障碍先挖（swing + suck）
  --   retry = 每步最多重试次数（默认 3）
  --
  -- 返回 {ok=true, moved={forward=10}, dug=3} 或
  --      {ok=false, err="...", moved={...}, dug=N}
  function api.move(spec)
    spec = spec or {}
    local dig = spec.dig and true or false
    local retry = spec.retry or 3
    local moved, dug = {}, 0
    local total = 0

    for dir, count in pairs(spec) do
      local fn_name = DIR_FN[dir]
      if fn_name and type(count) == "number" and count > 0 then
        local fn = robot and robot[fn_name]
        if not fn then
          return { ok = false, err = "robot." .. fn_name .. " not available",
                   moved = moved, dug = dug }
        end
        local done = 0
        moved[dir] = 0   -- ★ 先置 0：中途失败时调用方仍能看到"走了几步"
        for _ = 1, count do
          local success = false
          for attempt = 1, retry do
            local ok, reason = norm(fn())
            if ok then
              success = true
              break
            end
            -- 遇到障碍且允许挖 → 挖掉再试
            if dig and reason and reason ~= "not enough energy"
               and reason ~= "already moving" and reason ~= "impossible move" then
              local d_fn = DETECT_FN[dir]
              local s_fn = SWING_FN[dir]
              local k_fn = SUCK_FN[dir]
              if d_fn and s_fn and robot[d_fn] and robot[s_fn] then
                local has, _what = robot[d_fn]()
                if has then
                  robot[s_fn]()
                  if k_fn and robot[k_fn] then robot[k_fn]() end
                  dug = dug + 1
                end
              end
            elseif reason == "not enough energy" then
              return { ok = false, err = "not enough energy",
                       moved = moved, dug = dug }
            end
          end
          if not success then
            return { ok = false,
                     err = string.format("blocked after %d attempt(s) moving %s",
                                         retry, dir),
                     moved = moved, dug = dug }
          end
          done = done + 1
          total = total + 1
          moved[dir] = done   -- 逐步更新，失败时保留已走的步数
        end
      end
    end

    return { ok = true, moved = moved, dug = dug, total = total }
  end

  -- ── 转向 ──────────────────────────────────────────────────────
  --
  -- turn({left = 1, right = 2, around = 1})
  function api.turn(spec)
    spec = spec or {}
    local done = {}
    local map = { left = "turnLeft", right = "turnRight", around = "turnAround" }
    for dir, count in pairs(spec) do
      local fn_name = map[dir]
      if fn_name and type(count) == "number" and count > 0 then
        local fn = robot and robot[fn_name]
        if not fn then
          return { ok = false, err = "robot." .. fn_name .. " not available" }
        end
        for _ = 1, count do
          local ok, reason = norm(fn())
          if not ok then
            return { ok = false, err = reason, turned = done }
          end
        end
        done[dir] = count
      end
    end
    return { ok = true, turned = done }
  end

  -- ── 探测 ──────────────────────────────────────────────────────
  --
  -- probe() → {forward={has=bool, what=string}, up=..., down=...}
  function api.probe()
    local out = {}
    for dir, fn_name in pairs(DETECT_FN) do
      if fn_name and robot and robot[fn_name] then
        local ok, has, what = pcall(robot[fn_name])
        if ok then out[dir] = { has = has and true or false, what = what } end
      end
    end
    return out
  end

  -- ── 背包摘要 ──────────────────────────────────────────────────
  --
  -- inventory() → {size=N, used=M, free=K, slots={{slot,count},...}}
  function api.inventory()
    if not robot then return { size = 0, used = 0, free = 0, slots = {} } end
    local ok_s, size = pcall(robot.inventorySize)
    if not ok_s or type(size) ~= "number" then
      return { size = 0, used = 0, free = 0, slots = {} }
    end
    local slots, used = {}, 0
    for i = 1, size do
      local ok_c, cnt = pcall(robot.count, i)
      if ok_c and type(cnt) == "number" and cnt > 0 then
        slots[#slots + 1] = { slot = i, count = cnt }
        used = used + 1
      end
    end
    return { size = size, used = used, free = size - used, slots = slots }
  end

  -- ── 便捷动作 ──────────────────────────────────────────────────
  --
  -- act("swingDown") / act("place") / act("drop") ...
  -- 返回 (ok, reason)，失败时 reason 是 OC 的原始原因。
  function api.act(name, ...)
    if not robot or not robot[name] then
      return false, "robot." .. tostring(name) .. " not available"
    end
    return norm(robot[name](...))
  end

  return api
end

return M
