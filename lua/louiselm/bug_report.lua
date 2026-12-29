local M = { MAX_BYTES = 64 * 1024 }

local function version_part(value)
  return type(value) == "number" and value >= 0 and value <= 999999 and value % 1 == 0
end

---Build editable Markdown. Omit unknown actions and malformed versions.
---@param plugin? unknown LouiseLM release number.
---@param editor? unknown Neovim version fields.
---@param action? string Fixed action label, never an error message.
---@return string[] lines
function M.draft(plugin, editor, action)
  local lines = { "## Steps", "", "", "## Expected result", "", "", "## Actual result", "" }
  local details = {}
  if type(plugin) == "string" and #plugin <= 20 and plugin:match("^%d+%.%d+%.%d+$") then
    details[#details + 1] = "- LouiseLM " .. plugin
  end
  if
    type(editor) == "table"
    and version_part(editor.major)
    and version_part(editor.minor)
    and version_part(editor.patch)
  then
    details[#details + 1] = ("- Neovim %d.%d.%d"):format(editor.major, editor.minor, editor.patch)
  end
  if
    action == "LouiselmChat"
    or action == "LouiselmSessionNew"
    or action == "LouiselmResume"
    or action == "Send message"
  then
    details[#details + 1] = "- Action: " .. action
  end
  if #details > 0 then
    lines[#lines + 1] = ""
    for _, detail in ipairs(details) do
      lines[#lines + 1] = detail
    end
  end
  return lines
end

-- Recognize common examples people use when discussing a setting.
local function placeholder(value)
  return value == "[redacted]"
    or value == "redacted"
    or value == "..."
    or value:match("^%*+$")
    or value:match("^<[%w_-]+>$")
    or value:match("^%$[%w_]+$")
    or value:match("^%${[%w_]+}$")
end

local credentials = { "token", "password", "passwd", "secret", "api[ _%-]?key" }
local token_prefixes = { "ghp_", "github_pat_", "glpat%-", "sk%-", "AKIA" }

local function private(line)
  local lower = line:lower()
  if lower:find("-----begin ", 1, true) and lower:find("private key", 1, true) then
    return true
  end
  if lower:find('"evidence_sources"%s*:') then
    return true
  end
  for _, prefix in ipairs(token_prefixes) do
    for value in line:gmatch("%f[%w]" .. prefix .. "([%w_%-]+)") do
      if #value >= 16 then
        return true
      end
    end
  end
  for _, name in ipairs(credentials) do
    for at in lower:gmatch("%f[%w]" .. name .. "[\"']?%s*[:=]%s*[\"']?()") do
      local value = lower:match("^%s*([^%s\"',;]+)", at)
      if value and not placeholder(value) then
        return true
      end
    end
  end
  local header = lower:find("authorization[\"']?%s*[:=]%s*[\"']?bearer%s")
  for value in lower:gmatch("%f[%w]bearer%s+([^%s\"',;]+)") do
    if (header or value:find("[%d_+/=~%-]") or #value >= 16) and not placeholder(value) then
      return true
    end
  end
  return false
end

---@class louiselm.bug_report.Problem
---@field line integer One-based line number, without any report content.
---@field reason "empty"|"invalid"|"private"|"size"

---Check the complete draft for obvious leaks. Private prose still needs human review.
---@param lines string[] Literal buffer lines.
---@return string? text Exact Markdown, only if the local check passed.
---@return louiselm.bug_report.Problem? problem First refusal.
function M.check(lines)
  local bytes = 0
  local blank = true
  for i, line in ipairs(lines) do
    bytes = bytes + #line + (i == 1 and 0 or 1)
    if bytes > M.MAX_BYTES then
      return nil, { line = i, reason = "size" }
    end
    if line:find("[%z\1-\8\10-\31\127]") then
      return nil, { line = i, reason = "invalid" }
    end
    if line:find("%S") then
      blank = false
      if private(line) then
        return nil, { line = i, reason = "private" }
      end
    end
  end
  if blank then
    return nil, { line = 1, reason = "empty" }
  end
  return table.concat(lines, "\n")
end

return M
