local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
local Decisions = require("louiselm.ui.chat.decisions")
local answer_gate = require("tests.fixtures.phone_answer_gate")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function wait_for(predicate)
  assert(nvim.wait(10000, predicate, 10), "Session transition did not finish")
end

local function fixture(claim, change_request, plan)
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  assert(nvim.uv.fs_chmod(directory, 448))
  -- Captured Grok frame: proxy/sessions/01a15350-f134-71f0-bd33-d506e3bb2f50/log.jsonl:80.
  -- This test selects its first question; the mock controls event ordering.
  local name = plan and "grok_exit_plan_mode.json" or "grok_ask_user_question.json"
  local request = nvim.json.decode(table.concat(nvim.fn.readfile(root .. "/tests/fixtures/" .. name), "\n"))
  if not plan then
    request.params.questions = { request.params.questions[1] }
  end
  if change_request ~= nil then
    change_request(request)
  end
  local fixture_path = directory .. "/question.json"
  assert(nvim.fn.writefile({ nvim.json.encode(request) }, fixture_path) == 0)
  local definition = {
    provider = "test",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
    env = { LOUISELM_MOCK_INTERACTION_FILE = fixture_path },
  }
  local api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory }))
  local views = {}
  MiniTest.finally(function()
    for _, view in ipairs(views) do
      view.chat:dispose()
      view.decisions:dispose()
    end
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    wait_for(function()
      return disposed ~= nil
    end)
    assert(disposed, disposal_error)
    local flushed, flush_error
    api:flush_recording(function(err)
      flushed, flush_error = true, err
    end)
    wait_for(function()
      return flushed
    end)
    assert(flush_error == nil, nvim.inspect(flush_error))
    nvim.fn.delete(directory, "rf")
  end)
  local session = assert(api:create_session("mock", { cwd = root }))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  if claim == "views" then
    for _ = 1, 2 do
      local decisions = Decisions.new({
        is_visible = function()
          return false
        end,
        is_live = function()
          return true
        end,
        report_error = function()
          error("desktop interaction failed")
        end,
        resolved = function() end,
      })
      local chat = assert(Chat.new(api, { markdown_highlighting = false, decisions = decisions }))
      views[#views + 1] = { chat = chat, decisions = decisions }
      assert(chat:attach(session))
    end
  end
  local events, responses, prompts, retired = {}, {}, 0, 0
  session:on(function(event)
    if event.type == "interaction_requested" then
      if claim ~= false and claim ~= "views" then
        assert(event.claim(claim or "chat"))
      end
      events[#events + 1] = event
    elseif event.type == "chunk" then
      local text = event.data.content and event.data.content.text
      if text ~= nil then
        responses[#responses + 1] = nvim.json.decode(text)
      end
    elseif event.type == "prompt_dispatched" then
      prompts = prompts + 1
    elseif event.type == "interaction_retired" then
      retired = retired + 1
    end
  end)
  local function read()
    local page, failure
    session:read_history({ before = 0, limit = 50, revision = 0 }, function(result, err)
      page, failure = result, err
    end)
    wait_for(function()
      return page ~= nil or failure ~= nil
    end)
    assert(page, failure)
    return page
  end
  assert(session:prompt("Start the disposable test turn"))
  wait_for(function()
    return #events > 0
  end)
  return session,
    events,
    responses,
    read,
    function()
      return prompts
    end,
    function()
      return retired
    end,
    views
end

local function structured_payload(sequence, response)
  local bytes = {}
  for index = 8, 1, -1 do
    bytes[index] = string.char(sequence % 256)
    sequence = math.floor(sequence / 256)
  end
  return string.char(2) .. table.concat(bytes) .. nvim.json.encode(response)
end

T["phone plan outcomes use the original responder and retire both views"] = function()
  for _, response in ipairs({
    { outcome = "approved" },
    { outcome = "cancelled", feedback = "Please revise step two" },
    { outcome = "abandoned" },
  }) do
    local session, events, responses, read, prompts, retired, views = fixture("views", nil, true)
    local page = read()
    local seq = page.current_interactions.entries[1].seq
    local payload = structured_payload(seq, response)
    local gate = answer_gate(session, page, seq, payload)
    local outcome, reason = session:answer_phone(page.subject, page.revision, seq, payload, gate)
    MiniTest.expect.equality(outcome, "sent")
    MiniTest.expect.equality(reason, nil)
    MiniTest.expect.equality(events[1].respond({ outcome = "approved" }), false)
    wait_for(function()
      return #responses == 1
    end)
    MiniTest.expect.equality(responses[1].result, response)
    MiniTest.expect.equality({ prompts(), retired() }, { 1, 1 })
    MiniTest.expect.equality(read().current_interactions, nil)
    MiniTest.expect.equality(views[1].decisions:has_request(session, events[1].data.request_id, true), false)
  end
end

T["plan response refuses tampering stale pages and a desktop winner"] = function()
  local session, events, responses, read = fixture(nil, nil, true)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local payload = structured_payload(seq, { outcome = "approved" })
  local altered = structured_payload(seq, { outcome = "cancelled" })
  local gate = answer_gate(session, page, seq, payload)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, altered, gate) }, {
    "not_sent",
    "unavailable",
  })
  local fresh = answer_gate(session, page, seq, payload)
  assert(events[1].respond({ outcome = "cancelled", feedback = "desktop" }))
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, fresh) }, {
    "not_sent",
    "stale_subject",
  })
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result, { outcome = "cancelled", feedback = "desktop" })
end

T["incomplete plans and malformed reviews cannot answer or approve"] = function()
  for _, content in ipairs({ nvim.NIL, string.rep("x", 8193) }) do
    local session, events, responses, read = fixture(nil, function(request)
      request.params.planContent = content
    end, true)
    local page = read()
    local seq = page.current_interactions.entries[1].seq
    local payload = structured_payload(seq, { outcome = "approved" })
    local gate = answer_gate(session, page, seq, payload)
    MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
      "not_sent",
      "stale_subject",
    })
    assert(events[1].respond({ outcome = "cancelled" }))
    wait_for(function()
      return #responses == 1
    end)
    MiniTest.expect.equality(responses[1].result.outcome, "cancelled")
  end
  local session, events, responses, read = fixture(nil, nil, true)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local payload = structured_payload(seq, { outcome = "approved", feedback = "contradiction" })
  local gate = answer_gate(session, page, seq, payload)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
    "not_sent",
    "unavailable",
  })
  assert(events[1].respond({ outcome = "abandoned" }))
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result.outcome, "abandoned")
end

local function questionnaire(request)
  request.params.mode = "plan"
  request.params.questions[2] = {
    question = "Choose features?",
    options = {
      { label = "Fast, simple", description = "Fast" },
      { label = "Durable", description = "Durable" },
    },
    multiSelect = true,
  }
  request.params.questions[3] = { question = "Anything else?", options = {} }
end

T["phone answers a complete multi-question request at the original responder"] = function()
  local session, events, responses, read, prompts = fixture(nil, questionnaire)
  local page = read()
  MiniTest.expect.equality(page.current_interactions.entries[1].mode, "plan")
  local seq = page.current_interactions.entries[1].seq
  local payload = structured_payload(seq, {
    outcome = "accepted",
    selections = { { options = { 1 } }, { options = { 1, 2 }, notes = "Keep both" }, { options = {}, notes = "Extra" } },
  })
  local gate = answer_gate(session, page, seq, payload)
  MiniTest.expect.equality(session:answer_phone(page.subject, page.revision, seq, payload, gate), "sent")
  MiniTest.expect.equality(events[1].respond({ outcome = "cancelled" }), false)
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result, {
    outcome = "accepted",
    answers = {
      ["Which QA color?"] = { "Blue" },
      ["Choose features?"] = { "Fast, simple", "Durable" },
      ["Anything else?"] = { "Other" },
    },
    annotations = {
      ["Which QA color?"] = { preview = "QA preview: blue" },
      ["Choose features?"] = { notes = "Keep both" },
      ["Anything else?"] = { notes = "Extra" },
    },
  })
  MiniTest.expect.equality(prompts(), 1)
  MiniTest.expect.equality(read().current_interactions, nil)
end

T["plan-mode partial answers and cancellation retain the native wire shapes"] = function()
  for _, outcome in ipairs({ "chat_about_this", "skip_interview", "cancelled" }) do
    local session, _, responses, read = fixture(nil, questionnaire)
    local page = read()
    local seq = page.current_interactions.entries[1].seq
    local result = { outcome = outcome }
    if outcome ~= "cancelled" then
      result.selections = { { options = {} }, { options = { 1, 2 } }, { options = {}, notes = "Extra" } }
    end
    local payload = structured_payload(seq, result)
    local gate = answer_gate(session, page, seq, payload)
    MiniTest.expect.equality(session:answer_phone(page.subject, page.revision, seq, payload, gate), "sent")
    wait_for(function()
      return #responses == 1
    end)
    local expected = { outcome = outcome }
    if outcome ~= "cancelled" then
      expected.partial_answers = { ["Choose features?"] = "Fast, simple, Durable", ["Anything else?"] = "Other" }
    end
    MiniTest.expect.equality(responses[1].result, expected)
  end
end

T["question-set validation refuses stale, duplicate and unsupported responses"] = function()
  local session, events, responses, read = fixture(nil, function(request)
    questionnaire(request)
    request.params.mode = "default"
  end)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  for _, result in ipairs({
    { outcome = "accepted", selections = { { options = { 1, 1 } }, { options = {} }, { options = {} } } },
    { outcome = "accepted", selections = { { options = {} }, { options = { 1, 1 } }, { options = {} } } },
    { outcome = "accepted", selections = { { options = { 3 } }, { options = {} }, { options = {} } } },
    { outcome = "accepted", selections = { { options = {} } } },
    { outcome = "chat_about_this", selections = { { options = {} }, { options = {} }, { options = {} } } },
  }) do
    local payload = structured_payload(seq, result)
    local gate = answer_gate(session, page, seq, payload)
    MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
      "not_sent",
      "unavailable",
    })
  end
  local payload = structured_payload(seq, { outcome = "cancelled" })
  local gate = answer_gate(session, page, seq, payload)
  assert(events[1].respond({ outcome = "cancelled" }))
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
    "not_sent",
    "stale_subject",
  })
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result, { outcome = "cancelled" })
end

T["a cut gate cannot admit a structured response"] = function()
  local session, events, responses, read = fixture(nil, questionnaire)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local payload = structured_payload(seq, { outcome = "cancelled" })
  local gate, peer = answer_gate(session, page, seq, payload)
  local closed
  peer:close(function()
    closed = true
  end)
  wait_for(function()
    return closed == true
  end)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
    "not_sent",
    "unavailable",
  })
  assert(events[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #responses == 1
  end)
end

T["a headless owner remains exclusive for a structured question set"] = function()
  local session, events, responses, read = fixture("headless", questionnaire)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local payload = structured_payload(seq, { outcome = "cancelled" })
  local gate = answer_gate(session, page, seq, payload)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, payload, gate) }, {
    "not_sent",
    "stale_subject",
  })
  assert(events[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #responses == 1
  end)
end

T["a denied final gate leaves the original question for desktop"] = function()
  local session, events, responses, read, prompts = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local outcome, reason = session:answer_phone(page.subject, page.revision, seq, 1, {})
  MiniTest.expect.equality({ outcome, reason }, { "not_sent", "unavailable" })
  MiniTest.expect.equality(read().current_interactions.entries[1].seq, seq)
  assert(events[1].respond({ outcome = "accepted", answers = { ["Which QA color?"] = { "Green" } } }))
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1], {
    id = events[1].data.request_id,
    result = { outcome = "accepted", answers = { ["Which QA color?"] = { "Green" } } },
  })
  MiniTest.expect.equality(prompts(), 1)
  MiniTest.expect.equality(read().current_interactions, nil)
end

T["a phone answer writes once to the original ACP request and retires both views"] = function()
  local session, events, responses, read, prompts, retired, views = fixture("views")
  wait_for(function()
    return views[1].decisions:has_request(session, events[1].data.request_id, true)
      and views[2].decisions:has_request(session, events[1].data.request_id, true)
  end)
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 1)
  MiniTest.expect.equality(session:answer_phone(page.subject, page.revision, seq, 1, gate), "sent")
  MiniTest.expect.equality(views[1].decisions:has_request(session, events[1].data.request_id, true), false)
  MiniTest.expect.equality(views[2].decisions:has_request(session, events[1].data.request_id, true), false)
  MiniTest.expect.equality(events[1].respond({ outcome = "cancelled" }), false)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "not_sent",
    "stale_subject",
  })
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1], {
    id = events[1].data.request_id,
    result = {
      outcome = "accepted",
      answers = { ["Which QA color?"] = { "Blue" } },
      annotations = { ["Which QA color?"] = { preview = "QA preview: blue" } },
    },
  })
  local after = read()
  MiniTest.expect.equality(after.current_interactions, nil)
  MiniTest.expect.equality(after.entries[2].question, "Which QA color?")
  MiniTest.expect.equality({ prompts(), retired() }, { 1, 1 })
end

T["stale targets and a desktop winner cannot write a phone answer"] = function()
  local session, events, responses, read, prompts = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 1)
  for _, values in ipairs({
    { "other", page.revision, seq, 1 },
    { page.subject, page.revision + 1, seq, 1 },
    { page.subject, page.revision, seq + 1, 1 },
    { page.subject, page.revision, seq, 3 },
  }) do
    MiniTest.expect.equality({ session:answer_phone(values[1], values[2], values[3], values[4], gate) }, {
      "not_sent",
      "stale_subject",
    })
  end
  assert(events[1].respond({ outcome = "accepted", answers = { ["Which QA color?"] = { "Green" } } }))
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "not_sent",
    "stale_subject",
  })
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result.answers, { ["Which QA color?"] = { "Green" } })
  MiniTest.expect.equality(prompts(), 1)
end

T["an exclusive headless claim cannot be answered by phone"] = function()
  local session, events, responses, read = fixture("headless")
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 1)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "not_sent",
    "stale_subject",
  })
  assert(events[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #responses == 1
  end)
  MiniTest.expect.equality(responses[1].result, { outcome = "cancelled" })
end

T["an unclaimed request is cancelled and remains unanswerable"] = function()
  local session, _, responses, read = fixture(false)
  wait_for(function()
    return #responses == 1
  end)
  local page = read()
  MiniTest.expect.equality(page.current_interactions, nil)
  MiniTest.expect.equality(responses[1].result, { outcome = "cancelled" })
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, page.entries[2].seq, 1, {}) }, {
    "not_sent",
    "stale_subject",
  })
end

T["a gate signed for another option cannot admit the answer"] = function()
  local session, events, responses, read = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 2)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "not_sent",
    "unavailable",
  })
  MiniTest.expect.equality(read().current_interactions.entries[1].seq, seq)
  assert(events[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #responses == 1
  end)
end

T["a fast-event attempt does not consume the gate or answer the question"] = function()
  local session, _, responses, read = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 1)
  local timer = assert(nvim.uv.new_timer())
  local outcome
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    outcome = { session:answer_phone(page.subject, page.revision, seq, 1, gate) }
    timer:close()
  end)
  wait_for(function()
    return outcome ~= nil
  end)
  MiniTest.expect.equality(outcome, { "not_sent", "unavailable" })
  MiniTest.expect.equality(session:answer_phone(page.subject, page.revision, seq, 1, gate), "sent")
  wait_for(function()
    return #responses == 1
  end)
end

T["incomplete or multi-select requests are not phone-answerable"] = function()
  for _, change in ipairs({
    function(request)
      request.params.questions[1].multiSelect = true
    end,
    function(request)
      request.params.questions[2] = nvim.deepcopy(request.params.questions[1])
      request.params.questions[2].question = "Second question?"
    end,
    function(request)
      request.params.questions[1].options[1].description = string.rep("x", 8193)
    end,
  }) do
    local session, events, responses, read = fixture(nil, change)
    local page = read()
    local seq = page.current_interactions.entries[1].seq
    MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, {}) }, {
      "not_sent",
      "stale_subject",
    })
    assert(events[1].respond({ outcome = "cancelled" }))
    wait_for(function()
      return #responses == 1
    end)
  end
end

T["a cut final gate leaves the response pending"] = function()
  local session, events, responses, read = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate, peer = answer_gate(session, page, seq, 1)
  local closed
  peer:close(function()
    closed = true
  end)
  wait_for(function()
    return closed == true
  end)
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "not_sent",
    "unavailable",
  })
  MiniTest.expect.equality(read().current_interactions.entries[1].seq, seq)
  assert(events[1].respond({ outcome = "cancelled" }))
  wait_for(function()
    return #responses == 1
  end)
end

T["a failed ACP write retires the question but leaves its outcome unknown"] = function()
  local session, events, _, read, prompts, retired = fixture()
  local page = read()
  local seq = page.current_interactions.entries[1].seq
  local gate = answer_gate(session, page, seq, 1)
  assert(session.client:close())
  MiniTest.expect.equality({ session:answer_phone(page.subject, page.revision, seq, 1, gate) }, {
    "unknown",
    "unavailable",
  })
  MiniTest.expect.equality(retired(), 1)
  MiniTest.expect.equality(events[1].respond({ outcome = "cancelled" }), false)
  MiniTest.expect.equality(prompts(), 1)
end

return T
