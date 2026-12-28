local MiniTest = require("mini.test")
local Decisions = require("louiselm.ui.chat.decisions")

---@diagnostic disable-next-line: undefined-global -- Neovim injects its runtime API.
local nvim = vim
local original_notify
local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      original_notify = nvim.notify
    end,
    post_case = function()
      -- Check after MiniTest.finally, even when the case failed.
      if nvim.notify ~= original_notify then
        rawset(nvim, "notify", original_notify)
        error("decision case leaked a notification handler")
      end
    end,
  },
})

local function key(buffer, lhs)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "n")) do
    if mapping.lhs == lhs then
      return mapping.callback
    end
  end
  error("missing decision key " .. lhs)
end

local function harness()
  local origin, window = nvim.api.nvim_get_current_buf(), nvim.api.nvim_get_current_win()
  local hosts, responses, errors = {}, {}, {}
  local owner = Decisions.new({
    is_live = function(session)
      return hosts[session] ~= nil and nvim.api.nvim_buf_is_valid(hosts[session])
    end,
    is_visible = function(session)
      return hosts[session] == nvim.api.nvim_get_current_buf()
    end,
    report_error = function(_, message)
      errors[#errors + 1] = message
    end,
  })
  MiniTest.finally(function()
    owner:dispose()
    if nvim.api.nvim_win_is_valid(window) then
      nvim.api.nvim_set_current_win(window)
      if nvim.api.nvim_buf_is_valid(origin) then
        nvim.api.nvim_win_set_buf(window, origin)
      end
    end
    for _, buffer in pairs(hosts) do
      if nvim.api.nvim_buf_is_valid(buffer) then
        nvim.api.nvim_buf_delete(buffer, { force = true })
      end
    end
  end)
  local function session(id, name, workspace)
    local value = {
      inspect = function()
        return { id = id, name = name or id, agent = "codex", working_dir = workspace }
      end,
    }
    hosts[value] = nvim.api.nvim_create_buf(false, true)
    return value
  end
  local function show(value)
    local suspension = owner:suspend()
    nvim.api.nvim_set_current_win(window)
    nvim.api.nvim_win_set_buf(window, hosts[value])
    owner:present_next(suspension)
  end
  local function request(value, id, options, extra)
    local data = {
      request_id = id,
      operation = { kind = "command", command = { "git", "status" } },
      options = options or {
        { optionId = "allow", kind = "allow_once", name = "Allow" },
        { optionId = "deny", kind = "reject_once", name = "Reject" },
      },
    }
    for field, entry in pairs(extra or {}) do
      data[field] = entry
    end
    owner:request(value, data, function(result)
      responses[#responses + 1] = { id = id, result = result }
      return true
    end)
  end
  return owner, session, show, request, responses, errors, hosts, window
end

local function choose(index)
  local buffer = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_win_set_cursor(0, { index, 0 })
  key(buffer, "<CR>")()
end

local function explained_permission()
  -- Claude frame captured in proxy/sessions/85539299-3199-44e3-b221-6eaa94054b7f/log.jsonl
  -- at 2026-11-23T06:16:02.793Z. Text is a non-sensitive substitute.
  return {
    toolCall = { title = "Cleanup scratch files" },
    _meta = {
      jetbrains = {
        air = {
          version = 1,
          permission = {
            version = 1,
            description = "Reason: potentially empty cleanup path.\nUse an explicit path.\027",
          },
        },
      },
    },
  }
end

T["upstream explanation survives hiding and is retired with its permission"] = function()
  local owner, session, show, request, responses = harness()
  local first, second = session("session-1"), session("session-2")
  show(first)
  request(first, "explained", nil, explained_permission())
  local explanation = nvim.api.nvim_get_current_buf()
  local text = table.concat(nvim.api.nvim_buf_get_lines(explanation, 0, -1, false), "\n")
  MiniTest.expect.equality(
    text:find("Reason: potentially empty cleanup path.\nUse an explicit path. ", 1, true) ~= nil,
    true
  )
  MiniTest.expect.equality(text:find("Mode:", 1, true), nil) -- No advertised mode means no invented mode.
  local stale = key(explanation, "q")
  show(second)
  MiniTest.expect.equality(responses, {})
  show(first)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), explanation)
  owner:cancel(first, { "explained" })
  stale()
  MiniTest.expect.equality(responses, {})
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(explanation), false)
  MiniTest.expect.equality(owner:is_active(), false)
  request(first, "disposed", nil, explained_permission())
  local disposed = nvim.api.nvim_get_current_buf()
  local late = key(disposed, "<Esc>")
  owner:dispose()
  late()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(disposed), false)
  MiniTest.expect.equality(responses, { { id = "disposed", result = { outcome = { outcome = "cancelled" } } } })
end

T["unrecognized permission metadata leaves ordinary choices intact"] = function()
  for _, meta in ipairs({
    false,
    { jetbrains = false },
    { jetbrains = { air = false } },
    { jetbrains = { air = { version = 2, permission = { version = 1, description = "Future format" } } } },
    { jetbrains = { air = { version = 1, permission = { version = 2, description = "Future format" } } } },
    { jetbrains = { air = { version = 1, permission = { version = 1, description = false } } } },
  }) do
    local _, session, show, request, responses = harness()
    local first = session("session-1")
    show(first)
    request(first, "ordinary", nil, { _meta = meta })
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, -1, false), { "Reject", "Allow" })
    choose(1)
    MiniTest.expect.equality(responses, {
      { id = "ordinary", result = { outcome = { outcome = "selected", optionId = "deny" } } },
    })
  end
end

T["a reason without usable permission choices is cancelled without requiring attendance"] = function()
  local owner, session, show, request, responses = harness()
  local first = session("session-1")
  show(first)
  request(first, "invalid", {}, explained_permission())
  MiniTest.expect.equality(owner:is_active(), false)
  MiniTest.expect.equality(responses, { { id = "invalid", result = { outcome = { outcome = "cancelled" } } } })
end

T["one Session file named by both relative and absolute paths can be reviewed"] = function()
  local _, session, show, request, responses, errors = harness()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local path = root .. "/note"
  assert(nvim.fn.writefile({ "before" }, path) == 0)
  local first = session("review", nil, root)
  show(first)
  local data = {
    toolCall = {
      kind = "edit",
      rawInput = { path = "note" },
      locations = { { path = "./note" }, { path = path } },
      content = { { type = "diff", path = path, oldText = "before", newText = "after" } },
    },
  }
  data.operation = require("louiselm.permission.gates").from_acp(data, root)
  request(first, "single", nil, data)
  MiniTest.expect.equality(errors, {})
  local lines = nvim.api.nvim_buf_get_lines(0, 0, -1, false)
  MiniTest.expect.equality(
    { lines[1], lines[#lines - 1], lines[#lines] },
    { "louiselm diff: " .. path, "-before", "+after" }
  )
  nvim.api.nvim_feedkeys("a", "mx!", false)
  MiniTest.expect.equality(responses[1].result.outcome.optionId, "allow")
end

T["multiple file edits use the unavailable preview and wait for rejection"] = function()
  local _, session, show, request, responses, errors = harness()
  local first = session("review")
  show(first)
  local a, b = nvim.fn.tempname(), nvim.fn.tempname()
  local entries = {
    { type = "diff", path = a, newText = "first text" },
    { type = "content", content = { type = "text", text = "summary" } },
    { type = "diff", path = b, newText = "second text" },
  }
  for index, tool in ipairs({
    { kind = "edit", rawInput = { path = a }, content = entries },
    { kind = "write", rawInput = { path = a, content = "first text" }, content = entries },
    { kind = "file_edit", content = entries },
    { kind = "edit", locations = { { path = a }, { path = b } }, content = { entries[1] } },
    { kind = "edit", rawInput = { path = a }, content = { entries[3] } },
    { kind = "edit", rawInput = { path = a, file_path = b, content = "first text" } },
    { kind = "edit", rawInput = { path = a, content = "first text" }, locations = { { path = a }, { path = b } } },
    {
      kind = "edit",
      rawInput = {
        path = a,
        diff = "--- a/one\n+++ b/one\n@@ -0,0 +1 @@\n+one\n--- a/two\n+++ b/two\n@@ -0,0 +1 @@\n+two\n",
      },
    },
  }) do
    local data = { toolCall = tool }
    data.operation = require("louiselm.permission.gates").from_acp(data)
    request(first, index, nil, data)
    MiniTest.expect.equality(errors, {})
    local text = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(text:find("Cannot preview this edit", 1, true) and text:find("multiple", 1, true), text)
    assert(not text:find("first text", 1, true) and not text:find("second text", 1, true))
    nvim.api.nvim_feedkeys("a0", "mx!", false)
    MiniTest.expect.equality(#responses, index - 1)
    key(nvim.api.nvim_get_current_buf(), "q")()
    MiniTest.expect.equality(responses[index], {
      id = index,
      result = { outcome = { outcome = "selected", optionId = "deny" } },
    })
  end
end

T["locations on a read request keep the ordinary choices"] = function()
  local _, session, show, request, responses = harness()
  local first = session("reader")
  show(first)
  local tool = { kind = "read", rawInput = { path = "one" }, locations = { { path = "one" }, { path = "two" } } }
  request(first, "read", nil, { operation = { kind = "unknown" }, toolCall = tool })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 2, false), { "Reject", "Allow" })
  choose(2)
  MiniTest.expect.equality(responses[1].result.outcome.optionId, "allow")
end

T["a missing edit target waits for rejection and never offers approval"] = function()
  local owner, session, show, request, responses, errors = harness()
  local first = session("missing-target")
  show(first)
  local path = nvim.fn.tempname()
  -- Same deletion as louiselm.dev.mock_agent in permission mode (louiselm-npmds).
  request(first, "edit", nil, {
    operation = { kind = "file_edit", path = path },
    toolCall = { rawInput = { path = path, diff = "--- a/mock.txt\n+++ b/mock.txt\n@@ -1 +1 @@\n-old\n+new\n" } },
  })
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(owner:active_session(), first)
  local lines = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(lines:find("Cannot preview this edit", 1, true) and lines:find("file is missing", 1, true), lines)
  assert(lines:find("reject", 1, true) and not lines:find(path, 1, true))
  assert(not lines:find("mock.txt", 1, true) and not lines:find("+new", 1, true))
  -- A lone <Nop> leaves feedkeys waiting for the next command.
  nvim.api.nvim_feedkeys("a0", "mx!", false)
  MiniTest.expect.equality(responses, {})
  nvim.api.nvim_feedkeys("d", "mx!", false)
  MiniTest.expect.equality(
    responses,
    { { id = "edit", result = { outcome = { outcome = "selected", optionId = "deny" } } } }
  )
  MiniTest.expect.equality(owner:is_active(), false)
  MiniTest.expect.equality(nvim.uv.fs_stat(path), nil)
end

T["mismatched patches and exact replacements expose no file or tool text"] = function()
  local _, session, show, request, responses, errors = harness()
  local first = session("changed-target")
  show(first)
  local path = nvim.fn.tempname()
  assert(nvim.fn.writefile({ "private disk text" }, path) == 0)
  MiniTest.finally(function()
    nvim.fn.delete(path)
  end)
  for index, tool in ipairs({
    { rawInput = { diff = "@@ -1 +1 @@\n-private old\n+private new\n" } },
    { rawInput = { diff = "@@ -1 +1 @@\n private context\n" } },
    { rawInput = { diff = "@@ -5 +5 @@\n-private old\n+private new\n" } },
    { rawInput = { old_string = "private old", new_string = "private new" } },
    {
      rawInput = { path = path },
      content = { { type = "diff", path = path, oldText = "private old", newText = "private new" } },
    },
    { path = path, content = { { type = "diff", path = path, oldText = "private old", newText = "private new" } } },
  }) do
    request(first, index, {
      { optionId = "allow", kind = "allow_once", name = "Reject" },
      { optionId = "remember", kind = "reject_always" },
    }, { operation = { kind = "file_edit", path = path }, toolCall = tool })
    MiniTest.expect.equality(errors, {})
    local lines = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(lines:find("does not match", 1, true) and lines:find("cancel", 1, true), lines)
    assert(not lines:find("private", 1, true) and not lines:find(path, 1, true))
    MiniTest.expect.equality(#responses, index - 1)
    key(nvim.api.nvim_get_current_buf(), "<Esc>")()
    MiniTest.expect.equality(responses[index], { id = index, result = { outcome = { outcome = "cancelled" } } })
  end
  MiniTest.expect.equality(nvim.fn.readfile(path), { "private disk text" })
end

T["an unreadable edit target gives a safe reason without an approval"] = function()
  local _, session, show, request, responses, errors = harness()
  local first = session("unreadable")
  show(first)
  local path = nvim.fn.tempname()
  assert(nvim.fn.mkdir(path) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(path, "d")
  end)
  request(first, "edit", nil, {
    operation = { kind = "file_edit", path = path },
    toolCall = { rawInput = { content = "private text" } },
  })
  MiniTest.expect.equality(errors, {})
  local lines = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(lines:find("cannot be read", 1, true), lines)
  assert(not lines:find("private", 1, true) and not lines:find(path, 1, true))
  key(nvim.api.nvim_get_current_buf(), "q")()
  MiniTest.expect.equality(
    responses,
    { { id = "edit", result = { outcome = { outcome = "selected", optionId = "deny" } } } }
  )
end

T["a refusal sharing an option ID with approval cancels the unreviewable request"] = function()
  local _, session, show, request, responses = harness()
  local first = session("ambiguous")
  show(first)
  request(first, "edit", {
    { optionId = "shared", kind = "allow_always" },
    { optionId = "shared", kind = "reject_once" },
  }, {
    operation = { kind = "file_edit", path = nvim.fn.tempname() },
    toolCall = { rawInput = { old_text = "absent", new_text = "replacement" } },
  })
  key(nvim.api.nvim_get_current_buf(), "q")()
  MiniTest.expect.equality(responses, { { id = "edit", result = { outcome = { outcome = "cancelled" } } } })
end

T["an explained edit mismatch follows its Session and retires its keys on cancellation"] = function()
  local owner, session, show, request, responses, errors = harness()
  local first, second = session("explained"), session("other")
  show(first)
  local data = explained_permission()
  data.operation = { kind = "file_edit", path = nvim.fn.tempname() }
  data.toolCall.rawInput = { old_text = "absent", new_text = "replacement" }
  request(first, "edit", nil, data)
  key(nvim.api.nvim_get_current_buf(), "q")()
  MiniTest.expect.equality(errors, {})
  local buffer = nvim.api.nvim_get_current_buf()
  local stale = key(buffer, "q")
  show(second)
  stale()
  show(first)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  stale()
  owner:cancel(first, { "edit" })
  request(first, "next")
  stale()
  MiniTest.expect.equality(responses, {})
  choose(1)
  MiniTest.expect.equality(
    responses,
    { { id = "next", result = { outcome = { outcome = "selected", optionId = "deny" } } } }
  )
end

T["interaction and Diff response failures are reported once by their decision owner"] = function()
  for _, kind in ipairs({ "interaction", "diff" }) do
    local owner, session, show, _, _, errors = harness()
    local messages = nvim.api.nvim_exec2("messages", { output = true }).output
    local first = session("failed-response")
    show(first)
    local function failed_response()
      return false, "private response payload"
    end
    if kind == "interaction" then
      owner:request_interaction(first, {
        request_id = "failed",
        session_id = "failed-response",
        tool_call_id = "failed-tool",
        kind = "plan_review",
      }, failed_response)
      choose(3)
    else
      local path = nvim.fn.tempname()
      nvim.fn.writefile({ "before" }, path)
      MiniTest.finally(function()
        nvim.fn.delete(path)
      end)
      owner:request(first, {
        request_id = "failed",
        operation = { kind = "file_edit", path = path },
        toolCall = { rawInput = { content = "after\n" } },
        options = { { optionId = "allow", kind = "allow_once" }, { optionId = "deny", kind = "reject_once" } },
      }, failed_response)
      key(nvim.api.nvim_get_current_buf(), "a")()
    end
    MiniTest.expect.equality(errors, { "decision response failed" })
    MiniTest.expect.equality(nvim.api.nvim_exec2("messages", { output = true }).output, messages)
    MiniTest.expect.equality(owner:is_active(), false)
  end
end

T["background requests wait without blocking the visible Session"] = function()
  local owner, session, show, request, responses, _, hosts = harness()
  local first, second = session("session-1"), session("session-2")
  show(second)
  local windows = #nvim.api.nvim_list_wins()
  request(first, "hidden")
  MiniTest.expect.equality(#nvim.api.nvim_list_wins(), windows)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), hosts[second])
  MiniTest.expect.equality(owner:is_active(), false)
  MiniTest.expect.equality(responses, {})

  request(second, "visible")
  MiniTest.expect.equality(owner:active_session(), second)
  choose(1)
  MiniTest.expect.equality(
    responses,
    { { id = "visible", result = { outcome = { outcome = "selected", optionId = "deny" } } } }
  )
  MiniTest.expect.equality(owner:is_active(), false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), hosts[second])
  show(first)
  MiniTest.expect.equality(owner:active_session(), first)
  choose(2)
  MiniTest.expect.equality(
    responses[2],
    { id = "hidden", result = { outcome = { outcome = "selected", optionId = "allow" } } }
  )
end

T["switching hides without settling and invalidates old presentation callbacks"] = function()
  local owner, session, show, request, responses = harness()
  local first, second = session("session-1"), session("session-2")
  show(first)
  request(first, "pending")
  local buffer, window = nvim.api.nvim_get_current_buf(), nvim.api.nvim_get_current_win()
  nvim.api.nvim_win_set_cursor(window, { 2, 0 })
  local stale = key(buffer, "<CR>")
  show(second)
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(window), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), true)
  MiniTest.expect.equality(owner:active_session(), nil)
  stale()
  MiniTest.expect.equality(responses, {})
  show(first)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0)[1], 2)
  stale()
  MiniTest.expect.equality(responses, {})
  key(buffer, "<CR>")()
  stale()
  MiniTest.expect.equality(
    responses,
    { { id = "pending", result = { outcome = { outcome = "selected", optionId = "allow" } } } }
  )
end

T["ordinary window navigation suspends and restores the owning Session"] = function()
  local owner, session, show, request, responses, _, hosts, window = harness()
  local first, second = session("session-1"), session("session-2")
  show(first)
  request(first, "pending")
  local picker_window = nvim.api.nvim_get_current_win()
  nvim.api.nvim_set_current_win(window)
  nvim.api.nvim_win_set_buf(window, hosts[second])
  assert(nvim.wait(1000, function()
    return not nvim.api.nvim_win_is_valid(picker_window)
  end))
  MiniTest.expect.equality(responses, {})
  MiniTest.expect.equality(owner:active_session(), nil)
  nvim.api.nvim_win_set_buf(window, hosts[first])
  assert(nvim.wait(1000, function()
    return owner:active_session() == first and nvim.api.nvim_get_current_win() ~= window
  end))
  choose(1)
  MiniTest.expect.equality(#responses, 1)
end

T["details retain requester identity and pending state through suspension"] = function()
  local owner, session, show, request, responses = harness()
  local first, second = session("session-7", "Build QA"), session("session-2")
  show(first)
  local command = { "example", string.rep("a", 120) }
  request(
    first,
    "details",
    nil,
    { operation = { kind = "command", command = command }, toolCall = { title = "Run build" } }
  )
  MiniTest.expect.equality(nvim.api.nvim_win_get_config(0).title[1][1]:find("[codex session-7] Build QA", 1, true), 1)
  MiniTest.expect.equality(
    nvim.tbl_contains(nvim.api.nvim_buf_get_lines(0, 0, -1, false), nvim.json.encode(command)),
    true
  )
  key(nvim.api.nvim_get_current_buf(), "q")()
  MiniTest.expect.equality(responses, {})
  choose(3)
  local details = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(
    nvim.api.nvim_win_get_config(0).title[1][1],
    "[codex session-7] Build QA · Request details · q/Esc: back to choices"
  )
  show(second)
  MiniTest.expect.equality(responses, {})
  show(first)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), details)
  key(details, "q")()
  choose(1)
  MiniTest.expect.equality(#responses, 1)
  MiniTest.expect.equality(owner:is_active(), false)
end

T["Session cancellation preserves queued order and ignores retired mappings"] = function()
  local owner, session, show, request, responses = harness()
  local first = session("session-1")
  show(first)
  request(first, "cancelled")
  request(first, "survivor")
  local stale = key(nvim.api.nvim_get_current_buf(), "<CR>")
  owner:cancel(first, { "cancelled" })
  stale()
  MiniTest.expect.equality(responses, {})
  MiniTest.expect.equality(owner:active_session(), first)
  choose(2)
  MiniTest.expect.equality(
    responses,
    { { id = "survivor", result = { outcome = { outcome = "selected", optionId = "allow" } } } }
  )
end

T["retirement and disposal cancel visible and hidden requests exactly once"] = function()
  local owner, session, show, request, responses = harness()
  local first, second = session("session-1"), session("session-2")
  show(first)
  request(first, "active")
  request(first, "queued")
  request(second, "other")
  local stale = key(nvim.api.nvim_get_current_buf(), "<CR>")
  owner:retire(first)
  stale()
  MiniTest.expect.equality(#responses, 2)
  show(second)
  owner:dispose()
  owner:dispose()
  request(second, "late")
  MiniTest.expect.equality(#responses, 4)
  for _, response in ipairs(responses) do
    MiniTest.expect.equality(response.result, { outcome = { outcome = "cancelled" } })
  end
end

T["rejection stays first and same-kind choices retain their exact identifiers"] = function()
  local _, session, show, request, responses = harness()
  local first = session("session-1")
  show(first)
  request(first, "options", {
    { optionId = "allow", kind = "allow_once", name = "Allow Once" },
    { optionId = "session", kind = "allow_always", name = "Allow for Session" },
    { optionId = "prefix", kind = "allow_always", name = "Allow Commands Starting With git" },
    { optionId = "deny", kind = "reject_once", name = "Reject" },
  })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, -1, false), {
    "Reject",
    "Allow Once",
    "Allow for Session",
    "Allow Commands Starting With git",
  })
  choose(4)
  MiniTest.expect.equality(responses[1].result, { outcome = { outcome = "selected", optionId = "prefix" } })
end

T["invalid requests cancel without UI and failed responders are reported"] = function()
  local owner, session, show, request, responses, errors = harness()
  local first = session("session-1")
  show(first)
  request(first, "empty", {})
  MiniTest.expect.equality(responses[1].result, { outcome = { outcome = "cancelled" } })
  owner:request(first, nil)
  MiniTest.expect.equality(errors[1], "permission request has no response callback")
  owner:request(first, { options = { { optionId = "deny", kind = "reject_once" } } }, function()
    return false, "transport closed"
  end)
  choose(1)
  MiniTest.expect.equality(errors[#errors], "decision response failed")
  MiniTest.expect.equality(owner:is_active(), false)
end

T["fast cancellation revokes visible and queued requests before scheduled cleanup"] = function()
  for _, presented in ipairs({ true, false }) do
    local owner, session, show, request, responses, errors, hosts = harness()
    local first = session("cancel-in-fast-event")
    show(first)
    if presented then
      request(first, "cancelled")
    end
    local opened = 0
    local observer = nvim.api.nvim_create_autocmd("WinNew", {
      callback = function()
        opened = opened + 1
      end,
    })
    local timer = assert(nvim.uv.new_timer())
    MiniTest.finally(function()
      nvim.api.nvim_del_autocmd(observer)
      if not timer:is_closing() then
        timer:close()
      end
    end)
    local completed, call_ok, call_error, fast = false, nil, nil, false
    timer:start(0, 0, function()
      fast = nvim.in_fast_event()
      call_ok, call_error = pcall(function()
        if not presented then
          request(first, "cancelled")
        end
        owner:cancel(first, { "cancelled" })
      end)
      completed = true
    end)
    assert(nvim.wait(1000, function()
      return completed and nvim.api.nvim_get_current_buf() == hosts[first]
    end, 1))
    MiniTest.expect.equality({ fast, call_ok, call_error }, { true, true })
    MiniTest.expect.equality(owner:is_active(), false)
    MiniTest.expect.equality({ responses, errors, opened }, { {}, {}, 0 })
    owner:dispose()
  end
end

return T
