local MiniTest = require("mini.test")
local Session = require("louiselm.session")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function wait_for(check)
  assert(nvim.wait(6000, check), "Session did not settle")
end

local function load_garden(mode, options)
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir, "p", 448) == 1)
  local api = assert(Session.new({
    garden = { provider = "test", command = "python3", args = { "tests/fixtures/rewind.py", dir, mode } },
  }, nil, { usage_directory = dir .. "/usage" }))
  MiniTest.finally(function()
    local done
    assert(api:dispose(function(ok, err)
      assert(ok, err)
      api:flush_recording(function()
        done = true
      end)
    end))
    wait_for(function()
      return done
    end)
    nvim.fn.delete(dir, "rf")
  end)
  local session = assert(api:load_session("garden", "garden", options))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  return session, dir, api
end

for _, mode in ipairs({ "normal", "early" }) do
  T["maps live and replay prompts by anchor " .. mode] = function()
    local session = load_garden(mode)
    local prompts = session:editable_prompts()
    eq(#prompts, 2)
    eq(prompts[1].text, "Plant pears")
    eq(prompts[2].turn, 3)
    assert(session:prompt("Water trees"))
    eq(session:editable_prompts(), {})
    wait_for(function()
      return session:inspect().status == "ready"
    end)
    prompts = session:editable_prompts()
    eq(#prompts, 3)
    eq(prompts[3].text, "Water trees")
    eq(prompts[3].cursor_id, "opaque 3")
  end
end

for _, mode in ipairs({ "fork", "missing", "foreign", "wrong", "malformed", "conflict", "revoked", "mixed" }) do
  T["hides end and unusable positions " .. mode] = function()
    eq(load_garden(mode):editable_prompts(), {})
  end
end

local function edit(session, choice)
  local outcomes = {}
  local started, err = session:edit_resend(choice, "Plant plums", function(outcome)
    outcomes[#outcomes + 1] = outcome
  end)
  assert(started, err)
  eq(session:editable_prompts(), {})
  wait_for(function()
    return #outcomes > 0
  end)
  return outcomes
end

T["cuts on matching event, sends once and reloads the surviving history"] = function()
  local s, dir, api = load_garden("normal")
  local choice = s:editable_prompts()[1]
  local cuts = 0
  s:on(function(event)
    if event.type == "session_rewound" then
      cuts = cuts + 1
      eq(#s.transcript:snapshot(), 6)
      eq(s.transcript.finished_tool_calls["tool-1-0"], nil)
    end
  end)
  eq(edit(s, choice), { "sent" })
  eq(cuts, 1)
  eq(nvim.fn.readfile(dir .. "/requests"), { "rewind opaque 1", "prompt Plant plums" })
  eq(s.transcript.entries[7].text, "Plant plums")
  eq(s.transcript.entries[12].text, "Done — Plant plums")
  eq(#s.transcript.entries, 12)
  eq(s:edit_resend(choice, "stale", function() end), false)
  local page
  s:read_history({ before = 0, limit = 50, revision = 0 }, function(result)
    page = result
  end)
  wait_for(function()
    return page
  end)
  eq(#page.entries, 12)
  eq(page.entries[7].text, "Plant plums")
  local done
  assert(s:dispose(nil, function()
    done = true
  end))
  wait_for(function()
    return done
  end)
  local loaded = assert(api:load_session("garden", "garden"))
  wait_for(function()
    return loaded:inspect().status == "ready"
  end)
  eq(loaded.transcript:snapshot(), s.transcript:snapshot())
end

for _, mode in ipairs({ "reject", "disconnect", "mismatch", "no_event", "bad_reply", "late", "compact", "resend_error" }) do
  T["guards against " .. mode] = function()
    local s, dir = load_garden(mode)
    local outcome = mode == "reject" and "rejected" or mode == "resend_error" and "rewound" or "uncertain"
    eq(edit(s, s:editable_prompts()[1]), { outcome })
    if mode == "resend_error" then
      eq(s.transcript.entries[7].text, "Plant plums")
      eq(nvim.fn.readfile(dir .. "/requests"), { "rewind opaque 1", "prompt Plant plums" })
    else
      eq(nvim.fn.readfile(dir .. "/requests"), { "rewind opaque 1" })
      if mode ~= "bad_reply" then
        eq(s.transcript.entries[7].text, "Plant pears")
      end
    end
    if outcome == "uncertain" then
      eq(s:inspect().status, "error")
    end
    eq(s:editable_prompts(), {})
  end
end

T["stale, foreign, blank and queued edits never reach the Agent"] = function()
  local s, dir = load_garden("normal")
  local choice = s:editable_prompts()[1]
  local other = load_garden("normal")
  eq(other:edit_resend(choice, "wrong", function() end), false)
  eq(s:edit_resend(choice, "   ", function() end), false)
  assert(s:enqueue("waiting", function() end))
  eq(s:edit_resend(choice, "queued", function() end), false)
  eq(nvim.fn.filereadable(dir .. "/requests"), 0)
end

T["keeps historical Usage and accepts a fresh cursor at the surviving boundary"] = function()
  local s, _, api = load_garden("normal")
  local function records()
    local rows
    api:flush_recording(function(err)
      assert(not err)
      s:usage_history(function(result, failure)
        assert(not failure)
        rows = result
      end)
    end)
    wait_for(function()
      return rows
    end)
    return rows
  end
  assert(s:prompt("Water trees"))
  wait_for(function()
    return s:inspect().status == "ready"
  end)
  local before = records()
  eq(before[1].usage.total_tokens, 30)
  eq(edit(s, s:editable_prompts()[1]), { "sent" })
  local after = records()
  eq(#after, 2)
  eq(after[2], before[1])
  eq(after[1].turn, 2)
  eq(#s:editable_prompts(), 1)
  eq(s:editable_prompts()[1].cursor_id, "fresh 1")
end
for _, dispose in ipairs({ true, false }) do
  T["an unanswered rewind settles once or retires on Disposal " .. tostring(dispose)] = function()
    local timeout
    local s = load_garden("silent", {
      schedule = function(ms, callback)
        if ms == 30000 then
          timeout = callback
        end
      end,
    })
    local results = {}
    assert(s:edit_resend(s:editable_prompts()[1], "changed", function(result)
      table.insert(results, result)
    end))
    eq(s:inspect().status, "rewinding")
    local queued, why = s:enqueue("late", function() end)
    eq(queued, false)
    eq(why, "session is not available for queue admission")
    local sent, reason = s:prompt("busy")
    eq(sent, nil)
    eq(reason, "session is not ready")
    if dispose then
      assert(s:dispose())
    end
    timeout()
    timeout()
    eq(results, dispose and {} or { "uncertain" })
    eq(s:editable_prompts(), {})
  end
end

return T
