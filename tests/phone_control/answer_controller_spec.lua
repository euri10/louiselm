local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Clock = require("louiselm.phone_control.boot_clock")
local Controller = require("louiselm.phone_control.controller")
local T = MiniTest.new_set()

local function stale_answer(payload)
  require("needs_linux")("boot time from /proc")
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local service = { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" }
  local clock = Clock.new({ "python3", root .. "/tests/fixtures/phone_clock_verifier.py", "healthy" })
  local opened
  clock:open(function(ok)
    opened = ok
  end)
  assert(nvim.wait(5000, function()
    return opened ~= nil
  end) and opened)
  local pipe = assert(nvim.uv.new_pipe(false))
  local owner = { sessions = {} }
  local session = { owner = owner }
  local answers = 0
  function session:inspect()
    return { id = "s", status = "prompting", agent = "mock", working_dir = root }
  end
  function session:answer_phone()
    answers = answers + 1
  end
  owner.sessions.s = session
  local controller = Controller.new({ service = service })
  require("tests.fixtures.phone_control_history")(session, controller)
  local id = string.rep("01", 16)
  assert(controller:attach(id, { pipe = pipe, process = {}, clock = clock, generation = string.rep("09", 16) }))
  local subject = assert(controller:track(session))
  MiniTest.finally(function()
    controller:dispose()
    clock:dispose()
    if not pipe:is_closing() then
      pipe:close()
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local function read(value)
    local result
    controller:read(nvim.json.encode(value), function(response)
      result = response
    end)
    assert(nvim.wait(5000, function()
      return result ~= nil
    end))
    return result
  end
  local request = {
    controller_id = id,
    subject_id = subject,
    operation_id = string.rep("02", 16),
    receiver_identity = string.rep("03", 32),
    grant_id = string.rep("04", 16),
    grant_revision = 1,
    period_id = string.rep("05", 16),
    action = 1,
    interaction = 1,
    expected_revision = 0,
    payload = "00000000000000000014",
  }
  local frame = {
    v = 1,
    type = "read_session",
    controller_id = id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "read" } },
    period = {},
    proof = {},
    request = request,
  }
  local page = read(frame)
  MiniTest.expect.equality(page.type, "session_page")
  local answer = nvim.deepcopy(frame)
  answer.type = "answer_question"
  answer.grant.groups = { "operate_sessions" }
  answer.request.action = 4
  answer.request.operation_id = string.rep("06", 16)
  answer.request.expected_revision = page.revision + 1
  answer.request.payload = (payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end))
  answer.request.payload_hash = nvim.fn.sha256(payload)
  local prepared = read(answer)
  assert(prepared.type == "action_prepared", nvim.inspect(prepared))
  local outcome = read({
    v = 2,
    type = "action_commit",
    controller_id = id,
    operation_id = answer.request.operation_id,
    gate_id = string.rep("07", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(outcome.state, "fenced_no_effect")
  MiniTest.expect.equality(outcome.code, "stale_subject")
  MiniTest.expect.equality(answers, 0)
  MiniTest.expect.equality(read(frame).type, "session_page")
end

T["a stale Answer is durably fenced without losing the readable Session"] = function()
  stale_answer(string.char(1, 0, 0, 0, 0, 0, 0, 0, 12, 2))
end

T["a stale structured Answer is durably fenced without losing the readable Session"] = function()
  stale_answer(string.char(2, 0, 0, 0, 0, 0, 0, 0, 12) .. '{"outcome":"approved"}')
end

return T
