---@diagnostic disable-next-line: undefined-global -- Neovim provides the fixture runtime.
local nvim = vim

---Dispose a headless phone fixture and reap its mock Agents before quitting.
---Fails if disposal fails or a process still holds inherited descriptors.
---@param api louiselm.session.Api
return function(api)
  local processes = {}
  for _, id in ipairs(api:list_sessions()) do
    local session = assert(api:get_session(id))
    processes[#processes + 1] = session.client.transport.handle
  end
  local disposed, failure
  assert(api:dispose(function(ok, err)
    disposed, failure = ok, err
  end))
  assert(
    nvim.wait(10000, function()
      for _, process in ipairs(processes) do
        if not process:is_closing() then
          return false
        end
      end
      return disposed ~= nil
    end),
    "mock Agents did not exit"
  )
  assert(disposed, failure)
end
