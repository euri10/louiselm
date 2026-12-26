local MiniTest = require("mini.test")
local Session = require("louiselm.session")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function wait_for(check)
  assert(nvim.wait(6000, check), "Session did not settle")
end

local function load_garden(mode)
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
  local session = assert(api:load_session("garden", "garden"))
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

for _, mode in ipairs({ "fork", "missing", "foreign", "wrong", "malformed" }) do
  T["hides end and unusable positions " .. mode] = function()
    eq(load_garden(mode):editable_prompts(), {})
  end
end

return T
