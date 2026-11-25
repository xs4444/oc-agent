-- ═══════════════════════════════════════════════════════════════
-- ocremote.files — 文件操作原语（edit / append / search）
--
-- 为什么单独成模块（2026-11-24 内聚审计）：
--   agent 的 tools/file.lua 里有 edit_file / append_file / search_files
--   三个实现，而 ocremote 只有 read/write/delete —— 机器人上做不了
--   "精确替换一行"或"按模式找文件"，只能整文件重写（1MB 内存下很贵）。
--
--   但 ocremote 跑在**机器人**上，agent 跑在**游戏机**上，两者是不同
--   机器、不同 Lua VM，ocremote 无法 require agent 的模块。故把这三个
--   纯文件操作抽成共享模块，两端各自内联。
--
-- 设计约束（2026-11-24 重新分类 —— 此前笼统叫"坑"，不准确）
--
-- 【平台约束】重建也躲不掉，必须遵守：
--   1. **写返回值必须检查**。OpenOS 的 `file:write` 在磁盘写满时返回
--      `(nil, "not enough space")` 而**不抛错**（GTNH fork 的 /tmp 是
--      64KB tmpfs，application.conf tmpSize:64，很容易满）。这是 OpenOS
--      的 API 契约，不是本模块的选择 —— 换任何写法（fs.open 等）同样
--      要检查返回值。不检查 = 谎报成功 + 静默丢数据。
--   2. **遍历必须有上限**。1MB 内存下递归遍历目录树会 OOM，故
--      MAX_VISIT=2000 / 深度 6。重建也只能换"上限多少"，不能取消上限。
--
-- 【实现选择】可以改，但有代价：
--   3. **edit 的 20KB 整文件上限**。当前把整个文件读进内存做字面量替换，
--      超过 EDIT_MAX_BYTES 就拒绝。**可以改成流式**（逐行读→替换→写临时
--      文件→rename）支持大文件，代价是：磁盘 IO 翻倍、无法跨行匹配、
--      代码复杂度翻倍。当前 20KB 覆盖绝大多数配置文件（config.lua 401B），
--      故保持简单实现。需要大文件时加流式版本，而不是提高上限。
--
-- 【语言常识】不是坑，是 Lua 语法：
--   4. `gsub` 返回 `(result, count)`，裸调用作为参数会展开两个值 ——
--      必须用括号 `(s:gsub(...))` 截断为单值。任何 Lua 代码都可能踩。
--
-- 部署形态：由 scripts/build_ocremote.py 内联进单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- edit_file 的整文件大小上限（字节）。超过则拒绝，避免 1MB 机器 OOM。
M.EDIT_MAX_BYTES = 20000

-- 精确替换（字面量，非模式）。
-- args: {path, old_string, new_string?, replace_all?}
-- 返回: (result_string, is_err)
function M.edit(args)
  local path = args.path
  local old = args.old_string
  if type(path) ~= "string" or path == "" then
    return "edit: path must be a non-empty string", true
  end
  if old == nil or old == "" then
    return "edit: old_string must be non-empty", true
  end
  local new = args.new_string or ""

  local f = io.open(path, "r")
  if not f then
    return "edit: file not found: " .. path, true
  end
  local content = f:read("*a")
  f:close()
  if not content then
    return "edit: cannot read: " .. path, true
  end
  if #content > M.EDIT_MAX_BYTES then
    return "edit: file too large (" .. #content .. " bytes, max "
      .. M.EDIT_MAX_BYTES .. "). Use read + append instead.", true
  end

  -- 统计出现次数（纯文本匹配，非模式）
  local count = 0
  local pos = 1
  while true do
    local found = content:find(old, pos, true)
    if not found then break end
    count = count + 1
    pos = found + 1
  end
  if count == 0 then
    return "edit: old_string not found in " .. path, true
  end
  if count > 1 and not args.replace_all then
    return "edit: old_string found " .. count
      .. " times; use replace_all=true or a longer unique match", true
  end

  local new_content
  if args.replace_all then
    -- 字面量 replace-all：转义模式魔法字符 + 替换串里的 %
    -- 注意括号：gsub 返回 (result, count)，裸调用会展开两个值
    local pat = (old:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
    local repl = (new:gsub("%%", "%%%%"))
    new_content = content:gsub(pat, repl)
  else
    local idx = content:find(old, 1, true)
    new_content = content:sub(1, idx - 1) .. new .. content:sub(idx + #old)
  end

  local fw = io.open(path, "w")
  if not fw then
    return "edit: cannot write: " .. path, true
  end
  -- 坑 1：写满时返回 (nil, "not enough space") 而不抛错
  local wok, werr = fw:write(new_content)
  if not wok then
    fw:close()
    return "edit: write failed: " .. tostring(werr), true
  end
  fw:close()
  return "Replaced " .. (args.replace_all and count or 1)
    .. " occurrence(s) in " .. path, false
end

-- 追加（不读原文件，1MB 机器上比 edit 便宜）。
-- args: {path, content}
function M.append(args)
  local path = args.path
  if type(path) ~= "string" or path == "" then
    return "append: path must be a non-empty string", true
  end
  local f = io.open(path, "a")
  if not f then
    return "append: cannot open for append: " .. path, true
  end
  local wok, werr = f:write(args.content or "")
  if not wok then
    f:close()
    return "append: write failed: " .. tostring(werr), true
  end
  f:close()
  return "Appended " .. #(args.content or "") .. " bytes to " .. path, false
end

-- 按 glob 模式搜索文件名（纯 Lua，无 shell）。
-- args: {pattern, path?, max_results?, content?}
--   content = true 时改为搜索**文件内容**（对齐 OC 的 grep.lua）
-- 返回: (result_string, is_err)
function M.search(args)
  local pattern = args.pattern
  if type(pattern) ~= "string" or pattern == "" then
    return "search: pattern must be a non-empty string", true
  end
  local root = args.path or "/home"
  local max_results = args.max_results or 50

  local ok_fs, fs = pcall(require, "filesystem")
  if not ok_fs or not fs then
    return "search: no filesystem module", true
  end

  -- 把 glob 转成 Lua 模式（只支持 * 和 ?）
  local function glob_to_pattern(g)
    local p = g:gsub("([%^%$%(%)%%%.%[%]%+%-])", "%%%1")
    p = p:gsub("%*", ".*"):gsub("%?", ".")
    return "^" .. p .. "$"
  end
  local pat = glob_to_pattern(pattern)

  local results = {}
  local visited = 0
  local MAX_VISIT = 2000        -- 防超大目录树撑爆 1MB 内存
  local MAX_SCAN_FILES = 200    -- content 模式最多收集的文件数

  -- content 模式下 max_results 限制的是**命中数**，不是**收集的文件数**。
  -- 若 walk 也按 max_results 截断，会只收集前 N 个文件就停，
  -- 目标文件可能根本没被收集（实测：max_results=10、目录 100 个文件、
  -- 目标在第 50 个 → 永远搜不到）。故 content 模式用 MAX_SCAN 单独限制。
  local collect_limit = args.content and MAX_SCAN_FILES or max_results

  local function walk(dir, depth)
    if depth > 6 or visited >= MAX_VISIT or #results >= collect_limit then
      return
    end
    local ok_l, iter = pcall(fs.list, dir)
    if not ok_l or not iter then return end
    for name in iter do
      visited = visited + 1
      if visited >= MAX_VISIT or #results >= collect_limit then return end
      local full = (dir == "/" and "/" or dir .. "/") .. name
      local ok_d, is_dir = pcall(fs.isDirectory, full)
      if ok_d and is_dir then
        walk(full, depth + 1)
      elseif args.content then
        -- 内容搜索模式：pattern 是**内容正则**，不是文件名 glob，
        -- 所以收集所有文件（由后面的内容匹配筛选）。
        results[#results + 1] = full
      elseif name:match(pat) then
        results[#results + 1] = full
      end
    end
  end
  walk(root, 0)

  -- 内容搜索模式（对齐 OC 的 grep.lua：Lua 正则，非 POSIX）
  -- 为什么加（2026-11-25 审计）：OC 的 grep 支持内容搜索，我们只按文件名。
  -- agent 常需要"哪个文件里有这个函数"，只搜文件名不够。
  if args.content then
    local hits = {}
    local scanned = 0
    local MAX_FILE = 64 * 1024    -- 单文件上限，超了跳过
    for _, path in ipairs(results) do
      if scanned >= MAX_SCAN_FILES or #hits >= max_results then break end
      scanned = scanned + 1
      local ok_sz, size = pcall(fs.size, path)
      if ok_sz and type(size) == "number" and size > 0 and size <= MAX_FILE then
        local f = io.open(path, "rb")
        if f then
          local body = f:read("*a")
          f:close()
          if body then
            local lineno = 0
            for line in body:gmatch("[^\n]*") do
              lineno = lineno + 1
              -- pcall 保护：用户给的正则可能非法
              local ok_m, matched = pcall(string.match, line, pattern)
              if ok_m and matched then
                hits[#hits + 1] = path .. ":" .. lineno .. ":" .. line:sub(1, 120)
                if #hits >= max_results then break end
              end
            end
          end
        end
      end
    end
    if #hits == 0 then
      return "No content matches for '" .. pattern .. "' in " .. root, false
    end
    return table.concat(hits, "\n"), false
  end

  if #results == 0 then
    return "No matches for '" .. pattern .. "' in " .. root, false
  end
  return table.concat(results, "\n"), false
end

return M
