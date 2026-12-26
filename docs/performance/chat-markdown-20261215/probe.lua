-- Run without LouiseLM. The text always returns to its starting value.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local api = nvim.api
local mode = arg[1]
local modes = {
  plain = true,
  idle = true,
  head = true,
  tail = true,
  letters = true,
  indent = true,
  fence = true,
  collect = true,
  label = true,
  words = true,
}
assert(modes[mode], "unknown control")
local function anon()
  for _, line in ipairs(nvim.fn.readfile("/proc/self/smaps_rollup")) do
    local kib = line:match("^Pss_Anon:%s+(%d+)")
    if kib then
      return tonumber(kib)
    end
  end
  error("Pss_Anon unavailable")
end
local lines = { "status a", "" }
for i = 1, 40 do
  lines[#lines + 1] = "> prompt"
  lines[#lines + 1] = ""
  if mode == "fence" then
    lines[#lines + 1] = "~~~"
  end
  -- The recorded samples used the historical captions in 5ab3be81.
  for _ = 1, 20 do
    local name = mode == "label" and "Exec" or "Bash"
    local body = string.rep("call(123,456,{foo=333,bar=25})", 3) .. "  Running"
    if mode == "words" then
      body = string.rep("x", #body)
    end
    local row = name .. ": " .. body
    if mode == "indent" then
      row = "    " .. row
    end
    if mode == "letters" then
      row = string.rep("x", #row)
    end
    lines[#lines + 1] = row
  end
  if mode == "fence" then
    lines[#lines + 1] = "~~~"
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "The **result** is ready."
  lines[#lines + 1] = ""
end
lines[#lines + 1] = "status a"
local row = mode == "tail" and #lines - 1 or 0
local buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(buf, 0, -1, false, lines)
local parser
if mode ~= "plain" then
  parser = assert(nvim.treesitter.get_parser(buf, "markdown"))
  parser:parse()
end
local out = { mode = mode, bytes = api.nvim_buf_get_offset(buf, #lines), start_kib = anon() }
local t = nvim.uv.hrtime()
for i = 1, 40 do
  if mode ~= "idle" then
    api.nvim_buf_set_lines(buf, row, row + 1, false, { i % 2 == 1 and "status b" or "status a" })
  end
  if parser then
    parser:parse()
  end
  if mode == "collect" then
    collectgarbage("collect")
  end
end
out.ms = math.floor((nvim.uv.hrtime() - t) / 1e6)
out.end_kib = anon()
assert(nvim.deep_equal(lines, api.nvim_buf_get_lines(buf, 0, -1, false)))
print(nvim.json.encode(out))
