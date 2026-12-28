---@diagnostic disable-next-line: undefined-global -- Neovim supplies the generator runtime.
local nvim = vim
local M = {}

---Read a generated text file for comparison.
---@param path string
---@return string? text Nil for an unreadable file, otherwise lines with a final newline.
function M.read(path)
  if nvim.fn.filereadable(path) == 0 then
    return nil
  end
  return table.concat(nvim.fn.readfile(path), "\n") .. "\n"
end

---Write generated text, leaving the final newline to Neovim. File errors propagate.
---@param path string
---@param value string Newline-terminated generator output.
function M.write(path, value)
  nvim.fn.writefile(nvim.split(value:sub(1, -2), "\n", { plain = true }), path)
end

return M
