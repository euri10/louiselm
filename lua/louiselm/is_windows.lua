---Return true for native Windows Neovim. WSL2 runs Linux Neovim.
---@return boolean
return function()
  ---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
  return vim.fn.has("win32") == 1
end
