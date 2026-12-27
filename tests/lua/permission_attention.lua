-- The Answer fixture has no Attention socket. Observe Chat's actual mutations
-- and advance the inactivity timers without waiting for wall time.
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Attention = require("louiselm.ui.attention")
local Paste = require("louiselm.ui.attention_paste")

return function(chat)
  local paste = Paste.new()
  local timers, clears, reminders = {}, {}, {}
  local client = { ready = true }
  local function acknowledge(callback)
    nvim.schedule(function()
      callback({ generation = 1, items = {} })
    end)
    return true
  end
  function client:upsert(_, callback)
    return acknowledge(callback)
  end
  function client:clear(key, callback)
    clears[#clears + 1] = key
    return acknowledge(callback)
  end
  function client:clear_session_kind(_, _, callback)
    return acknowledge(callback)
  end
  function client:set_eligible(key, _, callback)
    reminders[#reminders + 1] = key
    return acknowledge(callback)
  end
  function client:dispose()
    return true
  end
  local attention = assert(Attention.new({
    paste_dispatcher = paste,
    schedule = function(_, callback)
      timers[#timers + 1] = callback
    end,
  }))
  attention.client = client
  chat.attention = attention
  local function pending()
    assert(nvim.wait(5000, function()
      return #timers > 0
    end))
    local _, entry = next(attention.entries)
    assert(entry and entry.kind == "permission_required" and #clears == 0, "missing pending permission")
    return entry.key.source_operation_id
  end
  local function resolved(id)
    assert(
      nvim.wait(5000, function()
        return #clears > 0
      end),
      "answered permission remained in Attention"
    )
    assert(#clears == 1 and clears[1].source_operation_id == id, "expected one exact permission clear")
    for _, timer in ipairs(timers) do
      timer()
    end
    for _, key in ipairs(reminders) do
      assert(key.kind ~= "permission_required", "answered permission became eligible")
    end
  end
  return { pending = pending, resolved = resolved }
end
