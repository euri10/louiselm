---@diagnostic disable-next-line: undefined-global -- Neovim supplies SHA-256.
local nvim = vim
local M = {}

---Derive the existing stable Attention UUID from a seed.
---@param seed string
---@return string id
function M.uuid_from_seed(seed)
  local hex = nvim.fn.sha256(seed)
  local variant = string.format("%x", 8 + (tonumber(hex:sub(17, 17), 16) % 4))
  return table.concat({
    hex:sub(1, 8),
    hex:sub(9, 12),
    "4" .. hex:sub(14, 16),
    variant .. hex:sub(18, 20),
    hex:sub(21, 32),
  }, "-")
end

---Derive a legacy turn-ready operation ID for a Session's local turn.
---@param agent string
---@param session_id string
---@param turn integer
---@return string id
function M.legacy_turn(agent, session_id, turn)
  return M.uuid_from_seed(table.concat({ agent, session_id, tostring(turn) }, ":"))
end

return M
