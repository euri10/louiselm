local MiniTest = require("mini.test")
local Events = require("louiselm.session.events")

local T = MiniTest.new_set()

T["new"] = MiniTest.new_set()

T["new"]["subscribes and unsubscribes event listeners"] = function()
  local emitter = Events.new()
  local received = {}
  local unsubscribe = emitter:on(function(event)
    received[#received + 1] = event
  end)

  emitter:emit({ type = "chunk", session_id = "session-1", data = "one" })
  unsubscribe()
  emitter:emit({ type = "chunk", session_id = "session-1", data = "two" })

  MiniTest.expect.equality(received, {
    { type = "chunk", session_id = "session-1", data = "one" },
  })
end

T["new"]["reports a listener failure once without exposing the event or the error"] = function()
  local emitter = Events.new()
  local calls, received = 0, {}
  emitter:on(function()
    calls = calls + 1
    error("private exception")
  end)
  emitter:on(function(event)
    received[#received + 1] = event
  end)

  local chunk = { type = "chunk", session_id = "session-1", data = "private content" }
  emitter:emit(chunk)
  MiniTest.expect.equality(calls, 2)
  MiniTest.expect.equality(received, {
    chunk,
    {
      type = "listener_failed",
      session_id = "session-1",
      data = { event_type = "chunk", message = "A Session event listener failed." },
    },
  })
end

T["new"]["delivers events when xpcall drops extra arguments, as in plain Lua 5.1"] = function()
  local original = xpcall
  MiniTest.finally(function()
    rawset(_G, "xpcall", original)
  end)
  rawset(_G, "xpcall", function(callback, handler)
    return original(callback, handler)
  end)
  local emitter = Events.new()
  local received, answer = {}, nil
  emitter:on(function(event)
    received[#received + 1] = event and event.type
    if event and event.type == "permission_requested" then
      event.respond("allowed")
    end
  end)

  emitter:emit({ type = "chunk", session_id = "session-1", data = "one" })
  local failed, taken = emitter:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {},
    respond = function(result)
      answer = result
      return true
    end,
  })
  MiniTest.expect.equality({ received, failed, taken, answer }, {
    { "chunk", "permission_requested" },
    false,
    true,
    "allowed",
  })
end

return T
