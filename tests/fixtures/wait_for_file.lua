---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

---Wait for another process to create a file.
---`vim.wait` can stop polling in an otherwise idle editor and then look again
---only at its timeout. A repeating timer keeps the event loop awake.
---@param path string
---@param timeout_ms integer
---@return boolean found
return function(path, timeout_ms)
  local timer = assert(nvim.uv.new_timer())
  timer:start(20, 20, function() end)
  local found = nvim.wait(timeout_ms, function()
    return nvim.uv.fs_stat(path) ~= nil
  end)
  timer:close()
  return found
end
