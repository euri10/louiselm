local Events = require("louiselm.session.events")
local Transcript = require("louiselm.session.transcript")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local M = {}
local Api = {}
local Session = {}
Api.__index = Api
Session.__index = Session

local AGENT = "OpenCode"
-- Public excerpts from louiselm-bsca8.2 #11274 and louiselm-bsca8.3 #11280.
-- The command is display text. Neither the sample nor the test is executed.
local TEST_COMMAND = "nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua"
local COPY = {
  en = {
    label = "[Local replay · OpenCode 2.7.0 · Muse Ember 1.1 Free · Recorded excerpt · No Agent connected]",
    no_recording = "[Demo · Not a recording] There is no recorded reply for this text.",
    send_exactly = "Send exactly this text:",
    part = "[Demo · Not a recording] Enter sends the message, so only this part arrived.\n\nClick “Type it for me”, or type the whole request on one line.",
    first = "find and fix the calculator bug",
    retry = "Try the calculator fix again.",
    check = "Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.",
    proposal = "Fixing your calculator bug — reading the module to locate the fault.",
    again = "Retrying the fix — `add` should sum, not subtract.",
    fixed = "Fixed `lua/calculator.lua`: `M.add` was subtracting (`left - right`); changed to `left + right`, matching `tests/calculator_spec.lua` which expects `add(2, 3) == 5`.",
    reading = "Checking your calculator against `add(2,3)==5` — reading the implementation and spec.",
    answer = "Yes. `lua/calculator.lua` defines `add(left, right)` returning `left + right`, so `add(2, 3)` returns `5`, satisfying the assertion in `tests/calculator_spec.lua`.",
    excerpt = "Recording · Shortened assignments and replies",
    decisions = "[A] Approve both once    [R] Reject    [q] Leave pending",
    permissions = "The edit and the test needed separate approval.",
    coordinate = [[Use the louiselm-sessions skill. Coordinate two LouiseLM Sessions, Fix and Tests. Propose both assignments together for my review before starting either worker. Do not use built-in helpers.

Use OpenCode and explicitly select opencode/muse-ember-1.1-free for both workers. Verify your identity using OPENCODE_SESSION_ID and session.identity(). Use scripts/session-control.

Fix should correct the addition bug in lua/calculator.lua only. Tests should run the existing test on the saved fix using nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua without editing anything.

Give me the assignment review command. After approval, collect both reports and review the result. Start each worker only once.]],
    followup = "Check calc-fix and calc-tests. Read both final reports and review the result. Do not start new workers.",
    fix = "Correct the addition bug in lua/calculator.lua only. […] Edit no other file, do not edit tests.",
    tests = "Do not edit anything. First read lua/calculator.lua and wait/poll (bounded, up to about 2 minutes) until the saved fix is present (M.add returns left + right) […] Do not rerun, retry until passing, or change any file.",
    fix_report = "[…] changed `return left - right` to `return left + right` in `M.add`.",
    tests_report = "**Yes, the test passed on the saved fix.**",
    review = "Independent review confirms `lua/calculator.lua:4` is `return left + right` and the test assertion is unchanged.",
  },
  ["zh-CN"] = {
    label = "[本地回放 · OpenCode 2.7.0 · Muse Ember 1.1 Free · 录制片段的中文翻译 · 未连接 Agent]",
    no_recording = "[演示 · 非录制内容] 这段文字没有录制的回复。",
    send_exactly = "请准确发送以下文字：",
    part = "[演示 · 非录制内容] 按 Enter 会发送消息，所以只收到了这一部分。\n\n请点击“帮我输入”，或者复制完整请求后粘贴。",
    first = "查找并修复计算器错误。",
    retry = "请再次尝试修复计算器。",
    check = "阅读 lua/calculator.lua 和 tests/calculator_spec.lua。已保存的代码满足 add(2, 3) == 5 吗？请简要说明。不要编辑文件或运行命令。",
    proposal = "正在修复计算器错误。我正在阅读模块，查找问题。",
    again = "正在重新尝试修复。`add` 应该做加法，而不是减法。",
    fixed = "已修复 `lua/calculator.lua`。`M.add` 原来做减法（`left - right`），现在改为 `left + right`，符合 `tests/calculator_spec.lua` 中 `add(2, 3) == 5` 的预期。",
    reading = "正在检查计算器是否满足 `add(2,3)==5`。我正在阅读实现和测试文件。",
    answer = "是的。`lua/calculator.lua` 中的 `add(left, right)` 返回 `left + right`，所以 `add(2, 3)` 返回 `5`，满足 `tests/calculator_spec.lua` 中的断言。",
    excerpt = "录制回放 · 分工与回复均有删节，已译成中文",
    decisions = "[A] 一次批准两项分工    [R] 拒绝    [q] 暂不决定",
    permissions = "编辑和测试需要分别批准。",
    coordinate = [[请使用 louiselm-sessions 技能。协调两个 LouiseLM Session，分别是 Fix 和 Tests。先把两项分工一起交给我审查，再启动任何一个工作 Session。不要使用内置助手。

两个工作 Session 都要使用 OpenCode，并明确选择 opencode/muse-ember-1.1-free。用 OPENCODE_SESSION_ID 和 session.identity() 验证你的身份。使用 scripts/session-control。

Fix 只修复 lua/calculator.lua 中的加法错误。Tests 要在修复保存后，用 nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua 运行已有的测试，不得编辑任何内容。

请告诉我审查分工的命令。批准后，收集两份报告并审查结果。每个工作 Session 只启动一次。]],
    followup = "检查 calc-fix 和 calc-tests。阅读两份最终报告并审查结果。不要启动新的工作 Session。",
    fix = "只修复 lua/calculator.lua 中的加法错误。[…] 不要编辑其他文件，也不要编辑测试。",
    tests = "不要编辑任何内容。先阅读 lua/calculator.lua，等待并轮询（最多约 2 分钟），直到修复已保存（M.add 返回 left + right）[…] 不要重复运行，不要重试到通过为止，也不要更改任何文件。",
    fix_report = "[…] 在 `M.add` 中将 `return left - right` 改为 `return left + right`。",
    tests_report = "**是的，测试在已保存的修复上通过了。**",
    review = "独立审查确认 `lua/calculator.lua:4` 是 `return left + right`，测试断言没有变化。",
  },
}

-- The recording applies only to these exact bytes, including the final newline.
local BROKEN = [[local M = {}

function M.add(left, right)
  return left - right
end

return M
]]
local FIXED = BROKEN:gsub("left %- right", "left + right")
local SPEC = [[local calculator = require("calculator")

assert(calculator.add(2, 3) == 5)
]]
local DIFF = "@@ -4 +4 @@\n-  return left - right\n+  return left + right\n"

---@param path string
---@return string? content
---@return string? error_message
local function read_file(path)
  local stat = nvim.uv.fs_stat(path)
  if stat == nil or stat.type ~= "file" then
    return nil, "demo project is missing " .. path
  end
  local file, open_error = io.open(path, "rb")
  if file == nil then
    return nil, "could not read demo file: " .. tostring(open_error)
  end
  local content, read_error = file:read("*a")
  file:close()
  if content == nil then
    return nil, "could not read demo file: " .. tostring(read_error)
  end
  local buffer = nvim.fn.bufnr(path)
  if buffer ~= -1 and nvim.api.nvim_buf_is_loaded(buffer) then
    local lines = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
    local bytes = table.concat(lines, "\n") .. (nvim.bo[buffer].endofline and "\n" or "")
    if nvim.bo[buffer].modified or bytes ~= content then
      return nil, "demo buffer differs from the saved file"
    end
  end
  return content
end

---Check both saved files and any loaded buffers without executing the sample.
---@param root string Disposable sample directory.
---@return "broken"|"fixed"|nil state Nil on missing, stale or unexpected content.
---@return string? error_message
function M.sample_state(root)
  local code, code_error = read_file(root .. "/lua/calculator.lua")
  if not code then
    return nil, code_error
  end
  local spec, spec_error = read_file(root .. "/tests/calculator_spec.lua")
  if not spec then
    return nil, spec_error
  end
  if spec ~= SPEC or (code ~= BROKEN and code ~= FIXED) then
    return nil, "demo files differ from the recording"
  end
  return code == FIXED and "fixed" or "broken"
end

---@param path string
---@param content string
---@return boolean written
---@return string? error_message
local function write_file(path, content)
  local file, open_error = io.open(path, "wb")
  if file == nil then
    return false, "could not write demo file: " .. tostring(open_error)
  end
  local written, write_error = file:write(content)
  local closed, close_error = file:close()
  if written == nil or not closed then
    return false, "could not write demo file: " .. tostring(write_error or close_error)
  end
  return true
end

---@param value unknown
---@return boolean present
local function has_prompt_text(value)
  if type(value) == "string" then
    return value ~= ""
  end
  if type(value) ~= "table" then
    return false
  end
  for _, block in ipairs(value) do
    if type(block) == "table" then
      if type(block.text) == "string" and block.text ~= "" then
        return true
      end
      if type(block.uri) == "string" and block.uri ~= "" then
        return true
      end
      if type(block.resource) == "table" and has_prompt_text({ block.resource }) then
        return true
      end
    end
  end
  return false
end

-- Enter sends in Chat, so a typed request cannot keep its blank lines.
-- Chinese text has no space where its lines join. Compare without any spacing.
local function same_words(text, expected)
  return type(text) == "string" and text:gsub("%s+", "") == expected:gsub("%s+", "")
end

local function is_part(prompt, expected)
  local last = prompt[#prompt]
  local parts = nvim.split(expected or "", "\n\n", { plain = true })
  return #parts > 1
    and type(last) == "table"
    and nvim.iter(parts):any(function(part)
      return same_words(last.text, part)
    end)
end

-- Chat prepends the initial buffer context. Only the user text is a prompt.
local function matches(prompt, display_text, expected, path)
  if not expected or (display_text ~= nil and not same_words(display_text, expected)) then
    return false
  end
  local last = prompt[#prompt]
  if type(last) ~= "table" or last.type ~= "text" or not same_words(last.text, expected) then
    return false
  end
  return #prompt == 1
    or (
      #prompt == 2
      and type(prompt[1]) == "table"
      and prompt[1].type == "text"
      and prompt[1].text == "Current buffer: " .. path
    )
end

---@param self table
---@param status louiselm.session.Status
local function set_status(self, status)
  if self.state.status == "disposed" or self.state.status == status then
    return
  end
  local previous_status = self.state.status
  self.state.status = status
  self.emitter:emit({
    type = "state_changed",
    session_id = self.state.id,
    data = { status = status, previous_status = previous_status },
  })
end

---@param self table
---@param event_type louiselm.session.EventType
---@param data unknown
local function emit(self, event_type, data)
  self.emitter:emit({ type = event_type, session_id = self.state.id, data = data })
end

---@param self table
---@param turn_id string
---@param result "dispatched"|"cancelled"
local function settle_admission(self, turn_id, result)
  emit(self, "admission_settled", {
    turn_id = turn_id,
    result = result,
    requested = {},
    confirmed = {},
    options = {},
    requests = {},
    elapsed_ms = 0,
  })
end

---@param self table
---@param result table?
---@param error_message string?
local function complete_turn(self, result, error_message)
  self.turn_done_turn = self.state.current_turn
  local callback = self.prompt_callback
  self.prompt_callback = nil
  if error_message ~= nil then
    emit(self, "error", { message = error_message, can_continue = false })
  end
  if self.state.status == "disposed" then
    return
  end
  set_status(self, "ready")
  if result ~= nil and self.state.status ~= "disposed" then
    emit(self, "turn_done", result)
  end
  if callback ~= nil and self.state.status ~= "disposed" then
    callback(result, error_message)
  end
end

local function reply(self, revision, message, continuation)
  local label = continuation and "" or self.api.copy.label
  if self.api.coordinator then
    label = label .. "\n" .. self.api.copy.excerpt
  end
  emit(self, "chunk", { content = { type = "text", text = label .. "\n\n" .. message } })
  return self.revision == revision and self.state.status ~= "disposed"
end

local function reported(worker)
  return worker and worker.stage == "reported" and worker.state.status == "ready"
end

---@param self table
---@param revision integer
---@param outcome "allowed"|"rejected"|"cancelled"|"changed"
local function finish_turn(self, revision, outcome)
  if self.revision ~= revision or self.state.status == "disposed" then
    return
  end
  local status = outcome == "allowed" and "completed" or "cancelled"
  local tool_id = self.active_tool
  self.active_tool = nil
  if tool_id ~= nil then
    emit(self, "tool_call_finished", { toolCallId = tool_id, title = self.tool_title, status = status })
    if self.revision ~= revision or self.state.status == "disposed" then
      return
    end
  end
  self.pending_permission = nil
  if self.worker then
    if outcome == "allowed" then
      if not reply(self, revision, self.api.copy[self.worker .. "_report"]) then
        return
      end
      self.stage = "reported"
    else
      self.stage = "stopped"
      self.notice = outcome
    end
  elseif outcome == "allowed" then
    if self.stage == "retry" then
      self.stage = "fixed"
      if not reply(self, revision, self.api.copy.fixed) then
        return
      end
    else
      -- Only the second acceptance was recorded.
      self.stage = "early"
    end
  elseif outcome == "rejected" then
    self.notice = self.stage == "retry" and "again" or nil
    self.stage = "retry"
  else
    self.notice = outcome
  end
  -- OpenCode ended the refused turn as cancelled. The normal queue decides
  -- whether earlier waiting work needs review before another dispatch.
  local turn_id = self.state.turn_id
  local cancelled = outcome ~= "allowed"
  complete_turn(self, { stopReason = cancelled and "cancelled" or "end_turn" })
  if self.queue ~= nil and turn_id ~= nil then
    self.queue:target_result(turn_id, cancelled)
  end
end

---@param self table
---@param revision integer
local function request_permission(self, revision)
  local test = self.worker == "tests"
  local tool_id = (test and "demo-test-" or "demo-edit-") .. self.state.current_turn
  if not self.worker then
    local message = self.stage == "retry" and self.api.copy.again or self.api.copy.proposal
    if not reply(self, revision, message) then
      return
    end
  end
  self.active_tool = tool_id
  self.tool_title = test and "Tests · Recording" or "Fix calculator.add"
  local kind = test and "execute" or "edit"
  emit(self, "tool_call_started", {
    toolCallId = tool_id,
    title = self.tool_title,
    kind = kind,
    status = "pending",
  })
  if self.revision ~= revision or self.state.status ~= "prompting" then
    return
  end
  local permission = { answered = false }
  self.pending_permission = permission
  set_status(self, "waiting_permission")
  if self.revision ~= revision or self.state.status ~= "waiting_permission" then
    return
  end
  local event = {
    type = "permission_requested",
    session_id = self.state.id,
    data = {
      request_id = "demo-permission-" .. self.state.current_turn,
      operation = test and { kind = "command", command = { TEST_COMMAND } }
        or { kind = "file_edit", path = self.calculator_path, diff = DIFF },
      policy_decision = "ask",
      options = {
        { optionId = "reject-once", kind = "reject_once", name = "Reject" },
        { optionId = "allow-once", kind = "allow_once", name = "Allow once" },
      },
      toolCall = {
        toolCallId = tool_id,
        kind = kind,
        title = self.tool_title,
        rawInput = test and { command = TEST_COMMAND } or { path = self.calculator_path, diff = DIFF },
      },
    },
    respond = function(result)
      if permission.answered then
        return false, "permission request was already answered"
      end
      if self.revision ~= revision or self.state.status == "disposed" then
        return false, "permission request is no longer active"
      end
      local outcome = type(result) == "table" and type(result.outcome) == "table" and result.outcome or nil
      local selected = outcome ~= nil and outcome.outcome == "selected" and outcome.optionId or nil
      local cancelled = outcome ~= nil and outcome.outcome == "cancelled"
      if selected ~= "allow-once" and selected ~= "reject-once" and not cancelled then
        return false, "demo permission response must select an advertised option"
      end
      permission.answered = true
      self.permission_event = nil
      emit(self, "permission_resolved", { request_ids = { "demo-permission-" .. self.state.current_turn } })
      self.api.schedule(80, function()
        if self.revision ~= revision or self.state.status == "disposed" then
          return
        end
        if
          M.sample_state(self.api.project_root) ~= (test and "fixed" or "broken")
          or (test and not reported(self.api.fix))
        then
          finish_turn(self, revision, "changed")
        elseif selected ~= "allow-once" then
          finish_turn(self, revision, cancelled and "cancelled" or "rejected")
        elseif test then
          -- Approval reveals the recorded report. The command is never dispatched.
          finish_turn(self, revision, "allowed")
        else
          local written, write_error = write_file(self.calculator_path, FIXED)
          if not written then
            self.pending_permission = nil
            if self.worker then
              self.stage = "stopped"
            end
            complete_turn(self, nil, write_error)
            return
          end
          local buffer = nvim.fn.bufnr(self.calculator_path)
          if buffer ~= -1 and nvim.api.nvim_buf_is_loaded(buffer) then
            nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, nvim.fn.readfile(self.calculator_path))
            nvim.bo[buffer].modified = false
          end
          finish_turn(self, revision, "allowed")
        end
      end)
      return true
    end,
  }
  self.permission_event = event
  self.emitter:emit(event)
end

-- Both assignments start at approval. Only Tests waits for the saved edit.
local function after_fix(api)
  local tests = api.tests
  if tests.stage ~= "waiting_fix" or tests.state.status ~= "prompting" then
    return
  end
  if reported(api.fix) and M.sample_state(api.project_root) == "fixed" then
    tests.stage = "tests"
    request_permission(tests, tests.revision)
  elseif api.fix.state.status == "ready" or api.fix.state.status == "disposed" then
    finish_turn(tests, tests.revision, "cancelled")
  end
end

local function replay(self, revision, prompt, display_text)
  if self.revision ~= revision or self.state.status ~= "prompting" then
    return
  end
  local copy, stage = self.api.copy, self.stage
  if self.worker and self.state.current_turn == 1 then
    if self.worker == "tests" then
      self.stage = "waiting_fix"
      after_fix(self.api)
    elseif M.sample_state(self.api.project_root) == "broken" then
      request_permission(self, revision)
    else
      finish_turn(self, revision, "changed")
    end
    return
  end
  local expected
  if stage == "first" or stage == "retry" or stage == "check" or stage == "coordinate" then
    expected = copy[stage]
  elseif stage == "waiting" and reported(self.api.fix) and reported(self.api.tests) then
    expected = copy.followup
  end
  if not matches(prompt, display_text, expected, self.calculator_path) then
    local part = is_part(prompt, expected)
    self.notice = part and "part" or "mismatch"
    local message = part and copy.part or copy.no_recording
    if expected and not part then
      message = message .. "\n\n" .. copy.send_exactly .. "\n\n" .. expected
    end
    emit(self, "chunk", { content = { type = "text", text = message } })
    if self.revision ~= revision or self.state.status == "disposed" then
      return
    end
    complete_turn(self, { stopReason = "end_turn" })
    return
  end
  local state, err = M.sample_state(self.api.project_root)
  local expected_state = (stage == "check" or stage == "waiting") and "fixed" or "broken"
  if state ~= expected_state then
    self.notice = "changed"
    complete_turn(self, nil, err or "demo file does not match this step")
    return
  end
  if stage == "coordinate" then
    self.stage = "pending"
  elseif stage == "waiting" then
    if not reply(self, revision, copy.review) then
      return
    end
    self.stage = "reviewed"
  elseif stage == "check" then
    if not reply(self, revision, copy.reading) or not reply(self, revision, copy.answer, true) then
      return
    end
    self.stage = "checked"
  else
    request_permission(self, revision)
    return
  end
  complete_turn(self, { stopReason = "end_turn" })
end

---Subscribe to typed events from this browser-local Session.
---@param callback louiselm.session.EventCallback
---@return fun() unsubscribe
function Session:on(callback)
  return self.emitter:on(callback)
end

---Return a copy of this browser-local Session state.
---@return louiselm.session.State state
function Session:inspect()
  return nvim.deepcopy(self.state)
end

---The local replay has no recorded usage.
---@param callback louiselm.session.UsageHistoryCallback
function Session:usage_history(callback)
  self.api.schedule(0, function()
    callback({})
  end)
end

---Inspect waiting work in this browser-local Session.
---@return table state
function Session:queue_inspect()
  return self.queue and self.queue:inspect()
    or {
      revision = 0,
      entries = {},
      pending = false,
      paused = self.queue_pause_reason ~= nil,
      uncertain = false,
      reason = self.queue_pause_reason,
    }
end

local function ensure_queue(self)
  if self.queue == nil then
    -- The browser has no durable queue store. The Queue itself owns all state;
    -- this scheduled acknowledgement never writes or promises restart recovery.
    local store = {
      save = function(_, _, _, _, done)
        self.api.schedule(0, done)
      end,
    }
    local queue, err = require("louiselm.session.queue").new(self, store)
    if queue == nil then
      return nil, err
    end
    self.queue = queue
    if self.queue_pause_reason ~= nil then
      queue:pause(self.queue_pause_reason)
      self.queue_pause_reason = nil
    end
  end
  return self.queue
end

---Admit work to the in-memory Session queue.
---@param prompt louiselm.session.Prompt
---@param callback fun(id: string?, error_message?: string)
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message
function Session:enqueue(prompt, callback, metadata, display_text, contexts)
  if self.state.status == "starting" or self.state.status == "disposed" or self.state.status == "error" then
    return false, "session is not available for queue admission"
  end
  local queue, err = ensure_queue(self)
  if queue == nil then
    return false, err
  end
  return queue:enqueue(
    prompt,
    metadata,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback
  )
end

---Cancel a reviewed waiting instruction.
---@param id string
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_cancel(id, revision, callback)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:cancel(id, revision, callback)
end

---Move a reviewed waiting instruction.
---@param id string
---@param position integer
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_move(id, position, revision, callback)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:move(id, position, revision, callback)
end

---Replace a reviewed waiting instruction.
---@param id string
---@param revision integer
---@param prompt louiselm.session.Prompt
---@param callback fun(changed: boolean, error_message?: string)
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message
function Session:queue_replace(id, revision, prompt, callback, metadata, display_text, contexts)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:replace(
    id,
    revision,
    prompt,
    metadata,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback
  )
end

---Resume a paused and reviewed queue.
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_continue(revision, callback)
  if self.queue == nil then
    return false, "Session has no queue"
  end
  return self.queue:continue(revision, callback)
end

---Rename this browser-local Session.
---@param name string
---@return boolean renamed
---@return string? error_message
function Session:set_name(name)
  if self.state.status == "disposed" then
    return false, "session is disposed"
  end
  if type(name) ~= "string" or name == "" then
    return false, "session name must be a non-empty string"
  end
  self.state.name = name
  emit(self, "state_changed", { status = self.state.status })
  return true
end

---Start one deterministic browser-local turn.
---@param prompt louiselm.session.Prompt
---@param callback? fun(result: unknown, error?: string)
---@param _metadata? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@return string? request_id
---@return string? error_message
function Session:prompt(prompt, callback, _metadata, display_text)
  if self.state.status ~= "ready" then
    return nil, "session is not ready"
  end
  if not has_prompt_text(prompt) then
    return nil, "prompt must contain non-empty text or context"
  end
  self.state.current_turn = self.state.current_turn + 1
  self.revision = self.revision + 1
  local revision = self.revision
  local turn_id = self.state.id .. "-turn-" .. self.state.current_turn
  self.notice = nil
  prompt = type(prompt) == "string" and { { type = "text", text = prompt } } or nvim.deepcopy(prompt)
  self.state.turn_id = turn_id
  if self.queue ~= nil and self.queue.replacement_starting and self.queue.replacement_turn_id == nil then
    self.queue.replacement_turn_id = turn_id
  end
  self.turn_done_turn = nil
  self.prompt_callback = callback
  self.recording_turn = { id = turn_id, dispatched = false }
  set_status(self, "prompting")
  self.api.schedule(120, function()
    if self.revision ~= revision or self.state.status ~= "prompting" then
      return
    end
    if
      self.queue ~= nil
      and self.queue.replacement_turn_id == turn_id
      and not self.queue:replacement_authorized(turn_id)
    then
      complete_turn(self, nil, "replacement authorization changed before dispatch")
      return
    end
    self.recording_turn.dispatched = true
    settle_admission(self, turn_id, "dispatched")
    if self.revision ~= revision or self.state.status ~= "prompting" then
      return
    end
    emit(self, "prompt_dispatched", {
      turn_id = turn_id,
      prompt = prompt,
      display_text = display_text,
      queue_entry = self.queue and self.queue:entry_for_turn(turn_id) or nil,
    })
    replay(self, revision, prompt, display_text)
  end)
  return turn_id
end

local function cancel_turn(self)
  if self.state.status == "ready" and self.queue ~= nil then
    local state = self.queue:inspect()
    if state.pending or #state.entries > 0 or state.active ~= nil then
      self.queue:pause("turn stopped; review the queue")
      return true
    end
  end
  if self.state.status ~= "prompting" and self.state.status ~= "waiting_permission" then
    return false, "session is not prompting"
  end
  if self.queue ~= nil then
    self.queue:record_stop(self.state.turn_id, "requesting")
  else
    self.queue_pause_reason = "turn stopped; review the queue"
  end
  self.notice = "cancelled"
  if self.recording_turn ~= nil and not self.recording_turn.dispatched then
    local turn_id = self.state.turn_id
    self.revision = self.revision + 1
    settle_admission(self, turn_id, "cancelled")
    if self.state.status ~= "disposed" then
      complete_turn(self, { stopReason = "cancelled" })
      if self.queue ~= nil then
        self.queue:record_stop(turn_id, "not_sent")
      end
    end
    return true
  end
  if self.pending_permission ~= nil then
    self.pending_permission.answered = true
    self.permission_event = nil
    emit(self, "permission_cancelled", { request_ids = { "demo-permission-" .. self.state.current_turn } })
  end
  self.revision = self.revision + 1
  local revision = self.revision
  set_status(self, "cancelling")
  self.api.schedule(40, function()
    finish_turn(self, revision, "cancelled")
  end)
  return true
end

---Cancel the active browser-local turn.
---@return boolean cancelled
---@return string? error_message
function Session:cancel()
  if self.queue ~= nil and self.state.turn_id ~= nil then
    self.queue:veto_replacement(self.state.turn_id)
  end
  return cancel_turn(self)
end

---Reserve the reviewed replacement in this browser-local Session.
---@param turn_id string
---@param prompt louiselm.session.Prompt
---@param callback fun(id: string?, error_message?: string)
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message
function Session:stop_and_send(turn_id, prompt, callback, metadata, display_text, contexts)
  if self.state.turn_id ~= turn_id or self.turn_done_turn == self.state.current_turn then
    return false, "turn changed; review it again"
  end
  if self.state.status ~= "prompting" and self.state.status ~= "waiting_permission" then
    return false, "turn is not active"
  end
  local queue, err = ensure_queue(self)
  if queue == nil then
    return false, err
  end
  return queue:stop_and_send(
    turn_id,
    prompt,
    metadata,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback,
    function()
      return cancel_turn(self)
    end
  )
end

---Reject configuration changes because this introductory Session advertises none.
---@return nil
---@return string error_message
function Session:set_config_option()
  return nil, "demo session advertises no configuration options"
end

---Dispose this browser-local Session and suppress late scheduled events.
---@return boolean disposed
function Session:dispose()
  if self.state.status == "disposed" then
    return true
  end
  self.revision = self.revision + 1
  if self.pending_permission ~= nil and not self.pending_permission.answered then
    self.pending_permission.answered = true
    emit(self, "permission_cancelled", { request_ids = { "demo-permission-" .. self.state.current_turn } })
  end
  self.pending_permission = nil
  self.permission_event = nil
  self.active_tool = nil
  self.prompt_callback = nil
  set_status(self, "disposed")
  if self.queue ~= nil then
    self.queue:dispose()
  end
  self.api:remove_session(self.state.id)
  self.emitter:clear()
  return true
end

---@param self table
---@param id string
function Api:remove_session(id)
  self.sessions[id] = nil
  for index, candidate in ipairs(self.order) do
    if candidate == id then
      table.remove(self.order, index)
      return
    end
  end
end

---Create a local Session. The first Session starts the selected exercise.
---@param agent_name string
---@param options? louiselm.session.Options
---@param ready_callback? fun(session: louiselm.session.Session?, error?: string)
---@return table? session
---@return string? error_message
function Api:create_session(agent_name, options, ready_callback)
  if self.disposed then
    return nil, "demo API is disposed"
  end
  if agent_name ~= AGENT then
    return nil, "unknown demo Agent '" .. tostring(agent_name) .. "'"
  end
  options = options or {}
  if type(options) ~= "table" then
    return nil, "session options must be a table"
  end
  local first = self.sessions[self.order[1]]
  local stage = "unrecorded"
  if not first then
    stage = self.exercise == 2 and "coordinate" or "first"
  elseif first.stage == "fixed" and #self.order == 1 then
    stage = "check"
  end
  self.next_id = self.next_id + 1
  local id = "demo-" .. self.next_id
  local session = setmetatable({
    api = self,
    emitter = Events.new(),
    transcript = Transcript.new(),
    revision = 0,
    permission_queue = {},
    interactions = {},
    calculator_path = self.project_root .. "/lua/calculator.lua",
    client = { agent_capabilities = {} },
    stage = stage,
    state = {
      id = id,
      name = options.name or id,
      source = "new",
      agent = agent_name,
      acp_session_id = "replay-" .. self.next_id,
      status = "ready",
      working_dir = options.cwd or self.project_root,
      current_turn = 0,
      config_options = {},
      commands = {},
      skills_policy = "off",
      embedded_context = true,
    },
  }, Session)
  session:on(function(event)
    session.transcript:record(event)
    if session.queue ~= nil then
      session.queue:observe(event)
    end
  end)
  if type(options.on_event) == "function" then
    session:on(options.on_event)
  end
  self.sessions[id] = session
  self.order[#self.order + 1] = id
  if stage == "coordinate" then
    self.coordinator = session
  end
  if ready_callback ~= nil then
    self.schedule(0, function()
      if session:inspect().status ~= "disposed" then
        ready_callback(session)
      end
    end)
  end
  return session
end

---Look up one live demo Session.
---@param id string
---@return table? session
function Api:get_session(id)
  return self.sessions[id]
end

---Return live demo Session ids in creation order.
---@return string[] ids
function Api:list_sessions()
  return nvim.deepcopy(self.order)
end

---Return the placeholder Agent's currently unobserved limits state.
---@param agent_name string
---@return table? state
---@return string? error_message
function Api:inspect_agent_limits(agent_name)
  if agent_name ~= AGENT then
    return nil, "unknown demo Agent '" .. tostring(agent_name) .. "'"
  end
  return { agent = agent_name, status = "not_observed" }
end

---Asynchronously report the placeholder Agent's limits state.
---@param agent_name string
---@param callback fun(state: table, error?: string)
---@return boolean started
---@return string? error_message
function Api:refresh_agent_limits(agent_name, callback)
  local state, state_error = self:inspect_agent_limits(agent_name)
  if state == nil then
    return false, state_error
  end
  if type(callback) ~= "function" then
    return false, "limits callback must be a function"
  end
  self.schedule(0, function()
    if not self.disposed then
      callback(state)
    end
  end)
  return true
end

---Subscribe to placeholder Agent limits changes.
---@param callback fun(state: table)
---@return fun()? unsubscribe
---@return string? error_message
function Api:on_agent_limits(callback)
  if type(callback) ~= "function" then
    return nil, "limits callback must be a function"
  end
  -- Chat always subscribes, but a replay has no live limits to publish.
  return function() end
end

---Return no remembered permissions; the demo never persists choices.
---@return table[] rules
function Api:list_permissions()
  return {}
end

---Select the language used by future recorded transcript content.
---@param language "en"|"zh-CN"
---@return boolean selected
---@return string? error_message
function Api:set_language(language)
  if COPY[language] == nil then
    return false, "unknown demo language '" .. tostring(language) .. "'"
  end
  self.language = language
  self.copy = COPY[language]
  return true
end

---Reject permission revocation because the demo persists no choices.
---@return boolean revoked
---@return string error_message
function Api:revoke_permission()
  return false, "demo stores no permissions"
end

---Dispose all browser-local Sessions.
---@return boolean disposed
function Api:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  if self.review then
    self.review:dispose()
  end
  local ids = nvim.deepcopy(self.order)
  for _, id in ipairs(ids) do
    local session = self.sessions[id]
    if session ~= nil then
      session:dispose()
    end
  end
  return true
end

---Create the browser-local demo API. It never starts a process or Provider connection.
---@param options table `{ project_root, schedule?, language?, exercise? }`.
---@return table? api
---@return string? error_message
function M.new(options)
  if type(options) ~= "table" then
    return nil, "demo options must be a table"
  end
  for key in pairs(options) do
    if key ~= "project_root" and key ~= "schedule" and key ~= "language" and key ~= "exercise" then
      return nil, "unknown demo option '" .. tostring(key) .. "'"
    end
  end
  if type(options.project_root) ~= "string" or options.project_root == "" then
    return nil, "demo project_root must be a non-empty string"
  end
  if options.schedule ~= nil and type(options.schedule) ~= "function" then
    return nil, "demo schedule must be a function"
  end
  if options.exercise ~= nil and options.exercise ~= 1 and options.exercise ~= 2 then
    return nil, "unknown demo exercise"
  end
  local language = options.language or "en"
  if COPY[language] == nil then
    return nil, "unknown demo language '" .. tostring(language) .. "'"
  end
  local project_root = nvim.fs.normalize(nvim.fn.fnamemodify(options.project_root, ":p"))
  local api = setmetatable({
    project_root = project_root,
    exercise = options.exercise or 1,
    language = language,
    copy = COPY[language],
    schedule = options.schedule or function(_, callback)
      nvim.schedule(callback)
    end,
    sessions = {},
    order = {},
    next_id = 0,
    disposed = false,
  }, Api)
  return api, nil
end

---@param message string?
local function report_error(message)
  if message ~= nil then
    nvim.notify("louiselm demo: " .. message, nvim.log.levels.ERROR)
  end
end

-- Expose only progress on the owning chat buffer. Never infer a decision
-- from text in a transcript or draft.
local function watch(chat, session)
  local buffer = chat:buffer(session.state.id)
  local function publish()
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.b[buffer].louiselm_replay = {
        worker = session.worker,
        stage = session.stage,
        turn = session.state.current_turn,
        notice = session.notice,
        status = session.state.status,
      }
    end
  end
  session:on(function(event)
    if event.type == "state_changed" then
      publish()
    end
  end)
  publish()
  return publish
end

local function start_workers(api, chat, copy)
  local roles = { "fix", "tests" }
  for _, role in ipairs(roles) do
    local name = role == "fix" and "Fix" or "Tests"
    local worker, err = api:create_session(AGENT, { name = name .. " · Muse Ember 1.1 Free" })
    if not worker then
      return false, err
    end
    worker.worker = role
    worker.stage = role
    api[role] = worker
    local attached, attach_error = chat:attach(worker, { background = true })
    if not attached then
      worker:dispose()
      return false, attach_error
    end
    watch(chat, worker)
  end
  for _, role in ipairs(roles) do
    local turn, err = api[role]:prompt(copy.excerpt .. "\n" .. copy[role], function()
      after_fix(api)
    end)
    if not turn then
      return false, err
    end
  end
  return true
end

-- Use the same inspector and keys as ui.coordination.present_assignment.
-- Its live form requires private launch details and calls the text exact.
local function review_assignments(api, chat, publish)
  local coordinator = api.coordinator
  if
    not coordinator
    or coordinator.stage ~= "pending"
    or coordinator.state.status ~= "ready"
    or chat:buffer(coordinator.state.id) ~= nvim.api.nvim_get_current_buf()
  then
    report_error("No assignments to review. Follow the guide.")
    return
  end
  if api.review then
    api.review:dispose()
  end
  local copy = api.copy
  local lines = { copy.excerpt, copy.decisions, copy.permissions, "", "Fix", copy.fix, "", "Tests", copy.tests }
  local prompt = require("louiselm.ui.decision_prompt").new()
  local opened, err = prompt:inspect(lines, "Review assignments", function()
    api.review = nil
  end)
  if not opened or not prompt.buffer then
    prompt:dispose()
    report_error(err or "Could not open the review.")
    return
  end
  api.review = prompt
  if prompt.window then
    nvim.wo[prompt.window].linebreak = true
    -- Whole words need more rows. Keep the end of the last assignment visible.
    prompt:fit()
  end
  nvim.b[prompt.buffer].louiselm_assignments = true
  local function decide(approve)
    if api.review ~= prompt or not prompt:contains_current() then
      return
    end
    local unchanged = nvim.deep_equal(lines, nvim.api.nvim_buf_get_lines(prompt.buffer, 0, -1, false))
    api.review = nil
    prompt:dispose()
    if coordinator.stage ~= "pending" or coordinator.state.status ~= "ready" then
      return
    end
    if not unchanged or M.sample_state(api.project_root) ~= "broken" then
      coordinator.stage = "stopped"
      coordinator.notice = "changed"
    elseif not approve then
      coordinator.stage = "coordinate"
      coordinator.notice = "rejected"
    else
      coordinator.stage = "waiting"
      coordinator.notice = nil
      local started, start_error = start_workers(api, chat, copy)
      if not started then
        coordinator.stage = "stopped"
        report_error(start_error)
      end
    end
    publish()
  end
  local options = { buffer = prompt.buffer, silent = true, nowait = true }
  nvim.keymap.set("n", "A", function()
    decide(true)
  end, options)
  nvim.keymap.set("n", "R", function()
    decide(false)
  end, options)
end

---@param api table
---@param chat louiselm.ui.Chat
local function register_commands(api, chat, publish)
  nvim.api.nvim_create_user_command("LouiselmReviewAssignments", function()
    review_assignments(api, chat, publish)
  end, { desc = "Review the recorded Fix and Tests assignments", force = true })
  nvim.api.nvim_create_user_command("LouiselmDemoLanguage", function(command)
    local _, language_error = api:set_language(command.args)
    report_error(language_error)
  end, { desc = "Select recorded transcript language", force = true, nargs = 1 })
  nvim.api.nvim_create_user_command("LouiselmSessionNew", function()
    local first = api.sessions[api.order[1]]
    if not first or first.stage ~= "fixed" or #api.order ~= 1 then
      report_error("Follow the guide to open the second Session.")
      return
    end
    local session, session_error =
      chat:new_session(AGENT, { cwd = api.project_root, name = "Check calculator · Muse Ember 1.1 Free" })
    if session then
      watch(chat, session)
    else
      report_error(session_error)
    end
  end, { desc = "Create a separate louiselm demo Session", force = true })
  nvim.api.nvim_create_user_command("LouiselmSessionSwitch", function()
    local _, switch_error = chat:switch_session()
    report_error(switch_error)
  end, { desc = "Switch between louiselm demo Sessions", force = true })
  nvim.api.nvim_create_user_command("LouiselmCancel", function()
    local _, cancel_error = chat:cancel()
    report_error(cancel_error)
  end, { desc = "Stop the current louiselm demo turn", force = true })
  nvim.api.nvim_create_user_command("LouiselmStopAndSend", function()
    local _, send_error = chat:stop_and_send()
    report_error(send_error)
  end, { desc = "Stop the demo turn and send the current draft", force = true })
  nvim.api.nvim_create_user_command("LouiselmQueue", function()
    local _, queue_error = chat:manage_queue()
    report_error(queue_error)
  end, { desc = "Inspect and manage the demo Session queue", force = true })
  nvim.api.nvim_create_user_command("LouiselmSessionId", function()
    local id, id_error = chat:session_id()
    if id ~= nil then
      nvim.notify(id, nvim.log.levels.INFO)
    else
      report_error(id_error)
    end
  end, { desc = "Show the current demo Session id", force = true })
end

---Open LouiseLM's real chat UI on a disposable browser-local Session.
---@param options table `{ project_root, language?, exercise? }`.
---@return table? runtime
---@return string? error_message
function M.start(options)
  local api, api_error = M.new(options)
  if api == nil then
    return nil, api_error
  end
  local calculator_path = api.project_root .. "/lua/calculator.lua"
  nvim.cmd.edit(nvim.fn.fnameescape(calculator_path))
  local Chat = require("louiselm.ui.chat")
  local chat, chat_error = Chat.new(api, {
    agents = { AGENT },
    markdown_highlighting = false,
    start_insert_on_switch = false,
  })
  if chat == nil then
    api:dispose()
    return nil, chat_error
  end
  local name = options.exercise == 2 and "Coordinator" or "Fix calculator"
  local session, session_error =
    chat:new_session(AGENT, { cwd = api.project_root, name = name .. " · Muse Ember 1.1 Free" })
  if session == nil then
    chat:dispose()
    return nil, session_error
  end
  if not api.coordinator then
    local attached, context_error =
      chat:queue_context({ label = "buffer: " .. calculator_path, text = "Current buffer: " .. calculator_path })
    if not attached then
      chat:dispose()
      api:dispose()
      return nil, context_error
    end
  end
  register_commands(api, chat, watch(chat, session))
  return { api = api, chat = chat, session = session }
end

return M
