---@diagnostic disable-next-line: undefined-global -- Neovim injects vim.
local nvim = vim

---Wait for all registries, including those still settling after an immediate failure.
---@param dispose_all fun(callback: fun(disposed: boolean, message?: string)): boolean, string?
---@param timeout_ms integer
return function(dispose_all, timeout_ms)
  local completed
  local started, start_error = dispose_all(function(disposed, message)
    completed = { disposed, message }
  end)
  local settled = nvim.wait(timeout_ms, function()
    return completed ~= nil
  end, 10)
  if not settled then
    error("Session disposal timed out" .. (start_error and ": " .. start_error or ""))
  end
  assert(started, start_error or "Session disposal did not start")
  assert(completed[1], completed[2] or "Session disposal failed")
end
