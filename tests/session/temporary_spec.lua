local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Discovery = require("louiselm.phone_control.discovery")
local T = MiniTest.new_set()
local equal = MiniTest.expect.equality
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function wait(done)
  assert(nvim.wait(6000, done, 10))
end

local function fixture(mode, codex)
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir, "p") == 1)
  local ledger = dir .. "/requests"
  local agent = {
    command = "python3",
    args = { nvim.fn.getcwd() .. "/tests/mock/temporary.py", ledger, mode },
    provider = "test-service",
    options = { _meta = { codex = codex or { sibling = "kept" } } },
  }
  local api = assert(Session.new({ alias = agent }, nil, { usage_directory = dir .. "/usage" }))
  MiniTest.finally(function()
    local finished
    assert(api:dispose(function(ok)
      finished = ok
    end))
    wait(function()
      return finished
    end)
    nvim.fn.delete(dir, "rf")
  end)
  return api,
    function()
      return nvim.tbl_map(function(line)
        return nvim.json.decode(line)
      end, nvim.fn.readfile(ledger))
    end,
    dir .. "/usage/turns.sqlite3"
end

local function settled(session)
  wait(function()
    return session:inspect().status ~= "starting"
  end)
  return session:inspect()
end

T["only the explicit new Session is temporary, including when its Agent supports load"] = function()
  local api, requests, database = fixture("supported")
  local ordinary = assert(api:create_session("alias"))
  equal(settled(ordinary).acp_session_id, "saved")
  local temporary = assert(api:create_session("alias", { temporary = true, name = "Short" }))
  local state = settled(temporary)
  equal(state.temporary, true)
  equal(state.acp_session_id, "one-off")
  assert(temporary:set_name("Question"))
  equal(temporary:inspect().name, "Question")
  local later = assert(api:create_session("alias", { temporary = false }))
  equal(settled(later).acp_session_id, "saved")
  local wire = requests()
  equal(wire[2][2].codex, { sibling = "kept" })
  equal(wire[4][2].codex, { sibling = "kept", ephemeral = true })
  equal(wire[6][2], wire[2][2])
  local verdicts = {}
  for _, item in ipairs(Session.exit_verdict()) do
    verdicts[item.session] = item.recoverable
  end
  equal({ verdicts[ordinary], verdicts[temporary], verdicts[later] }, { true, false, true })
  for turn = 1, 2 do
    local reply
    assert(temporary:prompt("question", function(result)
      reply = result
    end))
    wait(function()
      return reply ~= nil
    end)
    equal(reply.turns, turn)
  end
  wait(function()
    return not temporary:inspect().recording_pending
  end)
  local query = nvim
    .system({ "sqlite3", "-readonly", database, "SELECT count(*) FROM session_names;" }, { text = true })
    :wait()
  equal(query.code, 0)
  equal(query.stdout, "0\n")
  assert(temporary:dispose())
  local lost = assert(api:load_session("alias", "one-off"))
  equal(settled(lost).status, "error")
  local saved = assert(api:load_session("alias", "saved"))
  equal(settled(saved).status, "ready")
  equal(requests()[12][2], wire[2][2])
end

for _, mode in ipairs({ "old", "null", "bool", "array", "reject" }) do
  T["no saved fallback or prompt on " .. mode] = function()
    local api, requests = fixture(mode)
    local failure
    local session = assert(api:create_session("alias", { temporary = true }, function(_, err)
      failure = err
    end))
    equal(settled(session).status, "error")
    if mode == "reject" then
      equal(failure, "ACP session/new failed: Invalid request")
    else
      assert(failure:find("does not advertise", 1, true), failure)
    end
    equal(session:prompt("never"), nil)
    equal(#requests(), mode == "reject" and 2 or 1)
  end
end

T["temporary cannot be inherited or applied to saved history"] = function()
  local api = fixture("supported", { ephemeral = true })
  local session, err = api:create_session("alias")
  equal(session, nil)
  assert(err and err:find("Agent defaults", 1, true))
  local clean = fixture("supported")
  session, err = clean:load_session("alias", "saved", { temporary = true })
  equal(session, nil)
  assert(err and err:find("new Session", 1, true))
  session, err = clean:create_session("alias", nvim.json.decode('{"temporary":"true"}'))
  equal(session, nil)
  assert(err and err:find("malformed", 1, true))
end

T["phone list marks temporary names and retains the exact live identity"] = function()
  local api = fixture("future")
  local session = assert(api:create_session("alias", { temporary = true }))
  local state = settled(session)
  local subject = { id = string.rep("a", 32) }
  local controller = { subjects = { [subject.id] = subject }, sessions = { [session] = subject }, list_revision = 0 }
  local result
  Discovery.list(controller, { agents = { "alias" }, projects = { state.working_dir } }, {
    payload = string.rep("0", 32) .. "01",
  }, function(page)
    result = page
  end)
  wait(function()
    return result ~= nil
  end)
  local row = result.sessions[1]
  equal(row.name, "Temporary (no Resume) · " .. state.name)
  equal(row.session_id, "alias/one-off")
  equal(row.status, "ready")
end

T["changing caller metadata during initialization cannot opt in"] = function()
  local codex = { sibling = "kept" }
  local api = fixture("supported", codex)
  local session = assert(api:create_session("alias"))
  codex.ephemeral = true
  equal(settled(session).acp_session_id, "saved")
end

return T
