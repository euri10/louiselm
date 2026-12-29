local M = {}

local function version_part(value)
  return type(value) == "number" and value >= 0 and value <= 999999 and value % 1 == 0
end

---Build editable Markdown. Omit unknown actions and malformed versions.
---@param plugin? unknown LouiseLM release number.
---@param editor? unknown Neovim version fields.
---@param action? string Fixed command name, never an error message.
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
  if action == "LouiselmChat" or action == "LouiselmSessionNew" or action == "LouiselmResume" then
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

return M
