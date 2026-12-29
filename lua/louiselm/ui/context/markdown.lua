local M = {}

---Quote one context item without letting its contents close the block.
---@param text string Formatted selection or diagnostics.
---@return string block Markdown code block.
function M.quote(text)
  for _, marker in ipairs({ "`", "~" }) do
    local width = 3
    for run in text:gmatch(marker .. "+") do
      width = math.max(width, #run + 1)
    end
    -- Neovim's Markdown parser wraps fence lengths at 256.
    if width <= 255 then
      local fence = marker:rep(width)
      return fence .. "\n" .. text .. "\n" .. fence
    end
  end
  return "\n    " .. text:gsub("\n", "\n    ")
end

return M
