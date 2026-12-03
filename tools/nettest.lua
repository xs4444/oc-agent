-- nettest.lua — 测游戏机能连通哪些网站，并校验内容是否真的是目标文件
--
-- 用法（游戏内 OpenOS shell）:
--   wget https://cdn.jsdelivr.net/gh/xs4444/oc-agent@master/tools/nettest.lua nettest.lua
--   lua nettest.lua
--
-- 或者直接粘贴内容到 edit nettest.lua
--
-- 注意: OC 不支持 `lua -e`（实测报 "file not found: -e"），必须存成文件跑。
-- 注意: internet.socket 在真 OC 上会抛错（实测 ok=false），只能用 internet.request。
--
local internet = require("internet")

-- 读一个 URL，返回 ok, 字节数, 前 80 字符
local function fetch(url, limit)
  limit = limit or 8192
  local ok, h, err = pcall(internet.request, url)
  if not ok then return false, 0, "request 抛错: " .. tostring(h) end
  if not h then return false, 0, "request 返回 nil: " .. tostring(err) end
  local parts, n = {}, 0
  local ok2, e2 = pcall(function()
    for chunk in h do
      parts[#parts + 1] = chunk
      n = n + #chunk
      if n > limit then break end
    end
  end)
  pcall(function() h:close() end)
  if not ok2 then return false, n, "读取失败: " .. tostring(e2) end
  local body = table.concat(parts)
  return true, n, body:sub(1, 80):gsub("[\r\n]", " ")
end

print("=== 1. 基础连通性 ===")
for _, t in ipairs({
  {"http://example.com/",        "HTTP 基线"},
  {"https://example.com/",       "HTTPS 基线"},
  {"https://www.baidu.com/",     "百度"},
  {"https://gitee.com/",         "Gitee"},
  {"https://mirrors.aliyun.com/","阿里云镜像"},
}) do
  local ok, n, head = fetch(t[1])
  print(string.format("%-14s %-4s %6d  %s", t[2], ok and "OK" or "FAIL", n, head))
end

print("")
print("=== 2. 我们的安装源（校验内容）===")
-- install.lua 应该是 27816 字节，开头是 "-- ═══" 或 "-- OC Agent"
local sources = {
  {"jsDelivr",   "https://cdn.jsdelivr.net/gh/xs4444/oc-agent@master/install.lua"},
  {"GitHub raw", "https://raw.githubusercontent.com/xs4444/oc-agent/master/install.lua"},
}
for _, s in ipairs(sources) do
  local ok, n, head = fetch(s[2], 40000)
  local looks_right = head:find("OC Agent") or head:find("install") or head:find("═══")
  print(string.format("%-12s %-4s %6d  %s", s[1], ok and "OK" or "FAIL", n, head))
  if ok and not looks_right then
    print("             ^^^ 内容不像 install.lua（可能是错误页/重定向）")
  end
end

print("")
print("=== 3. files.json（安装清单）===")
for _, s in ipairs(sources) do
  local url = s[2]:gsub("install%.lua$", "files.json")
  local ok, n, head = fetch(url, 4000)
  local looks_json = head:find('"version"') or head:find('"files"')
  print(string.format("%-12s %-4s %6d  %s", s[1], ok and "OK" or "FAIL", n, head))
  if ok and not looks_json then
    print("             ^^^ 不是 JSON（可能是错误页）")
  end
end
