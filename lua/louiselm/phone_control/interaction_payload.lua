---@diagnostic disable-next-line: undefined-global -- Neovim owns JSON decoding.
local nvim = vim
local M = {}

---Decode a bounded signed Answer without changing Session state.
---@param payload string Exact signed bytes.
---@return table? answer Sequence and either a choice or a structured response.
function M.decode(payload)
  if type(payload) ~= "string" or #payload < 10 or #payload > 4096 then
    return nil
  end
  local sequence = 0
  for index = 2, 9 do
    sequence = sequence * 256 + payload:byte(index)
  end
  if sequence < 1 or sequence > 9007199254740991 then
    return nil
  end
  if payload:byte(1) == 1 then
    local option = payload:byte(10)
    if #payload ~= 10 or option < 1 or option > 50 then
      return nil
    end
    return { sequence = sequence, option_index = option }
  end
  if payload:byte(1) ~= 2 then
    return nil
  end
  local ok, response = pcall(nvim.json.decode, payload:sub(10))
  if not ok or type(response) ~= "table" or nvim.islist(response) then
    return nil
  end
  return { sequence = sequence, response = response }
end

return M
