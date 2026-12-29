local Context = require("louiselm.ui.context")
local Catalog = require("louiselm.ui.context.catalog")
local Instructions = require("louiselm.instructions")
local Attention = require("louiselm.ui.attention")
local Decisions = require("louiselm.ui.chat.decisions")
local DecisionPrompt = require("louiselm.ui.decision_prompt")
local Inspector = require("louiselm.ui.chat.inspector")
local Limits = require("louiselm.ui.limits")
local Status = require("louiselm.ui.chat.status")
local Decorations = require("louiselm.ui.chat.decorations")
local ChatBuffer = require("louiselm.ui.chat.buffer")
local BugReport = require("louiselm.ui.bug_report")
local Draft = require("louiselm.ui.chat.draft")
local Handoffs = require("louiselm.ui.chat.handoff")
local Edit = require("louiselm.ui.chat.edit")
local Picker = require("louiselm.ui.picker")
local Skills = require("louiselm.skills")
local Transcript = require("louiselm.session.transcript")
local OutputProvenance = require("louiselm.output_provenance")
local PrivateFile = require("louiselm.private_file")
local Usage = require("louiselm.routing.usage")

---@class louiselm.ui.PendingPrompt
---@field turn_id? string Stable Session submission ID, assigned when prompt returns.
---@field text string Submitted text, excluding context chips.
---@field contexts louiselm.ui.ContextItem[] Exact resolved context for the submission.
---@field draft louiselm.ui.ChatDraft Captured staged ownership.
---@field revision integer Input revision before admission began.
---@field phase? louiselm.routing.PhaseMetadata Explicit phase for this submission.
---@field acp_session_id? string
---@field settlement? louiselm.session.AdmissionSettlementEvent Settlement observed before prompt returns.
---@field source_session_id? string Handoff source for the reviewed submission.

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.ui.ChatOptions
---@field agents? string[] Agent names shown by the new-session picker.
---@field skills? louiselm.skills.Skill[] Skills shown by the invocation picker.
---@field skill_paths? string[] Skill roots resolved for each new inject Session and when its picker opens.
---@field initial_contexts? louiselm.ui.ContextItem[] Context queued for every new session.
---@field skill_catalog? string Hidden catalog held for the first accepted model prompt in a new inject session.
---@field instructions_file? string Instructions path resolved for each new Session.
---@field instructions_context? louiselm.ui.ContextItem Explicit instructions overriding instructions_file.
---@field workflow? louiselm.routing.Coordinator Phase-aware routing coordinator.
---@field attention? boolean Explicit durable Attention opt-in; defaults to false.
---@field attention_paste? louiselm.ui.AttentionPaste Shared paste dispatcher required when Attention is enabled.
---@field markdown_highlighting? boolean Whether chat buffers start Markdown tree-sitter highlighting; defaults to true.
---@field start_insert_on_switch? boolean Whether switching to a chat starts Insert mode; defaults to true.
---@field decisions? louiselm.ui.Decisions Shared permission owner; the caller retains its lifecycle.

---@class louiselm.ui.AttachOptions
---@field background? boolean Keep the current buffer and skip the initial options picker; explicit focus and options remain available.

---@class louiselm.ui.SessionChoice
---@field id string Local Session ID, accepted by :LouiselmSessionClose.
---@field label string Display snapshot for this picker opening.

---@class louiselm.ui.ChatView
---@field edit_buffer? integer Private prompt edit draft
---@field edit_enabled? boolean Buffer-local command installed
---@field renderer louiselm.ui.ChatBuffer Buffer lifecycle and presentation coordinates.
---@field session louiselm.session.Session Attached session.
---@field source_buffer integer Fallback source for context commands invoked inside Chat.
---@field cancel_file_scan? fun() Cancel the search until the file picker opens.
---@field draft louiselm.ui.ChatDraft Staged content and queued text, independent of buffer coordinates.
---@field workflow_phase? louiselm.routing.PhaseMetadata Last phase-tagged skill used by this view.
---@field tool_inspect_windows table<integer, boolean> Floating raw-payload windows owned by this chat.
---@field setup_shown boolean Whether the initial options overview was offered.
---@field options_revision? integer Invalidates pending option-history pickers.
---@field failure_timer? louiselm.ui.LimitsTimer Redraw this Session when retry becomes available.
---@field rendered_turn_id? string Completion already rendered in this buffer, for exact focus acknowledgement.
---@field replay_active boolean Whether session/load history is still arriving.
---@field checked_edits? table<string, boolean> Tool completions already handled by this view.
---@field replay_message_id? string Distinguish adjacent replayed prompts from chunks of one prompt.
---@field replay_user_open boolean Whether consecutive replayed user chunks belong to the current historical turn.
---@field replay_turn integer Number of historical user turns replayed into this view.
---@field restored_usage table<integer, louiselm.session.TurnUsage> Persisted presentation usage by historical turn.
---@field replay_events? { event: louiselm.session.Event, state: louiselm.session.State?, cancelled?: boolean }[] UI events waiting for asynchronous usage history.
---@field transcript louiselm.session.Transcript Full, untruncated record of this session's turns.
---@field input_revision integer Revision of the editable input, including staged-context changes.
---@field submit_hint_namespace? integer Present while a retry hint is visible.
---@field queuing_revision? integer Draft already submitted but still visible until the queue acknowledges it.
---@field suppress_input_revision? boolean A Chat-owned buffer update is not a new operator edit.
---@field closing? boolean Waiting for the Session's durable Disposal fence.
---@field last_queue_error? string Last queue diagnostic rendered in this view.
---@field pending_admission? louiselm.ui.PendingPrompt Captured input awaiting local dispatch settlement.
---@field unsubscribe fun() Session event listener removal function.
---@field last_forensics_path string? Path of the most recently collected Forensics record for this session.
---@field resuming? louiselm.session.Session Pending replacement owned until load succeeds or this view closes.
---@field resume_permission_modes? louiselm.session.ResumePermissionMode[] Validated replacement choices retained after a failed load.
---@field resume_choice? table Ownership token for an explicit replacement-policy picker.

---@class louiselm.ui.Chat
---@field api louiselm.session.Api Session API used to create sessions.
---@field notify_error fun(message: string) Error notification scoped to this Chat.
---@field agents string[] Agent names for the picker.
---@field agent_commands table<string, string> Commands the Agent picker can check on Neovim's PATH.
---@field skills louiselm.skills.Skill[] Skills for the invocation picker.
---@field skill_paths string[] Skill roots resolved for each new inject Session and when its picker opens.
---@field skill_warning_signature string? Last reported discovery diagnostics, for notification deduplication.
---@field initial_contexts louiselm.ui.ContextItem[] Context queued for every new session.
---@field skill_catalog? string Hidden catalog copied only into brand-new inject sessions.
---@field instructions_file? string Instructions path resolved for each new Session.
---@field instructions_context? louiselm.ui.ContextItem Explicit instructions overriding instructions_file.
---@field decorations louiselm.ui.ChatDecorations Shared reply labels and activity summaries.
---@field markdown_highlighting boolean Whether chat buffers start Markdown tree-sitter highlighting.
---@field start_insert_on_switch boolean Whether switching to a chat starts Insert mode.
---@field attention? louiselm.ui.Attention Shared durable Attention controller when enabled.
---@field decisions louiselm.ui.Decisions Permission presentation and responder lifecycle.
---@field owns_decisions boolean Whether Disposal owns the permission controller.
---@field session_picker_suspension? table Navigation hold owned by the pending Session picker.
---@field usage louiselm.routing.Usage Persistent measured usage ledger.
---@field workflow? louiselm.routing.Coordinator Phase-aware routing coordinator.
---@field views table<string, louiselm.ui.ChatView> Views by local session id.
---@field view_order string[] Attached session ids in display order.
---@field tool_inspect_windows table<integer, boolean> Floating raw-payload windows owned by this chat.
---@field limits_buffers table<string, integer> Account-limit detail buffers by Agent.
---@field limits_alerts table<string, table<string, integer>> Emitted threshold ranks by Agent and reset cycle.
---@field limits_refreshing table<string, boolean> Agents with a refresh in flight.
---@field limits_timers table<string, louiselm.ui.LimitsTimer> Pending reset-expiry timers by Agent.
---@field limits_unsubscribe fun() Agent-limit observer removal function.
---@field markdown_reads table<fun(), louiselm.ui.ChatView> In-flight transcript provenance reads.
---@field winbars table<integer, string> Previous window bars by window id.
---@field winbar_targets table<integer, table<integer, string|false|louiselm.ui.LimitsTarget|louiselm.ui.OptionsTarget|louiselm.ui.ResumeTarget>> Click targets by window and minwid.
---@field winbar_resize_autocmd? integer Resize observer removed on disposal.
---@field winbar_hover_targets table<integer, {first: integer, last: integer, buffer: integer, text: string, bar: string}> Session identity spans by window.
---@field winbar_hover_window? integer Non-focusable Session identity tooltip.
---@field winbar_hover_source? integer Window whose identity is shown.
---@field winbar_hover_namespace? integer Mouse observer removed on disposal.
---@field focus_autocmd? integer Editor focus observer.
---@field unfocused? boolean Editor has lost foreground focus.
---@field winbar_hover_autocmd? integer Tooltip dismissal observer.
---@field current_id string? Currently displayed session id.
---@field resume_discovery? {session?: louiselm.session.Session, cancel?: louiselm.session.CancelDiscovery, loading?: louiselm.ui.DecisionPrompt} Pending discovery/load owned by this chat.
---@field overview? louiselm.ui.OverviewState Current-Session sidebar owned by this chat.
---@field handoffs louiselm.ui.Handoffs Review buffers and takeover validation.
---@field disposed boolean Whether the chat UI has been disposed.
---@field attach fun(self: louiselm.ui.Chat, session: louiselm.session.Session, options?: louiselm.ui.AttachOptions): boolean, string? Attach or focus a session.
---@field buffer fun(self: louiselm.ui.Chat, session_id?: string): integer? Return a session buffer.
---@field is_attached fun(self: louiselm.ui.Chat, session_id: string): boolean, string? Check an attached Session identity.
---@field inspect_tool fun(self: louiselm.ui.Chat): boolean, string? Open the raw payload under the cursor.
---@field inspect_mcp fun(self: louiselm.ui.Chat): boolean, string? Inspect MCP server names, transports, and configuration status.
---@field switch fun(self: louiselm.ui.Chat, session_id: string): boolean, string? Focus an attached session.
---@field winbar_click fun(self: louiselm.ui.Chat, target: integer, clicked_window?: integer): boolean, string? Follow a winbar click target.
---@field switch_session fun(self: louiselm.ui.Chat): boolean, string? Pick an attached session and focus it.
---@field close_session fun(self: louiselm.ui.Chat, session_ids?: string[]): boolean, string? Close the current Session, or confirm and close an explicit group.
---@field discard_empty_background fun(self: louiselm.ui.Chat, session_id: string) Release an untouched background view after its Session is disposed.
---@field staged_context fun(self: louiselm.ui.Chat): table<louiselm.session.Session, louiselm.ui.StagedContext> Report Staged context by attached Session.
---@field cancel fun(self: louiselm.ui.Chat): boolean, string? Cancel the current session turn.
---@field stop_and_send fun(self: louiselm.ui.Chat): boolean?, string? Stop the reviewed turn and reserve the visible draft.
---@field manage_queue fun(self: louiselm.ui.Chat): boolean, string? Inspect and edit the current Session queue.
---@field session_options fun(self: louiselm.ui.Chat): boolean, string? Open the current session options overview.
---@field show_limits fun(self: louiselm.ui.Chat, agent_name?: string): boolean, string? Inspect one configured Agent's account limits.
---@field manage_permissions fun(self: louiselm.ui.Chat): boolean, string? Inspect and revoke remembered permission rules.
---@field rename_session fun(self: louiselm.ui.Chat, name: string): boolean, string? Rename the current session.
---@field session_id fun(self: louiselm.ui.Chat): string?, string? Return the current agent-scoped ACP session identifier.
---@field collect_forensics fun(self: louiselm.ui.Chat, callback?: fun(path: string?, error_message?: string)): boolean, string? Collect and queue a Forensics resource link.
---@field latest_forensics_path fun(self: louiselm.ui.Chat): string?, string? Return the most recently collected Forensics record path for the current session.
---@field to_markdown fun(self: louiselm.ui.Chat, session_id: string?, path: string?, callback: fun(path: string?, error_message: string?)): fun()?, string? Export Markdown with sent context and proposed plans. Confirm replacement with Keep selected by default.
---@field open_handoff fun(self: louiselm.ui.Chat, target_session: louiselm.session.Session, source_session_id?: string): integer?, string? Open an editable Handoff brief and compacted context for a target Session.
---@field submit_handoff fun(self: louiselm.ui.Chat, buffer: integer): boolean, string? Start admission with one filled takeover task. The review closes on dispatch and stays editable after refusal.
---@field set_config_option fun(self: louiselm.ui.Chat, id: string, value: string|boolean, callback?: fun(options: louiselm.session.ConfigOption[]?, error?: string)): string|number?, string? Change an idle session option.
---@field set_auto fun(self: louiselm.ui.Chat, enabled: boolean, callback?: fun(error?: string)): boolean, string? Persist the current Session's routing choice.
---@field submit fun(self: louiselm.ui.Chat, text?: string): boolean?, string? Submit the current prompt to its Session queue.
---@field queue_context fun(self: louiselm.ui.Chat, item: louiselm.ui.ContextItem): boolean, string? Queue context for the next prompt.
---@field mention_buffer fun(self: louiselm.ui.Chat): boolean, string? Queue the invoking buffer path, falling back to the source inside Chat.
---@field send_selection fun(self: louiselm.ui.Chat, buffer?: integer): boolean, string? Queue the active or completed Visual selection.
---@field mention_diagnostics fun(self: louiselm.ui.Chat): boolean, string? Queue diagnostics from the invoking buffer or Chat source.
---@field pick_file fun(self: louiselm.ui.Chat, root?: string): boolean, string? Queue the picked file in the Session that opened the picker.
---@field pick_skill fun(self: louiselm.ui.Chat): boolean, string? Pick and queue a skill invocation.
---@field new_session fun(self: louiselm.ui.Chat, agent_name?: string, options?: louiselm.session.Options): louiselm.session.Session?, string? Create a session, using the picker when needed.
---@field hand_off fun(self: louiselm.ui.Chat): boolean, string? Hand the current session's reviewed transcript off to another configured agent.
---@field recover_hit fun(self: louiselm.ui.Chat, hit: louiselm.ui.RecallHit, fallback: fun(reason:string)) Switch or recover a Recall hit.
---@field resume_session fun(self: louiselm.ui.Chat, all_workspaces?: boolean): boolean, string? Recover the current stopped Session or discover a prior ACP session.
---@field resume_current_session fun(self: louiselm.ui.Chat): boolean, string? Reload the current stopped conversation and retain its draft.
---@field session_overview fun(self: louiselm.ui.Chat): boolean, string? Open a left sidebar with the invoking Session's modified files and edition lines.
---@field dispose fun(self: louiselm.ui.Chat): boolean Dispose buffers and listeners.

local M = {}
local Chat = {}
Chat.__index = Chat

---@class louiselm.ui.LimitsTimer
---@field is_closing fun(self: louiselm.ui.LimitsTimer): boolean
---@field start fun(self: louiselm.ui.LimitsTimer, timeout: integer, repeat_interval: integer, callback: fun())
---@field stop fun(self: louiselm.ui.LimitsTimer)
---@field close fun(self: louiselm.ui.LimitsTimer)

---Copy a caller-owned array, rejecting a sparse table and any item `build` refuses.
---The density check is not pedantry: these values cross the headless session API, and a
---hole would silently truncate every later read that trusts `#value`.
---@generic T
---@param value unknown
---@param invalid string Error when the value is not a table.
---@param sparse string Error when the table has holes or non-sequential keys.
---@param build fun(item: unknown, index: integer): T?, string? Copy one item, or reject it.
---@return T[]? values
---@return string? error_message
local function copy_dense(value, invalid, sparse, build)
  if value == nil then
    return {}
  end
  if type(value) ~= "table" then
    return nil, invalid
  end
  local values = {}
  for index, item in ipairs(value) do
    local built, build_error = build(item, index)
    if built == nil then
      return nil, build_error
    end
    values[index] = built
  end
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key > #value or key % 1 ~= 0 then
      return nil, sparse
    end
  end
  return values
end

---@param value unknown
---@param label string
---@return string[]? values
---@return string? error_message
local function copy_string_array(value, label)
  local invalid = "chat " .. label .. " must be a string[]"
  return copy_dense(value, invalid, "chat " .. label .. " must be a dense string[]", function(item)
    if type(item) ~= "string" or item == "" then
      return nil, invalid
    end
    return item
  end)
end

---@param value unknown
---@return louiselm.skills.Skill[]? skills
---@return string? error_message
local function copy_skills(value)
  return copy_dense(
    value,
    "chat skills must be a skill[]",
    "chat skills must be a dense skill[]",
    function(skill, index)
      if
        type(skill) ~= "table"
        or type(skill.name) ~= "string"
        or skill.name == ""
        or type(skill.description) ~= "string"
        or type(skill.path) ~= "string"
      then
        return nil, string.format("chat skill at index %d is malformed", index)
      end
      return {
        name = skill.name,
        description = skill.description,
        path = skill.path,
        explicit_only = skill.explicit_only == true,
        phase = skill.phase,
      }
    end
  )
end

---@param item unknown
---@return boolean valid
local function is_context_item(item)
  return type(item) == "table"
    and type(item.label) == "string"
    and (type(item.text) == "string" or type(item.uri) == "string")
end

---@param value unknown
---@return louiselm.ui.ContextItem[]? contexts
---@return string? error_message
local function copy_initial_contexts(value)
  return copy_dense(
    value,
    "chat initial contexts must be a context[]",
    "chat initial contexts must be a dense context[]",
    function(item, index)
      if not is_context_item(item) then
        return nil, string.format("chat initial context at index %d is malformed", index)
      end
      return { label = item.label, text = item.text, uri = item.uri }
    end
  )
end

---@param value string
---@return string line
local function single_line(value)
  return (value:gsub("[\r\n]", " "))
end

-- A select provider closes the picker a new one replaces, which would answer an open
-- permission request without a choice. Commands that open their own picker refuse while
-- a decision is presented instead of queueing behind it: a decision can open a nested
-- picker of its own, and the way out of a stuck decision must never be queued behind it.
local DECISION_OPEN_ERROR = "a louiselm permission decision is open; answer it first"
local DEFAULT_HIGHLIGHTS = {
  LouiselmAcpValue = "Identifier",
  LouiselmDerivedValue = "Number",
  LouiselmStatusReady = "DiagnosticOk",
  LouiselmStatusActive = "DiagnosticInfo",
  LouiselmStatusWarning = "DiagnosticWarn",
  LouiselmStatusError = "DiagnosticError",
}

local function setup_highlights()
  for name, link in pairs(DEFAULT_HIGHLIGHTS) do
    nvim.api.nvim_set_hl(0, name, { default = true, link = link })
  end
end

local ACTIVE_TURN_STATUS = {
  admitting = true,
  configuring = true,
  preparing = true,
  prompting = true,
  running = true,
  waiting_permission = true,
  cancelling = true,
}

---@param value number
---@return string
local function format_number(value)
  if value % 1 == 0 then
    return string.format("%.0f", value)
  end
  return tostring(value)
end

---@param agent string
---@param acp_session_id string
---@return string
local function report_id(agent, acp_session_id)
  return agent .. "/" .. acp_session_id
end

---@param session louiselm.session.DiscoveredSession
---@return string? subject
local function discovered_session_subject(session)
  local title = session.title
  if title == nil then
    return nil
  end
  title = title:match("^%s*(.-)%s*$") or ""
  if title:sub(1, #"<skills_instructions>") == "<skills_instructions>" then
    local closing = "</available_skills>"
    local closing_start = title:find(closing, 1, true)
    if closing_start == nil then
      return nil
    end
    title = title:sub(closing_start + #closing)
  end
  title = title:match("^%s*(.-)%s*$") or ""
  if title:sub(1, 2) == "[@" then
    local closing = title:find(")", 3, true)
    if closing ~= nil then
      title = title:sub(closing + 1)
    end
  elseif title:sub(1, #"[Resource link:") == "[Resource link:" then
    local closing = title:find("]", #"[Resource link:" + 1, true)
    if closing ~= nil then
      title = title:sub(closing + 1)
    end
  end
  title = single_line(title):match("^%s*(.-)%s*$") or ""
  if title == "" or title == session.session_id then
    return nil
  end
  return title
end

---@param session louiselm.session.DiscoveredSession
---@return string
local function discovered_session_summary(session)
  local parts = {}
  if session.name ~= nil then
    parts[1] = single_line(session.name)
  end
  parts[#parts + 1] = report_id(single_line(session.agent), single_line(session.session_id))
  if session.updated_at ~= nil then
    parts[#parts + 1] = "updated=" .. single_line(session.updated_at)
  end
  parts[#parts + 1] = "cwd=" .. single_line(session.cwd)
  local subject = discovered_session_subject(session)
  if subject ~= nil then
    parts[#parts + 1] = subject
  end
  return table.concat(parts, " · ")
end

---@param errors louiselm.session.DiscoveryError[]
---@return string
local function discovery_error_summary(errors)
  local messages = {}
  for _, discovery_error in ipairs(errors) do
    local agent = discovery_error.agent
    messages[#messages + 1] = agent and agent .. ": " .. discovery_error.message or discovery_error.message
  end
  return table.concat(messages, "; ")
end

-- Explicitly retained timeout drafts remain reachable for recovery (louiselm-plqid).
---@param self louiselm.ui.Chat
---@param exclude? string
---@return louiselm.session.State[]
local function listed_sessions(self, exclude)
  local states = {}
  for _, id in ipairs(self.view_order) do
    local view = self.views[id]
    if view and id ~= exclude then
      local state = view.session:inspect()
      if state.status ~= "disposed" or state.disposal_reason then
        states[#states + 1] = state
      end
    end
  end
  return states
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param win integer
---@return string
local function chat_winbar(self, view, win)
  local state = view.session:inspect()
  local limits_state = self.api:inspect_agent_limits(state.agent)
  local limits
  if limits_state ~= nil then
    local text, group = Limits.summary(limits_state)
    if text ~= nil and group ~= nil then
      limits = { text = text, group = group }
    end
  end
  local backgrounds = listed_sessions(self, state.id)
  local width = nvim.api.nvim_win_get_width(win)
  local base, limits_agent, options_visible, agent_span, resume_visible =
    Status.session_winbar(state, limits, width - Status.background_width(backgrounds))
  local available = width
    - nvim.api.nvim_eval_statusline(base, { winid = win, use_winbar = true, maxwidth = 100000 }).width
  local winbar, targets = Status.layout_winbar(
    base,
    limits_agent,
    backgrounds,
    available,
    options_visible and state.id or nil,
    resume_visible and state.id or nil
  )
  self.winbar_targets[win] = targets
  self.winbar_hover_targets[win] = agent_span
      and state.acp_session_id
      and {
        first = agent_span.first,
        last = agent_span.last,
        buffer = view.renderer.buffer,
        text = report_id(state.agent, state.acp_session_id),
        bar = winbar,
      }
    or nil
  return winbar
end

---@param self louiselm.ui.Chat
local function close_winbar_hover(self)
  if self.winbar_hover_window ~= nil and nvim.api.nvim_win_is_valid(self.winbar_hover_window) then
    nvim.api.nvim_win_close(self.winbar_hover_window, true)
  end
  self.winbar_hover_window = nil
  self.winbar_hover_source = nil
end

---@param self louiselm.ui.Chat
local function update_winbar_hover(self)
  if self.disposed then
    return
  end
  local mouse = nvim.fn.getmousepos()
  local target = self.winbar_hover_targets[mouse.winid]
  if
    not nvim.o.mousemoveevent
    or target == nil
    or mouse.winrow ~= 1
    or mouse.line ~= 0
    or mouse.wincol < target.first
    or mouse.wincol > target.last
    or not nvim.api.nvim_win_is_valid(mouse.winid)
    or nvim.api.nvim_win_get_buf(mouse.winid) ~= target.buffer
    or nvim.api.nvim_get_option_value("winbar", { win = mouse.winid }) ~= target.bar
  then
    close_winbar_hover(self)
    return
  end
  if
    self.winbar_hover_source == mouse.winid
    and self.winbar_hover_window ~= nil
    and nvim.api.nvim_win_is_valid(self.winbar_hover_window)
  then
    return
  end
  close_winbar_hover(self)
  local text = single_line(target.text)
  local width = math.max(1, math.min(nvim.fn.strdisplaywidth(text), nvim.o.columns - 2))
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.bo[buffer].bufhidden = "wipe"
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { text })
  nvim.bo[buffer].modifiable = false
  self.winbar_hover_window = nvim.api.nvim_open_win(buffer, false, {
    relative = "win",
    win = mouse.winid,
    row = 0,
    col = target.first - 1,
    width = width,
    height = math.max(1, math.ceil(nvim.fn.strdisplaywidth(text) / width)),
    style = "minimal",
    border = "single",
    focusable = false,
    noautocmd = true,
  })
  nvim.wo[self.winbar_hover_window].wrap = true
  self.winbar_hover_source = mouse.winid
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param win integer
local function render_winbar(self, view, win)
  if not nvim.api.nvim_win_is_valid(win) or nvim.api.nvim_win_get_buf(win) ~= view.renderer.buffer then
    return
  end
  if self.winbars[win] == nil then
    self.winbars[win] = nvim.api.nvim_get_option_value("winbar", { win = win })
  end
  local previous = self.winbar_hover_targets[win]
  local bar = chat_winbar(self, view, win)
  local target = self.winbar_hover_targets[win]
  if
    self.winbar_hover_source == win
    and (
      previous == nil
      or target == nil
      or previous.text ~= target.text
      or previous.first ~= target.first
      or previous.last ~= target.last
    )
  then
    close_winbar_hover(self)
  end
  nvim.api.nvim_set_option_value("winbar", bar, { win = win })
end

---@param self louiselm.ui.Chat
local function render_winbars(self)
  for _, win in ipairs(nvim.api.nvim_list_wins()) do
    local buffer = nvim.api.nvim_win_get_buf(win)
    for _, id in ipairs(self.view_order) do
      local view = self.views[id]
      if view ~= nil and view.renderer.buffer == buffer then
        render_winbar(self, view, win)
        break
      end
    end
  end
end

---@param view louiselm.ui.ChatView
local function cancel_failure_timer(view)
  local timer = view.failure_timer
  view.failure_timer = nil
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

-- A reset changes the explanation only. Never resolve a turn or dispatch work.
---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param state louiselm.session.State
local function schedule_failure_reset(self, view, state)
  cancel_failure_timer(view)
  local reset = state.session_failure and state.session_failure.resets_at
  local now = os.time()
  if not reset or reset <= now then
    return
  end
  local timer
  timer = nvim.defer_fn(function()
    if view.failure_timer ~= timer or self.disposed then
      return
    end
    view.failure_timer = nil
    if nvim.api.nvim_buf_is_valid(view.renderer.buffer) then
      view.renderer:header(view.session:inspect())
      render_winbars(self)
    end
  end, math.ceil((reset - now) * 1000))
  view.failure_timer = timer
end

local schedule_limits_expiry

---@param self louiselm.ui.Chat
---@param state louiselm.session.LimitsState
local function handle_limits_state(self, state)
  if self.disposed then
    return
  end
  local buffer = self.limits_buffers[state.agent]
  if buffer ~= nil then
    if nvim.api.nvim_buf_is_valid(buffer) then
      Limits.update(buffer, state)
    else
      self.limits_buffers[state.agent] = nil
    end
  end
  local alerts, seen = Limits.threshold_alerts(state, self.limits_alerts[state.agent] or {})
  self.limits_alerts[state.agent] = seen
  for _, alert in ipairs(alerts) do
    local level = alert.level == "error" and nvim.log.levels.ERROR or nvim.log.levels.WARN
    nvim.notify("louiselm: " .. alert.message, level)
  end
  render_winbars(self)
  schedule_limits_expiry(self, state)
end

---@param self louiselm.ui.Chat
---@param agent_name string
local function close_limits_timer(self, agent_name)
  local timer = self.limits_timers[agent_name]
  self.limits_timers[agent_name] = nil
  if timer ~= nil and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

---@param self louiselm.ui.Chat
---@param state louiselm.session.LimitsState
schedule_limits_expiry = function(self, state)
  close_limits_timer(self, state.agent)
  if state.status ~= "fresh" or state.snapshot == nil then
    return
  end
  local expires_at
  for _, bucket in ipairs(state.snapshot.buckets) do
    for _, window in ipairs(bucket.windows) do
      if window.resets_at ~= nil and (expires_at == nil or window.resets_at < expires_at) then
        expires_at = window.resets_at
      end
    end
  end
  if expires_at == nil then
    return
  end
  ---@type louiselm.ui.LimitsTimer
  local timer = assert(nvim.uv.new_timer())
  self.limits_timers[state.agent] = timer
  timer:start(math.max(1, (expires_at - os.time()) * 1000 + 10), 0, function()
    timer:stop()
    timer:close()
    if self.limits_timers[state.agent] == timer then
      self.limits_timers[state.agent] = nil
    end
    nvim.schedule(function()
      if self.disposed then
        return
      end
      local current = self.api:inspect_agent_limits(state.agent)
      if current ~= nil then
        handle_limits_state(self, current)
      end
    end)
  end)
end

---@param self louiselm.ui.Chat
---@param agent_name string
local function refresh_limits(self, agent_name)
  if self.limits_refreshing[agent_name] then
    return
  end
  self.limits_refreshing[agent_name] = true
  local started = self.api:refresh_agent_limits(agent_name, function(state)
    self.limits_refreshing[agent_name] = nil
    -- ACP process callbacks are fast events; UI work belongs on the main loop.
    nvim.schedule(function()
      handle_limits_state(self, state)
    end)
  end)
  if not started then
    self.limits_refreshing[agent_name] = nil
  end
end

---@param self louiselm.ui.Chat
local function restore_winbars(self)
  close_winbar_hover(self)
  self.winbar_hover_targets = {}
  for win, value in pairs(self.winbars) do
    if nvim.api.nvim_win_is_valid(win) then
      nvim.api.nvim_set_option_value("winbar", value, { win = win })
    end
  end
  self.winbars = {}
  self.winbar_targets = {}
end

-- 'showmode' can immediately cover a command-line message in Insert mode.
---@param view louiselm.ui.ChatView
---@param message string
local function submit_hint(view, message)
  local buffer = view.renderer.buffer
  if nvim.api.nvim_get_current_buf() ~= buffer then
    return
  end
  local namespace = nvim.api.nvim_create_namespace("louiselm.chat.submit_hint")
  view.submit_hint_namespace = namespace
  nvim.api.nvim_buf_set_extmark(buffer, namespace, nvim.api.nvim_win_get_cursor(0)[1] - 1, 0, {
    id = 1,
    virt_lines_above = true,
    virt_lines = { { { message, "DiagnosticInfo" } } },
  })
end

---@param view louiselm.ui.ChatView
local function clear_submit_hint(view)
  if view.submit_hint_namespace then
    nvim.api.nvim_buf_del_extmark(view.renderer.buffer, view.submit_hint_namespace, 1)
    view.submit_hint_namespace = nil
  end
end

---A partial set of identical labels cannot identify the surviving snapshots.
---Only an explicit removal changes that set. Never retry a send from the picker.
---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@return string? text
---@return string? error_message
local function reconcile_draft(self, view)
  if not nvim.api.nvim_buf_is_loaded(view.renderer.buffer) then
    return nil, "context target Chat buffer is no longer loaded"
  end
  local visible = view.renderer:prompt_text()
  local text, err = view.draft:reconcile(visible)
  if text ~= nil then
    return text
  end
  if self.decisions:is_active() then
    self.notify_error(DECISION_OPEN_ERROR)
    return nil, DECISION_OPEN_ERROR
  end
  local choices = {}
  for index, item in ipairs(view.draft.contexts) do
    choices[index] = { index = index, label = item.label }
  end
  if view.draft.pending_skill then
    choices[#choices + 1] = { index = #choices + 1, label = "skill: " .. view.draft.pending_skill.name }
  end
  local revision = view.input_revision
  Picker.select(choices, {
    prompt = "Nothing sent. Remove an attachment (in staging order)",
    format_item = function(choice)
      return "Remove " .. choice.index .. ". " .. single_line(choice.label)
    end,
  }, function(choice)
    if
      choice == nil
      or self.disposed
      or self.views[view.session:inspect().id] ~= view
      or not nvim.api.nvim_buf_is_loaded(view.renderer.buffer)
      or view.input_revision ~= revision
      or view.renderer:prompt_text() ~= visible
    then
      return
    end
    local remaining, conflict = view.draft:reconcile(visible, choice.index)
    if remaining == nil then
      view.input_revision = view.input_revision + 1
      nvim.notify("louiselm: " .. conflict, nvim.log.levels.WARN)
      return
    end
    view.renderer:set_prefix(view.draft.context_prefix, remaining)
  end)
  return nil, err
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param item louiselm.ui.ContextItem
---@return boolean queued
---@return string? error_message
local function queue_context(self, view, item)
  if not is_context_item(item) then
    return false, "context item must contain a label and a text or uri string"
  end
  if self.disposed or self.views[view.session:inspect().id] ~= view then
    return false, "context target Session is no longer available"
  end
  local text, err = reconcile_draft(self, view)
  if text == nil then
    return false, err
  end
  view.draft:add_context(item)
  view.renderer:set_prefix(view.draft.context_prefix, text)
  return true
end

---Stage a picker selection and render its prefix through the buffer owner.
---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param skill louiselm.skills.Skill
---@param native boolean
---@return boolean queued
---@return string? error_message
local function queue_skill(self, view, skill, native)
  if self.disposed or self.views[view.session:inspect().id] ~= view then
    return false, "chat UI is disposed"
  end
  local text, err = reconcile_draft(self, view)
  if text == nil then
    return false, err
  end
  local stage_error = view.draft:select_skill(skill, native)
  view.renderer:set_prefix(view.draft.context_prefix, text)
  view.workflow_phase = skill.phase
  return true, stage_error
end

---@param self louiselm.ui.Chat
---@param lines string[]
---@return integer window
local function open_payload_inspector(self, lines)
  local window
  window = Inspector.open(lines, function()
    self.tool_inspect_windows[window] = nil
  end)
  self.tool_inspect_windows[window] = true
  return window
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param id string
---@return boolean opened
---@return string? error_message
local function open_tool_inspector(self, view, id)
  -- A late update can occupy a separate transcript entry after completion.
  -- Apply fields in order, just as the row does, without changing history.
  local payload
  for _, entry in ipairs(view.transcript:snapshot()) do
    if entry.kind == "tool_call" and entry.id == id then
      payload = nvim.tbl_extend("force", payload or {}, entry.raw or {})
    end
  end
  if payload == nil then
    return false, "tool-call payload is unavailable"
  end
  local lines = nvim.split(nvim.inspect(payload), "\n", { plain = true })
  local entry = view.transcript.finished_tool_calls[id]
  if entry and entry.tool_result then
    table.insert(lines, 1, Status.tool_label(entry.tool_result))
  end
  open_payload_inspector(self, lines)
  return true
end

---@param value unknown
---@return string? text
local function field(value, name)
  if type(value) == "table" and type(value[name]) == "string" and value[name] ~= "" then
    return value[name]
  end
  return nil
end

local open_session_options

---Resolve missing injected bodies at the existing filesystem boundary.
---@param draft louiselm.ui.ChatDraft
---@return string? error_message
local function read_context_skills(draft)
  for index, item in ipairs(draft.contexts) do
    if item.text == nil and item.skill_path ~= nil then
      local skill_content = Skills.read(item.skill_path)
      if skill_content == nil then
        return "could not read selected skill: " .. item.skill_path
      end
      draft:cache_context_content(index, skill_content)
    end
  end
  return nil
end

---Build prompt content from the current context queue and a pending native skill selection.
---A pending skill is resolved here, against the caller's latest advertised commands, so that
---both an immediate submission and a queued-prompt release each see the freshest command cache
---rather than one snapshotted when the picker ran.
---@param view louiselm.ui.ChatView
---@param text string
---@return string|table? content
---@return string? error_message Native command resolution failure; content is unsent.
---@return louiselm.ui.ContextItem[] contexts Exact attached contexts in transport order.
local function build_content(view, text)
  if text:sub(1, 1) == "/" then
    return text, nil, {}
  end
  local draft = view.draft
  local command_name
  if draft.pending_skill ~= nil then
    if draft.pending_skill.content == nil then
      local content = Skills.read(draft.pending_skill.path)
      if content == nil then
        return nil, "could not read selected skill: " .. draft.pending_skill.path, {}
      end
      draft:cache_native_content(content)
    end
    local resolve_error
    command_name, resolve_error = Skills.resolve_command(draft.pending_skill, view.session:inspect().commands)
    if command_name == nil then
      return nil, resolve_error, {}
    end
  end
  local context_error = read_context_skills(draft)
  if context_error ~= nil then
    return nil, context_error, {}
  end
  local content, contexts = draft:content(text, command_name, view.session:inspect().embedded_context)
  return content, nil, contexts
end

---@param view louiselm.ui.ChatView
---@param text string
local function set_prompt_line(view, text)
  view.suppress_input_revision = true
  view.renderer:replace_prompt(text)
  view.suppress_input_revision = false
end

---Leave ambiguous edits verbatim for review on the next explicit action.
---@param view louiselm.ui.ChatView
---@param submitted louiselm.ui.ChatDraft
---@param text string
---@param edited boolean
---@return string
local function next_prompt(view, submitted, text, edited)
  local visible = edited and view.renderer:prompt_text() or ""
  ---@type string?
  local body = ""
  if edited then
    body = view.draft:reconcile(visible)
  end
  if text:sub(1, 1) ~= "/" then
    view.draft:consume(submitted)
  end
  return body and view.draft.context_prefix .. body or visible
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param pending louiselm.ui.PendingPrompt
local function accept_prompt(self, view, pending)
  local edited = view.input_revision ~= pending.revision
  local next_text = next_prompt(view, pending.draft, pending.text, edited)
  if self.attention ~= nil and pending.acp_session_id ~= nil then
    self.attention:prompt_started(pending.acp_session_id)
  end
  if pending.source_session_id ~= nil and pending.turn_id ~= nil then
    view.transcript:mark_handoff(pending.turn_id, pending.source_session_id)
  end
  if pending.text:sub(1, 1) ~= "/" and pending.phase ~= nil then
    view.workflow_phase = pending.phase
  end
  view.renderer:accept_prompt(pending.text, pending.contexts, view.draft.context_prefix, not edited)
  if edited then
    set_prompt_line(view, next_text)
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param event louiselm.session.AdmissionSettlementEvent
local function settle_prompt(self, view, event)
  local pending = view.pending_admission
  if pending ~= nil and pending.turn_id == event.data.turn_id then
    view.pending_admission = nil
    if event.data.result == "dispatched" then
      accept_prompt(self, view, pending)
    end
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param text string
---@param content string|table[]
---@param contexts louiselm.ui.ContextItem[]
---@param metadata? louiselm.routing.SubmissionMetadata
---@param source_session_id? string
---@return string? turn_id
---@return string? error_message
local function dispatch_prompt(self, view, text, content, contexts, metadata, source_session_id)
  if view.pending_admission ~= nil then
    return nil, "Prompt admission is still settling"
  end
  local queue = view.session:queue_inspect()
  if queue.pending or queue.active ~= nil or #queue.entries > 0 or queue.paused or queue.uncertain then
    return nil, "Session queue has pending or paused work"
  end
  local state = view.session:inspect()
  local pending = {
    text = text,
    contexts = contexts,
    draft = view.draft:snapshot(),
    revision = view.input_revision,
    phase = metadata and metadata.phase,
    acp_session_id = state.acp_session_id,
    source_session_id = source_session_id,
  }
  view.pending_admission = pending
  local request_id, prompt_error = view.session:prompt(content, nil, metadata, text)
  if request_id == nil then
    view.pending_admission = nil
    return nil, prompt_error or "prompt failed"
  end
  pending.turn_id = request_id
  if not self.disposed and self.views[state.id] == view and pending.settlement ~= nil then
    settle_prompt(self, view, pending.settlement)
    pending.settlement = nil
  end
  return request_id
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param text string
---@param target_turn_id? string
---@return boolean? started
---@return string? error_message
local function queue_prompt(self, view, text, target_turn_id)
  -- The draft stays visible during the save. An unresolved queue must
  -- still report its own refusal, including a pending owner check.
  if view.queuing_revision == view.input_revision and not view.session:queue_inspect().uncertain then
    if target_turn_id ~= nil then
      return nil, "This draft is already being queued."
    end
    return true
  end
  local content, resolve_error, contexts = build_content(view, text)
  if content == nil then
    return nil, resolve_error or "prompt could not be resolved"
  end
  local draft, revision = view.draft:snapshot(), view.input_revision
  local metadata = text:sub(1, 1) ~= "/" and view.draft:submission_metadata() or nil
  local function admitted(id, queue_error)
    if view.queuing_revision == revision then
      view.queuing_revision = nil
    end
    if
      self.disposed
      or self.views[view.session:inspect().id] ~= view
      or not nvim.api.nvim_buf_is_valid(view.renderer.buffer)
    then
      return
    end
    if id == nil then
      self.notify_error(queue_error or "queue admission failed")
      return
    end
    set_prompt_line(view, next_prompt(view, draft, text, view.input_revision ~= revision))
  end
  local started, err
  if target_turn_id ~= nil then
    started, err = view.session:stop_and_send(target_turn_id, content, admitted, metadata, text, contexts)
  else
    started, err = view.session:enqueue(content, admitted, metadata, text, contexts)
  end
  if not started then
    if view.session:queue_inspect().recovery_review then
      err = "Review the interrupted instruction in :LouiselmQueue before sending."
    end
    return nil, err or "queue admission failed"
  end
  view.queuing_revision = revision
  return true
end

---@param option louiselm.session.ConfigOption
---@return table[] values
local function config_values(option)
  if option.type == "boolean" then
    return { { value = true, name = "true" }, { value = false, name = "false" } }
  end
  return option.options or {}
end

---@param summary louiselm.session.CohortSummary?
---@return string
local function usage_details(summary)
  if summary == nil or summary.turns == 0 then
    return " (No matching history)"
  end
  local details = { summary.turns .. (summary.turns == 1 and " turn" or " turns") }
  local tokens = summary.tokens.total_tokens
  if tokens ~= nil then
    details[#details + 1] = string.format("%.0f", tokens.average) .. " tokens/turn · token data for " .. tokens.samples
  else
    details[#details + 1] = "No total-token data"
  end
  for _, cost in ipairs(summary.costs) do
    details[#details + 1] = format_number(cost.average)
      .. " "
      .. cost.currency
      .. "/turn · cost data for "
      .. cost.samples
  end
  return " (observed: " .. table.concat(details, " · ") .. ")"
end

---@param status string
---@return boolean
local function session_is_active(status)
  return status == "admitting"
    or status == "configuring"
    or status == "preparing"
    or status == "prompting"
    or status == "running"
    or status == "waiting_permission"
    or status == "cancelling"
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param initial boolean
open_session_options = function(self, view, initial)
  if self.disposed or self.views[view.session:inspect().id] ~= view or self.decisions:is_active() then
    return
  end
  local state = view.session:inspect()
  if (#state.config_options == 0 and not state.reader) or (initial and state.status ~= "ready") then
    return
  end
  if initial then
    if view.setup_shown then
      return
    end
    view.setup_shown = true
    if
      nvim.api.nvim_get_current_buf() ~= view.renderer.buffer
      or view.renderer:prompt_text() ~= view.draft.context_prefix
    then
      return
    end
  end
  view.options_revision = (view.options_revision or 0) + 1
  local revision = view.options_revision
  local busy = state.status ~= "ready"
  local can_disable = state.reader
    and state.reader.enabled
    and state.reader.runtime == "verified"
    and session_is_active(state.status)
    and state.status ~= "cancelling"
  local function current()
    if
      self.disposed
      or self.views[state.id] ~= view
      or self.current_id ~= state.id
      or self.decisions:is_active()
      or view.options_revision ~= revision
    then
      return false
    end
    local now = view.session:inspect()
    return now.status == state.status
      and now.turn_id == state.turn_id
      and now.auto_mode == state.auto_mode
      and nvim.deep_equal(now.reader, state.reader)
      and nvim.deep_equal(now.config_options, state.config_options)
  end
  local routing = state.auto_available
      and state.auto_mode ~= nil
      and { id = "", name = "Routing", type = "boolean", current_value = state.auto_mode == "auto" }
    or nil
  local items = routing and { routing } or {}
  local reader = state.reader and { id = "", name = "Reader", type = "boolean", current_value = state.reader.enabled }
    or nil
  if reader then
    items[#items + 1] = reader
  end
  local details = {}
  if routing then
    for _, label in ipairs(Status.routing(state)) do
      local row = { id = "", name = label, type = "boolean", current_value = false }
      details[row] = true
      items[#items + 1] = row
    end
  end
  nvim.list_extend(items, state.config_options)
  local function changed(callback_error)
    nvim.schedule(function()
      if self.disposed or self.views[state.id] ~= view or self.current_id ~= state.id then
        return
      end
      if callback_error ~= nil then
        view.renderer:failure("Error: " .. callback_error)
      else
        view.renderer:header(view.session:inspect())
      end
      open_session_options(self, view, false)
    end)
  end
  Picker.select(items, {
    prompt = can_disable and "louiselm session options (busy, Reader off only): "
      or busy and "louiselm session options (read-only while busy): "
      or initial and "louiselm session options (Esc keeps defaults, then Enter to type at >): "
      or "louiselm session options: ",
    format_item = function(option)
      if details[option] then
        return option.name
      end
      if option == routing then
        if busy then
          return state.auto_mode == "auto" and "Routing: Auto" or "Routing: Pinned"
        end
        return state.auto_mode == "auto" and "Routing: Auto (select to pin current pair)"
          or "Routing: Pinned (select to return to Auto)"
      end
      if option == reader and state.reader then
        if can_disable then
          return "Turn Reader off (cancel now, sent data and charges cannot be recalled) · "
            .. Status.reader(state.reader)
        end
        local label = "Reader: " .. Status.reader(state.reader)
        if busy then
          return label
        end
        return label .. (state.reader.enabled and " (select to disable)" or " (select to enable)")
      end
      return option.name .. ": " .. Status.option_display_value(option)
    end,
  }, function(option)
    if option == nil or details[option] or (busy and not (can_disable and option == reader)) or not current() then
      return
    end
    if option == routing then
      local _, err = self:set_auto(state.auto_mode ~= "auto", changed)
      if err ~= nil then
        view.renderer:failure("Error: " .. err)
      end
      return
    end
    if option == reader and state.reader then
      local _, err = view.session:set_reader(not state.reader.enabled)
      changed(err)
      return
    end
    view.session:option_usage(option.id, function(candidates, query_error)
      if not current() then
        return
      end
      local details = {}
      for _, candidate in ipairs(candidates or {}) do
        details[candidate.value] = candidate.error and " (" .. candidate.error.message .. ")"
          or usage_details(candidate.summary)
      end
      Picker.select(config_values(option), {
        prompt = option.name .. ": ",
        format_item = function(value)
          return value.name
            .. (
              query_error and " (History unavailable: " .. query_error.message .. ")"
              or details[value.value]
              or usage_details(nil)
            )
        end,
      }, function(choice)
        if not current() then
          return
        end
        if choice == nil then
          open_session_options(self, view, false)
          return
        end
        local _, set_error = self:set_config_option(option.id, choice.value, function(_, callback_error)
          changed(callback_error)
        end)
        if set_error ~= nil then
          view.renderer:failure("Error: " .. set_error)
        end
      end)
    end)
  end)
end

local TURN_USAGE_FIELDS = {
  "total_tokens",
  "input_tokens",
  "output_tokens",
  "thought_tokens",
  "cached_read_tokens",
  "cached_write_tokens",
}

---@param usage louiselm.session.TurnUsage?
---@return string? line
local function usage_line(usage)
  if usage == nil then
    return nil
  end
  local fields = {}
  for _, name in ipairs(TURN_USAGE_FIELDS) do
    if usage[name] ~= nil then
      fields[#fields + 1] = name .. "=" .. format_number(usage[name])
    end
  end
  if #fields == 0 then
    return nil
  end
  return "[usage] " .. table.concat(fields, " · ")
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param turn integer
local function restore_turn_usage(self, view, turn)
  local usage = view.restored_usage[turn]
  view.restored_usage[turn] = nil
  local line = usage_line(usage)
  if line ~= nil then
    view.renderer:usage(line)
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param phase louiselm.routing.PhaseMetadata
---@param state louiselm.session.State
---@param callback fun()
local function present_workflow_feedback(self, view, phase, state, callback)
  local function finish(rating, context)
    if rating ~= nil then
      local recorded, error_message = self.workflow:feedback(phase, state, rating, context)
      if not recorded then
        view.renderer:failure("Error: " .. (error_message or "could not record workflow feedback"))
      end
    end
    callback()
  end

  Picker.select({ "Good", "Skip", "Poor" }, { prompt = "louiselm workflow feedback: " }, function(choice)
    if choice == nil or self.disposed or self.views[state.id] ~= view then
      finish(nil)
      return
    end
    local rating = string.lower(choice)
    if rating ~= "poor" then
      finish(rating)
      return
    end
    nvim.ui.input({ prompt = "louiselm workflow feedback context: " }, function(context)
      if self.disposed or self.views[state.id] ~= view then
        return
      end
      finish(context and "poor" or nil, context)
    end)
  end)
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param candidate louiselm.routing.ApprovalCandidate
---@return boolean applied
---@return string? error_message
local function apply_recommendation(self, view, candidate)
  if candidate.action == "continue" then
    view.renderer:append({ "[workflow] approved CONTINUE: " .. candidate.label })
    return true
  end
  if candidate.action == "model" then
    if candidate.model == nil then
      return false, "approved Model change has no Model value"
    end
    local state = view.session:inspect()
    for _, option in ipairs(state.config_options) do
      if option.category == "model" then
        local _, option_error = self:set_config_option(option.id, candidate.model, function(_, error_message)
          nvim.schedule(function()
            if self.disposed or self.views[state.id] ~= view then
              return
            end
            if error_message ~= nil then
              view.renderer:failure("Error: " .. error_message)
            else
              view.renderer:append({ "[workflow] approved Model: " .. candidate.model })
              view.renderer:header(view.session:inspect())
            end
          end)
        end)
        return option_error == nil, option_error
      end
    end
    return false, "current Session advertises no Model option"
  end
  local target, session_error = self:new_session(candidate.agent)
  if target == nil then
    return false, session_error or "could not create Handoff target Session"
  end
  local _, handoff_error = self:open_handoff(target, view.session:inspect().id)
  if handoff_error ~= nil then
    return false, handoff_error
  end
  return true
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param phase louiselm.routing.PhaseMetadata
---@param pending louiselm.routing.ApprovalPresentation
local function present_recommendations(self, view, phase, pending)
  if self.disposed or self.views[view.session:inspect().id] ~= view then
    return
  end
  Picker.select(pending.candidates, {
    prompt = "louiselm workflow recommendation: ",
    format_item = function(candidate)
      return candidate.label
    end,
  }, function(candidate)
    if candidate == nil or self.disposed or self.views[view.session:inspect().id] ~= view then
      if candidate == nil then
        self.workflow:clear_pending(phase)
      end
      return
    end
    Picker.select({ "Approve", "Reject" }, { prompt = "louiselm workflow recommendation action: " }, function(action)
      if action == nil or self.disposed or self.views[view.session:inspect().id] ~= view then
        if action == nil then
          self.workflow:clear_pending(phase)
        end
        return
      end
      if action == "Reject" then
        local rejected, rejection_error = self.workflow:reject(candidate)
        if not rejected then
          view.renderer:failure("Error: " .. (rejection_error or "recommendation could not be rejected"))
        end
        return
      end
      local approved, approval_error = self.workflow:approve(candidate)
      if approved == nil then
        view.renderer:failure("Error: " .. (approval_error or "recommendation could not be approved"))
        return
      end
      local applied, apply_error = apply_recommendation(self, view, approved)
      if not applied then
        view.renderer:failure("Error: " .. (apply_error or "recommendation could not be applied"))
      end
    end)
  end)
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
local function acknowledge_display(self, view)
  local id = view.rendered_turn_id
  if id and not self.unfocused and nvim.api.nvim_get_current_buf() == view.renderer.buffer then
    view.session:mark_answer_seen(id)
  end
end

local function update_queue_indicator(view, queue)
  if not queue.disposed and (#queue.entries > 0 or queue.paused or queue.uncertain) then
    view.renderer:queue_indicator(#queue.entries, queue.paused or queue.uncertain)
  else
    view.renderer:clear_queue_indicator()
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param event louiselm.session.Event
---@param completed_state? louiselm.session.State Immutable completion snapshot captured before queued UI work.
---@param cancelled? boolean The rejected admission was cancelled by the operator.
local function handle_event(self, view, event, completed_state, cancelled)
  if self.disposed or self.views[event.session_id] ~= view or not nvim.api.nvim_buf_is_valid(view.renderer.buffer) then
    return
  end

  view.renderer:reconcile()
  if event.type == "session_rewound" then
    view.rendered_turn_id, view.workflow_phase = nil, nil
    view.renderer:rewind(event.data.total - event.data.turn + 1)
  end
  if event.type == "state_changed" or event.type == "queue_changed" or event.type == "compaction_updated" then
    Edit.refresh(self, view)
  end

  if event.type == "state_changed" and (event.data.status == "disposed" or event.data.status == "error") then
    self.decisions:retire(view.session)
    self.decisions:present_next()
  end
  if event.type == "state_changed" and event.data.status == "disposed" then
    view.renderer:close_reasoning()
    view.renderer:reset_response()
    local state = view.session:inspect()
    local reason = state.disposal_reason
    if reason == "Closed from phone" then
      -- Reconcile the editable prompt after the terminal event, including late typing.
      nvim.schedule(function()
        if not self.disposed and self.views[event.session_id] == view then
          self:discard_empty_background(event.session_id)
        end
      end)
    end
    if reason ~= nil then
      local guidance = state.temporary and "Temporary Sessions cannot be resumed. Your draft is retained."
        or "Use :LouiselmResume to resume this Session; your draft is retained."
      view.renderer:append({ reason .. ". " .. guidance })
    end
  end

  local after_queue_change = event.type == "queue_changed" and view.session:inspect()
  if
    event.type == "state_changed"
    or (after_queue_change and after_queue_change.status == "ready" and after_queue_change.source == "loaded")
    or (after_queue_change and after_queue_change.session_failure and after_queue_change.session_failure.resets_at)
    or event.type == "answer_seen"
    or event.type == "classifier_changed"
    or event.type == "reader_changed"
    or event.type == "config_options_changed"
    or event.type == "usage_updated"
    or event.type == "recording_changed"
  then
    local state = after_queue_change or view.session:inspect()
    view.renderer:header(state)
    if event.type == "answer_seen" and self.attention and state.acp_session_id then
      self.attention:seen(state.acp_session_id, event.data.turn_id)
    elseif event.type == "state_changed" then
      schedule_failure_reset(self, view, state)
      local status = event.data.status
      local stopped = state.session_failure and state.session_failure.severity == "error"
      if self.attention and state.acp_session_id then
        if status == "disposed" then
          self.attention:session_disposed(state.acp_session_id)
        elseif not stopped and status == state.status and (status == "prompting" or status == "running") then
          self.attention:prompt_started(state.acp_session_id)
        end
      end
      local completed = event.data.unread_turn_id
      if completed and completed == state.unread_turn_id then
        view.rendered_turn_id = completed
        acknowledge_display(self, view)
        if self.attention and view.session:inspect().unread_turn_id == completed then
          self.attention:turn_done(state, require("louiselm.ui.chat.command").phone_control_subject(view.session))
        end
      end
    end
    render_winbars(self)
  end
  local ready = event.type == "state_changed" and event.data.status == "ready"
  if ready then
    -- Load replay can end with a reasoning paragraph and no trailing answer, so
    -- the turn boundary only shows up here.
    if view.replay_active then
      view.renderer:finish_turn()
      restore_turn_usage(self, view, view.replay_turn)
    else
      view.renderer:close_reasoning()
    end
  end
  -- Historical tool updates still say "starting" even if the Session is already ready.
  if view.replay_active and event.type == "state_changed" and event.data.status ~= "starting" then
    view.replay_active = false
    view.replay_user_open = false
    clear_submit_hint(view)
    if self.markdown_highlighting then
      nvim.treesitter.start(view.renderer.buffer, "markdown")
    end
  end
  if ready then
    open_session_options(self, view, true)
    refresh_limits(self, view.session:inspect().agent)
  end

  if event.type == "user_chunk" then
    view.renderer:close_reasoning()
    local message_id = field(event.data, "messageId")
    if view.replay_message_id and message_id ~= view.replay_message_id then
      view.replay_user_open = false
    end
    view.replay_message_id = message_id
    local continuing_prompt = view.replay_active and view.replay_user_open
    if view.replay_active and not view.replay_user_open then
      if view.replay_turn > 0 then
        view.renderer:finish_turn()
      end
      restore_turn_usage(self, view, view.replay_turn)
      view.replay_turn = view.replay_turn + 1
      view.replay_user_open = true
    end
    view.renderer:render(event, view.replay_active, continuing_prompt)
  elseif
    event.type == "chunk"
    or event.type == "thought_chunk"
    or event.type == "tool_call_started"
    or event.type == "tool_call_finished"
  then
    view.replay_user_open = false
    view.renderer:render(event)
    if event.type == "tool_call_finished" then
      require("louiselm.ui.session_overview").check_files(view, event.data)
    end
  elseif event.type == "prompt_dispatched" and event.data.queue_entry ~= nil then
    view.workflow_phase = event.data.queue_entry.metadata and event.data.queue_entry.metadata.phase or nil
    view.renderer:queued_prompt(event.data.queue_entry.display_text, event.data.queue_entry.contexts)
  elseif event.type == "compaction_updated" then
    render_winbars(self)
    if view.renderer:compaction(event.data) then
      view.replay_user_open = false
    end
  elseif event.type == "admission_settled" then
    settle_prompt(self, view, event)
  elseif event.type == "prompt_rejected" then
    local message = "Prompt not sent: " .. event.data.message
    if cancelled then
      view.renderer:append({ message })
    else
      view.renderer:failure(message, true)
    end
    if view.session:inspect().routing_recovery ~= nil then
      view.renderer:append({
        "Continuation remains a draft; restore the baseline or choose a manual pin, then submit it explicitly.",
      })
    end
  elseif event.type == "recording_changed" then
    if event.data.error ~= nil then
      view.renderer:failure("Recording error: " .. event.data.error.message)
    end
  elseif event.type == "error" then
    view.replay_user_open = false
    local state = view.session:inspect()
    local can_continue = event.data.can_continue == true and state.status ~= "error" and state.status ~= "disposed"
    local message = field(event.data, "message") or "unknown session error"
    if event.data.resets_at then
      message = Status.failure_text(message, event.data.resets_at, state.queue_blocker)
    end
    view.renderer:error(message)
    if state.rpc_failure then
      view.renderer:append({ Status.turn_label(state) })
    end
    if event.data.recovery ~= nil then
      view.renderer:append({
        "Economical turn failed; history and workspace changes are retained. The next authorized Auto submission uses baseline; a manual pin remains authoritative.",
      })
      if not can_continue and state.rpc_failure ~= "authentication" then
        view.renderer:append({
          state.temporary and "Temporary Sessions cannot be resumed. Unsent input remains a draft."
            or "Session cannot continue safely. Restore the Agent and resume this Session, or choose an explicit Handoff; unsent input remains a draft.",
        })
      end
    end
    if self.attention ~= nil then
      self.attention:session_failed(state, require("louiselm.ui.chat.command").phone_control_subject(view.session))
    end
  elseif event.type == "interaction_requested" then
    if event.data.kind == "plan_review" and event.data.plan_content ~= nil then
      view.renderer:append({ "Proposed plan:" })
      view.renderer:append(nvim.split(event.data.plan_content, "\n", { plain = true }))
    end
  elseif event.type == "permission_invalid" then
    view.renderer:append({ "Warning: " .. event.data.message })
  elseif event.type == "permission_requested" then
    local data = event.data
    local state = view.session:inspect()
    if self.attention ~= nil and type(data) == "table" then
      self.attention:permission_required(
        state,
        data,
        require("louiselm.ui.chat.command").phone_control_subject(view.session)
      )
    end
    if type(data) == "table" and type(data.permission_error) == "string" then
      view.renderer:append({ "Warning: " .. data.permission_error })
    elseif type(data) == "table" and data.remembered_decision ~= nil then
      view.renderer:append({ "Warning: remembered decision requires a compatible once-only option" })
    end
  elseif event.type == "permission_cancelled" or event.type == "permission_resolved" then
    local state = view.session:inspect()
    if self.attention ~= nil and state.acp_session_id ~= nil and type(event.data) == "table" then
      self.attention:permissions_retired(state.acp_session_id, event.data.request_ids)
    end
  elseif event.type == "turn_done" then
    view.renderer:finish_turn(field(event.data, "stopReason") == "cancelled")
    local state = completed_state or view.session:inspect()
    local line = usage_line(state.usage)
    if line ~= nil then
      view.renderer:usage(line)
    end
    if self.workflow ~= nil and view.workflow_phase ~= nil and #view.session:queue_inspect().entries == 0 then
      local outcome = type(event.data) == "table" and event.data.stopReason == "cancelled" and "cancelled"
        or "completed"
      local observed, observe_error = self.workflow:observe(view.workflow_phase, state, outcome)
      if not observed then
        view.renderer:failure("Error: " .. (observe_error or "could not record workflow evidence"))
      end
      present_workflow_feedback(self, view, view.workflow_phase, state, function()
        if self.disposed or self.views[state.id] ~= view then
          return
        end
        local pending, _, recommend_error = self.workflow:recommend(view.workflow_phase, state)
        if pending ~= nil then
          present_recommendations(self, view, view.workflow_phase, pending)
        elseif recommend_error ~= nil and recommend_error ~= "phase already has an approved choice" then
          view.renderer:failure("Error: " .. recommend_error)
        end
      end)
    end
    view.renderer:reset_response()
    render_winbars(self)
  end
  if event.type == "queue_changed" then
    local queue = event.data
    if
      queue.reason ~= nil
      and (queue.uncertain or queue.active_status == "not_sent" or (queue.replacement ~= nil and queue.replacement.status == "unsent"))
      and queue.reason ~= view.last_queue_error
    then
      view.last_queue_error = queue.reason
      -- A turn with an ID already reports its own error, rejection or cancellation.
      if queue.active_status == "not_sent" and queue.active_turn_id == nil then
        view.renderer:failure("Queue: " .. queue.reason, true)
      else
        view.renderer:append({ "Queue: " .. queue.reason })
      end
    end
    update_queue_indicator(view, queue)
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param event louiselm.session.Event
local function observe_view_event(self, view, event)
  if event.type == "interaction_requested" then
    -- Claim before scheduling presentation, so headless fallback cannot race this
    -- attached consumer. A second view/observer cannot steal the same request.
    if self.disposed or self.views[event.session_id] ~= view or not event.claim("chat") then
      return
    end
  end
  if
    event.type == "permission_cancelled"
    or event.type == "interaction_cancelled"
    or event.type == "permission_resolved"
    or event.type == "interaction_retired"
  then
    -- Revoke authority before deferred presentation or teardown can answer it again.
    self.decisions:cancel(view.session, type(event.data) == "table" and event.data.request_ids or nil)
  end
  if event.type == "prompt_dispatched" then
    local pending = view.pending_admission
    if pending ~= nil and (pending.turn_id == nil or pending.turn_id == event.data.turn_id) then
      -- This view owns the authored text and submitted contexts; settlement
      -- consumes only its captured draft. Other callers never consume it.
      return
    end
    if event.data.queue_entry ~= nil then
      nvim.schedule(function()
        handle_event(self, view, event)
      end)
      return
    end
    local parts = {}
    for _, block in ipairs(event.data.prompt) do
      if type(block) == "table" then
        if block.type == "text" and type(block.text) == "string" then
          parts[#parts + 1] = block.text
        elseif
          block.type == "resource"
          and type(block.resource) == "table"
          and type(block.resource.text) == "string"
        then
          parts[#parts + 1] = block.resource.text
        elseif block.type == "resource_link" and type(block.uri) == "string" then
          parts[#parts + 1] = "[resource: " .. block.uri .. "]"
        elseif type(block.type) == "string" then
          parts[#parts + 1] = "[" .. block.type .. "]"
        end
      end
    end
    event = { type = "user_chunk", session_id = event.session_id, data = { text = table.concat(parts, "\n") } }
  end
  if event.type == "admission_settled" and view.pending_admission ~= nil and view.pending_admission.turn_id == nil then
    -- A synchronous completion still needs the returned ID before it may touch input.
    view.pending_admission.settlement = event
  end
  local state = event.type == "turn_done" and nvim.deepcopy(view.session:inspect()) or nil
  -- Session:cancel can reject before settlement. Snapshot before a later turn replaces admission.
  local admission = event.type == "prompt_rejected" and view.session.admission
  local cancelled = admission and admission.id == event.data.turn_id and admission.cancelled or false
  -- ACP stdout callbacks run in a fast event; buffer APIs must run later.
  nvim.schedule(function()
    if view.replay_events ~= nil and not self.disposed and self.views[event.session_id] == view then
      view.replay_events[#view.replay_events + 1] = { event = event, state = state, cancelled = cancelled }
    else
      handle_event(self, view, event, state, cancelled)
    end
  end)
  -- Queue authority synchronously, including requests cancelled before their first presentation.
  if event.type == "permission_requested" then
    self.decisions:request(view.session, event.data, event.respond, true)
  elseif event.type == "interaction_requested" then
    self.decisions:request_interaction(view.session, event.data, event.respond, true)
  end
end

---@param rule louiselm.permission.Rule
---@return string
local function permission_rule_label(rule)
  local scope
  if rule.kind == "command" and rule.command then
    local prefix = #rule.command > 1 or rule.single_argv
    scope = (prefix and "argument prefix " or "exact shell text ") .. nvim.json.encode(rule.command)
  else
    scope = "file " .. tostring(rule.path)
  end
  return table.concat({ rule.decision .. " " .. rule.lifetime, rule.agent, rule.workspace, scope }, " · ")
end

---Inspect remembered permissions and confirm revocation through the configured picker.
---@param self louiselm.ui.Chat
---@return boolean started
---@return string? error_message State or API error.
function Chat:manage_permissions()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  if type(self.api.list_permissions) ~= "function" or type(self.api.revoke_permission) ~= "function" then
    return false, "session API does not support remembered permissions"
  end
  local rules, rules_error = self.api:list_permissions()
  if rules == nil then
    return false, rules_error or "could not read remembered permissions"
  end
  if #rules == 0 then
    nvim.notify("louiselm: no remembered permissions", nvim.log.levels.INFO)
    return true
  end
  Picker.select(rules, {
    prompt = "louiselm remembered permissions: ",
    format_item = permission_rule_label,
  }, function(rule)
    if rule == nil or self.disposed then
      return
    end
    Picker.select({ "Revoke", "Keep" }, { prompt = "revoke " .. rule.id .. "? " }, function(choice)
      if choice ~= "Revoke" or self.disposed then
        return
      end
      local revoked, revoke_error = self.api:revoke_permission(rule.id)
      if not revoked then
        nvim.notify("louiselm: " .. (revoke_error or "permission rule no longer exists"), nvim.log.levels.ERROR)
        return
      end
      nvim.notify("louiselm: revoked permission " .. rule.id, nvim.log.levels.INFO)
    end)
  end)
  return true
end

---Create a chat UI controller without creating buffers or mappings.
---@param api louiselm.session.Api Headless session API.
---@param options? louiselm.ui.ChatOptions Agent picker options.
---@return louiselm.ui.Chat? chat
---@return string? error_message
function M.new(api, options)
  if type(api) ~= "table" then
    return nil, "chat requires a session API"
  end
  if options ~= nil and type(options) ~= "table" then
    return nil, "chat options must be a table"
  end
  if options ~= nil then
    for key in pairs(options) do
      if
        key ~= "agents"
        and key ~= "skills"
        and key ~= "skill_paths"
        and key ~= "initial_contexts"
        and key ~= "skill_catalog"
        and key ~= "instructions_file"
        and key ~= "instructions_context"
        and key ~= "workflow"
        and key ~= "attention"
        and key ~= "attention_paste"
        and key ~= "markdown_highlighting"
        and key ~= "start_insert_on_switch"
        and key ~= "decisions"
      then
        return nil, "unknown chat option '" .. tostring(key) .. "'"
      end
    end
  end
  if options ~= nil and options.attention ~= nil and type(options.attention) ~= "boolean" then
    return nil, "chat attention must be a boolean"
  end
  if options ~= nil and options.decisions ~= nil and type(options.decisions) ~= "table" then
    return nil, "chat decisions must be a permission controller"
  end
  local agents, agents_error = copy_string_array(options and options.agents, "agents")
  if agents == nil then
    return nil, agents_error
  end
  local skill_paths, skill_paths_error = copy_string_array(options and options.skill_paths, "skill paths")
  if skill_paths == nil then
    return nil, skill_paths_error
  end
  local skills, skills_error = copy_skills(options and options.skills)
  if skills == nil then
    return nil, skills_error
  end
  local initial_contexts, contexts_error = copy_initial_contexts(options and options.initial_contexts)
  if initial_contexts == nil then
    return nil, contexts_error
  end
  local skill_catalog = options and options.skill_catalog
  if skill_catalog ~= nil and (type(skill_catalog) ~= "string" or skill_catalog == "") then
    return nil, "chat skill catalog must be a non-empty string"
  end
  local markdown_highlighting = options == nil or options.markdown_highlighting ~= false
  if options ~= nil and options.markdown_highlighting ~= nil and type(options.markdown_highlighting) ~= "boolean" then
    return nil, "chat markdown_highlighting must be a boolean"
  end
  local start_insert_on_switch = options == nil or options.start_insert_on_switch ~= false
  if options ~= nil and options.start_insert_on_switch ~= nil and type(options.start_insert_on_switch) ~= "boolean" then
    return nil, "chat start_insert_on_switch must be a boolean"
  end
  if options and options.instructions_file ~= nil and type(options.instructions_file) ~= "string" then
    return nil, "chat instructions file must be a string"
  end
  local instructions_contexts, instructions_context_error =
    copy_initial_contexts(options and options.instructions_context and { options.instructions_context } or nil)
  if instructions_contexts == nil then
    return nil, instructions_context_error
  end
  local usage, usage_error = Usage.new()
  if usage == nil then
    return nil, usage_error
  end
  local attention
  if options ~= nil and options.attention == true then
    if options.attention_paste == nil then
      return nil, "chat attention requires a shared paste dispatcher"
    end
    local attention_error
    attention, attention_error = Attention.new({ paste_dispatcher = options.attention_paste })
    if attention == nil then
      return nil, attention_error
    end
  end
  setup_highlights()
  local chat = setmetatable({
    api = api,
    notify_error = BugReport.error_notifier(),
    agents = agents,
    agent_commands = {},
    skills = skills,
    skill_paths = skill_paths,
    skill_warning_signature = nil,
    initial_contexts = initial_contexts,
    skill_catalog = skill_catalog,
    instructions_file = options and options.instructions_file,
    instructions_context = instructions_contexts[1],
    decorations = Decorations.new(),
    markdown_highlighting = markdown_highlighting,
    start_insert_on_switch = start_insert_on_switch,
    workflow = options and options.workflow,
    attention = attention,
    usage = usage,
    views = {},
    view_order = {},
    tool_inspect_windows = {},
    limits_buffers = {},
    limits_alerts = {},
    limits_refreshing = {},
    limits_timers = {},
    limits_unsubscribe = function() end,
    markdown_reads = {},
    winbars = {},
    winbar_targets = {},
    winbar_hover_targets = {},
    current_id = nil,
    disposed = false,
    owns_decisions = options == nil or options.decisions == nil,
  }, Chat)
  chat.handoffs = Handoffs.new({
    submit = function(handoff, text, content)
      local target_view = chat.views[handoff.target_session_id]
      if target_view == nil then
        return handoff.target_session:prompt(content)
      end
      if target_view.session ~= handoff.target_session then
        return nil, "Handoff target Session changed"
      end
      local visible, conflict = reconcile_draft(chat, target_view)
      if visible == nil then
        return nil, conflict
      end
      local context_error = read_context_skills(target_view.draft)
      if context_error ~= nil then
        return nil, context_error
      end
      local resolved, contexts = target_view.draft:with_context(content, target_view.session:inspect().embedded_context)
      return dispatch_prompt(chat, target_view, text, resolved, contexts, nil, handoff.source_session_id)
    end,
    focus = function(id)
      if chat.views[id] ~= nil then
        chat:switch(id)
      end
    end,
  })
  local limits_unsubscribe, limits_error = api:on_agent_limits(function(state)
    -- ACP notifications can arrive in a fast event; UI work belongs on the main loop.
    nvim.schedule(function()
      handle_limits_state(chat, state)
    end)
  end)
  if limits_unsubscribe == nil then
    return nil, limits_error or "could not observe Agent account limits"
  end
  chat.limits_unsubscribe = limits_unsubscribe
  local function decision_host(session, visible)
    for view, owner in pairs(session.chat_views or {}) do
      if
        owner.decisions == chat.decisions
        and not owner.disposed
        and owner.views[session:inspect().id] == view
        and nvim.api.nvim_buf_is_valid(view.renderer.buffer)
        and (not visible or nvim.api.nvim_get_current_buf() == view.renderer.buffer)
      then
        return owner, view
      end
    end
  end
  chat.decisions = options and options.decisions
    or Decisions.new({
      is_visible = function(session)
        return decision_host(session, true) ~= nil
      end,
      is_live = function(session)
        return decision_host(session, false) ~= nil
      end,
      report_error = function(session, message)
        local _, view = decision_host(session, false)
        if view ~= nil then
          view.renderer:failure("Error: " .. message)
        end
      end,
    })
  chat.focus_autocmd = nvim.api.nvim_create_autocmd({ "FocusLost", "FocusGained" }, {
    callback = function(event)
      chat.unfocused = event.event == "FocusLost"
      local view = chat.current_id and chat.views[chat.current_id]
      if view then
        acknowledge_display(chat, view)
      end
    end,
  })
  chat.winbar_resize_autocmd = nvim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    callback = function()
      nvim.schedule(function()
        if not chat.disposed then
          render_winbars(chat)
        end
      end)
    end,
  })
  local mouse_move = nvim.api.nvim_replace_termcodes("<MouseMove>", true, false, true)
  local hover_revision = 0
  chat.winbar_hover_namespace = nvim.on_key(function(key, typed)
    hover_revision = hover_revision + 1
    local revision = hover_revision
    if key == mouse_move or typed == mouse_move then
      nvim.schedule(function()
        -- Typing or a newer mouse event supersedes queued hover work.
        if revision == hover_revision then
          update_winbar_hover(chat)
        end
      end)
    elseif chat.winbar_hover_window ~= nil then
      nvim.schedule(function()
        close_winbar_hover(chat)
      end)
    end
  end)
  chat.winbar_hover_autocmd = nvim.api.nvim_create_autocmd(
    { "BufWinLeave", "WinLeave", "WinClosed", "TabLeave", "VimResized", "WinResized", "FocusLost" },
    {
      callback = function()
        close_winbar_hover(chat)
      end,
    }
  )
  return chat, nil
end

---@param self louiselm.ui.Chat
local function stop_resume_discovery(self)
  local discovery = self.resume_discovery
  if discovery and discovery.loading then
    discovery.loading:dispose()
    discovery.loading = nil
  end
  if discovery and discovery.cancel then
    local _, err = discovery.cancel()
    discovery.cancel = nil
    if err then
      nvim.notify("louiselm: could not stop session discovery: " .. err, nvim.log.levels.ERROR)
    end
  end
end

local function cancel_file_scan(view)
  if view.cancel_file_scan then
    view.cancel_file_scan()
    view.cancel_file_scan = nil
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
local function close_other_overview(self, view)
  if self.overview ~= nil and self.overview.session_id ~= view.session:inspect().id then
    require("louiselm.ui.session_overview").close(self)
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
local function enter_view(self, view)
  close_other_overview(self, view)
  local state = view.session:inspect()
  if self.current_id ~= state.id then
    local previous = self.current_id and self.views[self.current_id]
    if previous ~= nil then
      cancel_file_scan(previous)
      previous.resume_choice = nil
    end
    if self.resume_discovery ~= nil and self.resume_discovery.session == nil then
      stop_resume_discovery(self)
      self.resume_discovery = nil
    end
  end
  self.current_id = state.id
end

---A Session opened from Chat inherits its source, never the transcript buffer.
---@param view? louiselm.ui.ChatView
---@return integer
local function context_source(view)
  local buffer = nvim.api.nvim_get_current_buf()
  if view and buffer == view.renderer.buffer then
    return view.source_buffer
  end
  return buffer
end

---Keep decisions hidden until the selected view has been attached and displayed.
---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
local function show_view(self, view)
  self.session_picker_suspension = nil
  local suspension = self.decisions:suspend()
  -- Closing the sidebar returns focus to the window that should host Chat.
  close_other_overview(self, view)
  local window = nvim.api.nvim_get_current_win()
  if nvim.api.nvim_win_get_config(window).relative ~= "" then
    -- A provider-owned picker can restore its buffer during BufWinEnter.
    -- Prefer the Chat's last normal window, never replace the picker buffer.
    for _, candidate in ipairs(nvim.api.nvim_tabpage_list_wins(0)) do
      if nvim.api.nvim_win_get_config(candidate).relative == "" then
        window = candidate
        if candidate == view.renderer.window then
          break
        end
      end
    end
  end
  restore_winbars(self)
  local prior = nvim.api.nvim_win_get_buf(window)
  local shown, show_error = pcall(view.renderer.show, view.renderer, window, self.start_insert_on_switch)
  if not shown then
    local message = "could not show the Chat buffer"
    -- BufEnter can fail after Neovim has already replaced the window's buffer.
    if
      nvim.api.nvim_win_is_valid(window)
      and nvim.api.nvim_win_get_buf(window) == view.renderer.buffer
      and nvim.api.nvim_buf_is_valid(prior)
    then
      local restored, restore_error = pcall(nvim.api.nvim_win_set_buf, window, prior)
      if not restored then
        message = message .. " or restore the previous view"
        show_error = restore_error
      end
    end
    render_winbars(self)
    self.decisions:present_next(suspension)
    local code = type(show_error) == "string" and show_error:match("Vim[^:]*:(E%d+):")
    return nil, message .. (code and " (" .. code .. ")" or "") .. ". Check your buffer autocommands."
  end
  return suspension
end

local function finish_switch(self, view, suspension)
  enter_view(self, view)
  acknowledge_display(self, view)
  render_winbars(self)
  self.decisions:present_next(suspension)
end

---Attach a session to a scratch markdown buffer and optionally adopt its
---cold-resume event relay.
---@param self louiselm.ui.Chat
---@param session louiselm.session.Session Session to display.
---@param background? boolean Preserve focus and suppress the initial options picker.
---@return boolean attached
---@return string? error_message Validation or buffer creation error.
local function attach_session(self, session, background)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if
    type(session) ~= "table"
    or type(session.inspect) ~= "function"
    or type(session.on) ~= "function"
    or type(session.transcript) ~= "table"
    or type(session.transcript.snapshot) ~= "function"
  then
    return false, "chat requires a session"
  end
  local state = session:inspect()
  if type(state) ~= "table" or type(state.id) ~= "string" or type(state.agent) ~= "string" then
    return false, "session has invalid state"
  end
  local existing = self.views[state.id]
  if existing ~= nil then
    if background then
      return true
    end
    return self:switch(state.id)
  end

  local replay_active = state.source == "loaded" and state.status == "starting"
  local view = {
    session = session,
    source_buffer = context_source(self.current_id and self.views[self.current_id]),
    draft = Draft.new(),
    input_revision = 0,
    setup_shown = background == true,
    replay_active = replay_active,
    replay_user_open = false,
    replay_turn = 0,
    restored_usage = {},
    replay_events = replay_active and {} or nil,
    transcript = session.transcript,
    last_forensics_path = nil,
  }
  -- Buffer creation can pump both ACP stdout and scheduled callbacks. Subscribe
  -- before it starts, but only present events once the view owns its buffer.
  local pending = {}
  view.unsubscribe = session:on(function(event)
    if not pending then
      observe_view_event(self, view, event)
    elseif event.type ~= "permission_requested" and event.type ~= "interaction_requested" then
      -- Only still-outstanding decisions are adopted from the Session below.
      pending[#pending + 1] = event
    end
  end)
  -- Snapshot the prefix now. Later chunks are already in the event stream.
  local index = state.unread_answer_index or session.answering_index
  local answer = index and session.transcript.entries[index]
  local answer_text = answer and answer.kind == "assistant" and answer.text
  local restore_error
  if replay_active and state.acp_session_id ~= nil then
    local turns
    turns, restore_error = self.usage:turns(state.agent, state.acp_session_id)
    for _, record in ipairs(turns or {}) do
      view.restored_usage[record.turn] = record.usage
    end
  end
  local renderer, buffer_error = ChatBuffer.new(state, {
    decorations = self.decorations,
    markdown_highlighting = self.markdown_highlighting,
    replay_active = replay_active,
    on_prompt_edit = function()
      if not view.replay_active then
        clear_submit_hint(view)
      end
      if not view.suppress_input_revision then
        view.input_revision = view.input_revision + 1
      end
    end,
    prompt_prefix = function()
      return view.draft.context_prefix
    end,
    commands = function()
      return session:inspect().commands or {}
    end,
    on_enter = function()
      if not self.disposed and self.views[state.id] == view then
        enter_view(self, view)
        acknowledge_display(self, view)
      end
    end,
    submit = function()
      self:submit()
    end,
  })
  if not renderer then
    view.unsubscribe()
    return false, buffer_error
  end
  view.renderer = renderer
  -- A late attachment missed the live chunks. Show the owned answer before
  -- allowing focus to acknowledge it, including a stream joined mid-answer.
  if answer_text then
    view.renderer:render({ type = "chunk", session_id = state.id, data = { text = answer_text } })
    if state.unread_turn_id then
      view.renderer:reset_response()
      view.rendered_turn_id = state.unread_turn_id
    end
  end
  update_queue_indicator(view, session:queue_inspect())
  local buffer = view.renderer.buffer
  local suspension
  if not background then
    local show_error
    suspension, show_error = show_view(self, view)
    if not suspension then
      view.unsubscribe()
      view.renderer:dispose()
      return false, show_error
    end
  end
  self.views[state.id] = view
  Edit.refresh(self, view)
  session.chat_views = session.chat_views or {}
  session.chat_views[view] = self
  self.decisions.chat_owners = (self.decisions.chat_owners or 0) + 1
  self.view_order[#self.view_order + 1] = state.id
  view.renderer:header(state)
  schedule_failure_reset(self, view, state)
  for _, event in ipairs(pending) do
    observe_view_event(self, view, event)
  end
  pending = nil
  if session.permission_event ~= nil then
    observe_view_event(self, view, session.permission_event)
  end
  for _, interaction in ipairs(session.interactions or {}) do
    if not interaction.answered and interaction.event ~= nil then
      observe_view_event(self, view, interaction.event)
    end
  end
  if suspension then
    finish_switch(self, view, suspension)
  end
  if state.status == "ready" and not replay_active then
    refresh_limits(self, state.agent)
  end
  if restore_error ~= nil then
    view.renderer:failure("Error: " .. restore_error)
  end
  if replay_active then
    session:usage_history(function(records, err)
      if self.disposed or self.views[state.id] ~= view or not nvim.api.nvim_buf_is_valid(buffer) then
        local events = view.replay_events or {}
        view.replay_events = nil
        for _, queued in ipairs(events) do
          handle_event(self, view, queued.event, queued.state, queued.cancelled)
        end
        return
      end
      if err ~= nil then
        view.renderer:failure("Recording error: " .. err.message)
      else
        local seen = {}
        for _, record in ipairs(records or {}) do
          -- Multiple durable IDs at one ordinal are ambiguous, not a choice
          -- to resolve with timestamp order or a legacy annotation.
          view.restored_usage[record.turn] = not seen[record.turn] and record.usage or nil
          seen[record.turn] = true
        end
      end
      local events = view.replay_events or {}
      view.replay_events = nil
      for _, queued in ipairs(events) do
        handle_event(self, view, queued.event, queued.state, queued.cancelled)
      end
    end)
  end
  if state.status == "ready" and not replay_active and #state.config_options > 0 then
    nvim.schedule(function()
      open_session_options(self, view, true)
    end)
  end
  return true
end

---Attach a session to a scratch markdown buffer, optionally preserving focus.
---@param self louiselm.ui.Chat
---@param session louiselm.session.Session Session to display.
---@param options? louiselm.ui.AttachOptions Attachment presentation.
---@return boolean attached
---@return string? error_message Validation or buffer creation error.
function Chat:attach(session, options)
  if options ~= nil then
    if type(options) ~= "table" then
      return false, "attachment options must be a table"
    end
    for key, value in pairs(options) do
      if key ~= "background" or type(value) ~= "boolean" then
        return false, "attachment options accept only a boolean background"
      end
    end
  end
  return attach_session(self, session, options ~= nil and options.background)
end

---Return the buffer for a session, or the current chat buffer.
---@param self louiselm.ui.Chat
---@param session_id? string Session id; defaults to the current session.
---@return integer? buffer
function Chat:buffer(session_id)
  local id = session_id or self.current_id
  local view = id and self.views[id]
  return view and view.renderer.buffer or nil
end

---Open an editable takeover brief from an attached source Session.
---@param self louiselm.ui.Chat
---@param target_session louiselm.session.Session
---@param source_session_id? string Defaults to the currently displayed Session.
---@return integer? buffer
---@return string? error_message Validation or Session state error.
function Chat:open_handoff(target_session, source_session_id)
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local source_id = source_session_id or self.current_id
  local source_view = source_id and self.views[source_id]
  if source_view == nil then
    return nil, "no source chat session is attached"
  end
  return self.handoffs:open(target_session, source_view.session:inspect(), source_view.transcript:snapshot())
end

---Start admission of the reviewed Handoff. Only confirmed dispatch closes it.
---@param self louiselm.ui.Chat
---@param buffer integer
---@return boolean started
---@return string? error_message Validation or target Session error.
function Chat:submit_handoff(buffer)
  return self.handoffs:submit(buffer)
end

---Open the full payload for the tool call or compaction under the cursor.
---@param self louiselm.ui.Chat
---@return boolean opened
---@return string? error_message
function Chat:inspect_tool()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is open"
  end
  if nvim.api.nvim_get_current_buf() ~= view.renderer.buffer then
    return false, "put the cursor on a tool-call line in the current Chat"
  end
  local compaction_id = view.renderer:compaction_at_cursor()
  if compaction_id ~= nil then
    for _, entry in ipairs(view.transcript:snapshot()) do
      if entry.kind == "compaction" and entry.id == compaction_id then
        open_payload_inspector(self, nvim.split(nvim.inspect(entry.compaction), "\n", { plain = true }))
        return true
      end
    end
    return false, "compaction summary is unavailable"
  end
  local id = view.renderer:tool_at_cursor()
  if id == nil then
    return false, "cursor is not on a tool-call line"
  end
  return open_tool_inspector(self, view, id)
end

---Inspect the Session's MCP configuration snapshot without exposing connection settings.
---@param self louiselm.ui.Chat
---@return boolean opened
---@return string? error_message Disposed UI or no attached Session.
function Chat:inspect_mcp()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local mcp = view.session:inspect().mcp
  local lines = { "MCP servers", "Status: " .. mcp.status, "" }
  if #mcp.servers == 0 then
    lines[#lines + 1] = "No LouiseLM-supplied MCP servers."
  else
    for _, server in ipairs(mcp.servers) do
      lines[#lines + 1] = single_line(server.name) .. " (" .. server.transport .. ")"
    end
  end
  if mcp.error ~= nil then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Error: " .. single_line(mcp.error)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Configuration snapshot only; the Agent manages connections and tools."
  open_payload_inspector(self, lines)
  return true
end

---Report whether a session id is attached, without switching to it or
---touching its buffer.
---
---`LouiselmToMarkdown` needs this to reject an unknown session id before it
---opens its destination-path prompt: the equivalent check inside
---`Chat:to_markdown` only runs once `vim.ui.input`'s callback has fired, so
---without a predicate the user types a full path for an export that was
---never going to happen (louiselm-euj).
---@param self louiselm.ui.Chat
---@param session_id string Session id.
---@return boolean attached
---@return string? error_message Reason the session cannot be used.
function Chat:is_attached(session_id)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.views[session_id] == nil then
    return false, "session is not attached"
  end
  return true
end

---Report Staged context held by each attached live Session.
---@param self louiselm.ui.Chat
---@return table<louiselm.session.Session, louiselm.ui.StagedContext> staged
function Chat:staged_context()
  local staged = {}
  if self.disposed then
    return staged
  end
  for _, view in pairs(self.views) do
    if view.session:inspect().status ~= "disposed" then
      staged[view.session] = view.draft:staged_context()
    end
  end
  return staged
end

---Switch focus to an attached session buffer.
---@param self louiselm.ui.Chat
---@param session_id string Session id.
---@return boolean switched
---@return string? error_message
function Chat:switch(session_id)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.views[session_id]
  if view == nil then
    return false, "session is not attached"
  end
  if not nvim.api.nvim_buf_is_valid(view.renderer.buffer) then
    return false, "session buffer is invalid"
  end
  local suspension, show_error = show_view(self, view)
  if not suspension then
    return false, show_error
  end
  finish_switch(self, view, suspension)
  return true
end

---Follow one click target from a window bar.
---@param self louiselm.ui.Chat
---@param target integer Numeric minwid encoded in the window bar.
---@param clicked_window? integer Window containing the clicked item.
---@return boolean followed
---@return string? error_message Invalid target or Session picker error.
function Chat:winbar_click(target, clicked_window)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local window = clicked_window or nvim.api.nvim_get_current_win()
  if not nvim.api.nvim_win_is_valid(window) then
    return false, "clicked window is unavailable"
  end
  local targets = self.winbar_targets[window]
  local destination = targets and targets[target]
  if destination == nil then
    return false, "window bar target is unavailable"
  end
  if window ~= nvim.api.nvim_get_current_win() then
    nvim.api.nvim_set_current_win(window)
  end
  if destination == false then
    return self:switch_session()
  end
  if type(destination) == "table" then
    if destination.resume ~= nil then
      if self.current_id ~= destination.resume then
        local switched, switch_error = self:switch(destination.resume)
        if not switched then
          return false, switch_error
        end
      end
      return self:resume_current_session()
    end
    if destination.session ~= nil then
      if self.current_id ~= destination.session then
        local switched, switch_error = self:switch(destination.session)
        if not switched then
          return false, switch_error
        end
      end
      return self:session_options()
    end
    return self:show_limits(destination.agent)
  end
  if type(destination) ~= "string" then
    return false, "window bar target is invalid"
  end
  return self:switch(destination)
end

---Pick one attached session using a compact state and telemetry row.
---@param self louiselm.ui.Chat
---@return boolean started
---@return string? error_message Lifecycle error.
function Chat:switch_session()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.session_picker_suspension ~= nil then
    return false, "a Session picker is already open"
  end
  local states = listed_sessions(self)
  if #states == 0 then
    return false, "no chat sessions are attached"
  end
  local rows, chunks = Status.session_labels(states)
  local choices = {}
  local snacks
  for index, state in ipairs(states) do
    choices[index] = { id = state.id, label = rows[index], chunks = chunks[index] }
    if state.id == self.current_id then
      snacks = {
        on_show = function(picker)
          -- view keeps the target even if Snacks is still loading rows.
          picker.list:view(index)
        end,
      }
    end
  end
  local suspension = self.decisions:suspend()
  self.session_picker_suspension = suspension
  local opened, picker_error = pcall(Picker.select, choices, {
    prompt = "louiselm session: ",
    kind = "louiselm_session",
    snacks = snacks,
    -- Chunk-aware pickers (Snacks) pass `supports_chunks`; matching and stock select use the plain label.
    format_item = function(choice, supports_chunks)
      return supports_chunks and choice.chunks or choice.label
    end,
  }, function(choice)
    if self.disposed or self.session_picker_suspension ~= suspension then
      return
    end
    self.session_picker_suspension = nil
    if choice ~= nil then
      local _, switch_error = self:switch(choice.id)
      if switch_error ~= nil then
        nvim.notify("louiselm: " .. switch_error, nvim.log.levels.ERROR)
      end
    end
    self.decisions:present_next(suspension)
  end)
  if not opened then
    if self.session_picker_suspension == suspension then
      self.session_picker_suspension = nil
      self.decisions:present_next(suspension)
    end
    return false, type(picker_error) == "string" and "Session picker failed" or "Session picker raised an error"
  end
  return true
end

---Rename the current attached session.
---@param self louiselm.ui.Chat
---@param name string New non-empty session name.
---@return boolean renamed
---@return string? error_message
function Chat:rename_session(name)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  return view.session:set_name(name)
end

---Return the current agent-scoped ACP session identifier for bug reports.
---@param self louiselm.ui.Chat
---@return string? session_id
---@return string? error_message
function Chat:session_id()
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return nil, "no chat session is open"
  end
  local state = view.session:inspect()
  if state.acp_session_id == nil then
    return nil, "current session has no ACP session id yet"
  end
  return report_id(state.agent, state.acp_session_id)
end

---Collect a private Forensics record and queue its path for the next prompt.
---@param self louiselm.ui.Chat
---@param callback? fun(path: string?, error_message?: string) Completion callback.
---@return boolean started
---@return string? error_message Validation or persistence failure.
function Chat:collect_forensics(callback)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is open"
  end
  local state = view.session:inspect()
  if state.acp_session_id == nil then
    return false, "current session has no ACP session id yet"
  end
  local diagnosing_session_id = report_id(state.agent, state.acp_session_id)
  local started, start_error = self.api:collect_forensics(
    state.agent,
    state.acp_session_id,
    { diagnosing_session_id = diagnosing_session_id },
    function(path, error_message)
      nvim.schedule(function()
        if self.disposed or self.views[state.id] ~= view then
          return
        end
        if path ~= nil then
          view.last_forensics_path = path
          queue_context(self, view, { label = "forensics: " .. path, uri = "file://" .. path })
        end
        if callback ~= nil then
          callback(path, error_message)
        end
      end)
    end
  )
  return started, start_error
end

---Return the most recently collected Forensics record path for the current session.
---@param self louiselm.ui.Chat
---@return string? path
---@return string? error_message
function Chat:latest_forensics_path()
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return nil, "no chat session is open"
  end
  if view.last_forensics_path == nil then
    return nil, "no Forensics record has been collected for this session yet"
  end
  return view.last_forensics_path, nil
end

---@param state louiselm.session.State
---@return string path
local function default_markdown_path(state)
  return nvim.fs.joinpath(nvim.fn.getcwd(), "louiselm-" .. state.id .. "-" .. os.date("%Y%m%d-%H%M%S") .. ".md")
end

---Export a session's full, untruncated transcript to a markdown file: every user
---message, every assistant message, and every tool call with its full command and
---result, reconstructed from the session's typed event stream rather than the
---(lossy, single-line) chat buffer. See `louiselm.session.transcript` for the exact
---output format; later blog tooling depends on it staying a plain, deterministic
---mapping from recorded turns to text.
---@param self louiselm.ui.Chat
---@param session_id? string Session id; defaults to the current session.
---@param path? string Ask before replacing an existing file. Omit for a unique file in the current working directory.
---@param callback fun(path: string?, error_message: string?) Completion on the editor loop. Keeping the original returns two nil values.
---@return fun()? cancel
---@return string? error_message Immediate validation error.
function Chat:to_markdown(session_id, path, callback)
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  if type(callback) ~= "function" then
    return nil, "transcript export requires a callback"
  end
  local id = session_id or self.current_id
  local view = id and self.views[id]
  if view == nil then
    return nil, session_id ~= nil and "session is not attached" or "no chat session is open"
  end
  local state = view.session:inspect()
  local destination = path and nvim.fs.abspath(path) or default_markdown_path(state)
  local binding = { kind = "not_managed" }
  local completed = false
  local cancel_read
  local cancel
  local function finish(written, err)
    if completed then
      return
    end
    completed = true
    self.markdown_reads[cancel] = nil
    if not self.disposed then
      callback(written, err)
    end
  end
  cancel = function()
    if completed then
      return
    end
    if cancel_read then
      cancel_read()
    end
    finish(nil, "transcript export cancelled")
  end
  cancel_read = OutputProvenance.read(binding, function(provenance)
    if completed then
      return
    end
    if self.disposed or self.views[id] ~= view then
      finish(nil, "transcript export cancelled")
      return
    end
    local mode = path and "create" or "unique"
    local existing = path and nvim.uv.fs_lstat(destination)
    if existing then
      if nvim.fn.confirm("Replace " .. destination .. "?", "&Keep\n&Replace", 1) ~= 2 then
        finish(nil, nil)
        return
      end
      -- A native dialog can process editor events while awaiting the answer.
      if completed or self.disposed or self.views[id] ~= view then
        finish(nil, "transcript export cancelled")
        return
      end
      local current = nvim.uv.fs_lstat(destination)
      if not current or existing.dev ~= current.dev or existing.ino ~= current.ino then
        finish(nil, "markdown destination changed: " .. destination)
        return
      end
      mode = "replace"
    end
    local markdown = OutputProvenance.markdown(Transcript.render(view.transcript:snapshot(), state), provenance)
    local written, _, created = PrivateFile.write(nvim.uv, destination, markdown, "markdown transcript", mode)
    if not written then
      finish(nil, "could not write markdown file: " .. destination)
    else
      finish(created or destination, nil)
    end
  end)
  self.markdown_reads[cancel] = view
  return cancel, nil
end

local function release_view(self, view, defer_retire)
  cancel_file_scan(view)
  Edit.close(view)
  cancel_failure_timer(view)
  local views = view.session.chat_views or {}
  views[view] = nil
  self.decisions.chat_owners = (self.decisions.chat_owners or 1) - 1
  local other, same_controller = false, false
  for _, owner in pairs(views) do
    other = true
    same_controller = same_controller or owner.decisions == self.decisions
  end
  if same_controller then
    return
  end
  if other then
    self.decisions:detach(view.session)
  elseif defer_retire then
    return true
  else
    self.decisions:retire(view.session)
  end
end

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
---@param replacement? string Successfully loaded replacement to focus if this view is current.
---@param retain_session? boolean The caller owns Session disposal.
---@param preserve_attention? boolean A queue fence failed, so do not clear another owner's Attention.
local function close_view(self, view, replacement, retain_session, preserve_attention)
  local id = view.session:inspect().id
  if not retain_session then
    if view.closing then
      return
    end
    view.closing = true
    local started, dispose_error = view.session:dispose(nil, function(disposed, err, release_unfenced)
      view.closing = nil
      if self.disposed or self.views[id] ~= view then
        return
      end
      if not disposed then
        if release_unfenced ~= nil then
          local released, release_error = release_unfenced()
          if released then
            nvim.notify("louiselm: Session view closed; saved queue disposal is unconfirmed", nvim.log.levels.WARN)
            close_view(self, view, replacement, true, true)
            return
          end
          err = release_error or err
        end
        nvim.notify("louiselm: " .. (err or "Session Disposal could not be confirmed"), nvim.log.levels.ERROR)
        return
      end
      close_view(self, view, replacement, true)
    end)
    if not started then
      view.closing = nil
      nvim.notify("louiselm: " .. (dispose_error or "Session Disposal could not start"), nvim.log.levels.ERROR)
    elseif view.session:inspect().status == "disposed" then
      view.closing = nil
      close_view(self, view, replacement, true)
    end
    return
  end
  view.resume_choice = nil
  if
    self.resume_discovery ~= nil
    and (
      self.resume_discovery.session == view.session or (self.current_id == id and self.resume_discovery.session == nil)
    )
  then
    stop_resume_discovery(self)
    self.resume_discovery = nil
  end
  for _, source in pairs(self.views) do
    if source.resuming == view.session then
      source.resuming = nil
      source.renderer:append({ "Resume cancelled. Use :LouiselmResume to retry; your draft is retained." })
    end
  end
  local loading = view.resuming
  if loading ~= nil then
    view.resuming = nil
    local pending_view = self.views[loading:inspect().id]
    if pending_view ~= nil then
      close_view(self, pending_view)
    else
      local _, dispose_error = loading:dispose()
      if dispose_error ~= nil then
        nvim.notify("louiselm: " .. dispose_error, nvim.log.levels.ERROR)
      end
    end
  end
  local pending = {}
  for cancel, owner in pairs(self.markdown_reads) do
    if owner == view then
      pending[#pending + 1] = cancel
    end
  end
  for _, cancel in ipairs(pending) do
    cancel()
  end
  if self.overview ~= nil and self.overview.session_id == id then
    require("louiselm.ui.session_overview").close(self)
  end
  local state = view.session:inspect()
  if not preserve_attention and self.attention ~= nil and state.acp_session_id ~= nil then
    self.attention:session_disposed(state.acp_session_id)
  end
  restore_winbars(self)
  view.unsubscribe()
  self.views[id] = nil
  release_view(self, view)
  for index, candidate in ipairs(self.view_order) do
    if candidate == id then
      table.remove(self.view_order, index)
      break
    end
  end
  if self.current_id == id then
    self.current_id = nil
    if replacement ~= nil then
      self:switch(replacement)
    else
      for _, candidate in ipairs(self.view_order) do
        if self.views[candidate] ~= nil then
          self:switch(candidate)
          break
        end
      end
    end
  end
  -- Select the survivor before deleting the buffer in its host window.
  view.renderer:dispose()
  render_winbars(self)
  self.decisions:present_next()
end

local function has_queued_work(session)
  local queue = session:queue_inspect()
  return #queue.entries > 0
    or queue.active ~= nil
    or queue.replacement ~= nil
    or queue.pending
    or queue.uncertain_proposal ~= nil
end

---Remove an untouched background view after its owner disposes the Session.
---@param session_id string Local Session identity.
function Chat:discard_empty_background(session_id)
  local view = self.views[session_id]
  if view == nil then
    return
  end
  local phone = view.session:inspect().disposal_reason == "Closed from phone"
  if (self.current_id == session_id and not phone) or view.resuming or view.closing then
    return
  end
  local draft = view.draft
  if #draft.contexts > 0 or draft.pending_skill ~= nil or (not phone and has_queued_work(view.session)) then
    return
  end
  if nvim.api.nvim_buf_is_valid(view.renderer.buffer) and view.renderer:prompt_text() ~= "" then
    return
  end
  if phone and self.current_id == session_id and nvim.api.nvim_get_current_buf() ~= view.renderer.buffer then
    -- A current Chat can be hidden behind another buffer. Never switch that buffer.
    self.current_id = nil
  end
  close_view(self, view, nil, true)
end

local TEMPORARY_LOSS = "Conversation and Staged context will be lost. No Resume."

---Dispose Sessions and remove their chat buffers. Explicit IDs always use one
---Close/Keep confirmation. Active, queued and temporary Sessions also prompt individually.
---@param self louiselm.ui.Chat
---@param session_ids? string[] Non-empty list of attached local IDs; duplicates close once.
---@return boolean started True also when the operator keeps the Sessions.
---@return string? error_message Invalid IDs, changed selection, or lifecycle error. Invalid groups close nothing.
function Chat:close_session(session_ids)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if session_ids ~= nil then
    if type(session_ids) ~= "table" or not nvim.islist(session_ids) or #session_ids == 0 then
      return false, "session IDs must be a non-empty list of strings"
    end
    local selected, seen, labels = {}, {}, {}
    local uncertain_queue = false
    for _, id in ipairs(session_ids) do
      if type(id) ~= "string" or id == "" or id:find("%c") then
        return false, "session IDs must be a non-empty list of strings"
      end
      local view = self.views[id]
      if view == nil then
        return false, "session is not attached: " .. id
      end
      if not seen[id] then
        seen[id] = true
        selected[#selected + 1] = { id = id, view = view }
        local state = view.session:inspect()
        local label = id
        if state.temporary then
          label = label .. " [Temporary] " .. TEMPORARY_LOSS
        end
        if state.name ~= nil and state.name ~= "" and state.name ~= id then
          label = label .. " · " .. state.name:gsub("%c", " ")
        end
        if session_is_active(state.status) then
          label = label .. " [active: " .. state.status .. "]"
        end
        if has_queued_work(view.session) then
          label = label .. " [queued instructions]"
        end
        uncertain_queue = uncertain_queue or view.session:queue_inspect().uncertain
        labels[#labels + 1] = label
      end
    end
    local prompt = string.format("Close %d %s?\n\n", #selected, #selected == 1 and "Session" or "Sessions")
      .. table.concat(labels, "\n")
      .. (
        uncertain_queue
          and "\n\nClosing stops local work and discards drafts. Unreconciled saved queues may remain for review."
        or "\n\nClosing stops active work and discards drafts and queued prompts."
      )
    nvim.cmd.stopinsert()
    if nvim.fn.confirm(prompt, "&Close\n&Keep", 2) ~= 1 then
      return true
    end
    -- Native confirmation can process editor events; never act on a stale group.
    for _, entry in ipairs(selected) do
      if self.disposed or self.views[entry.id] ~= entry.view then
        return false, "session selection changed; select the Sessions again"
      end
    end
    local current_id = self.current_id
    for _, entry in ipairs(selected) do
      if entry.id ~= current_id and self.views[entry.id] == entry.view then
        close_view(self, entry.view)
      end
    end
    -- Close the focused member last so focus moves straight to a survivor.
    if current_id ~= nil and seen[current_id] and self.views[current_id] ~= nil then
      close_view(self, self.views[current_id])
    end
    return true
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local state = view.session:inspect()
  local status = state.status
  local has_queued_prompt = has_queued_work(view.session)
  if state.temporary or has_queued_prompt or session_is_active(status) then
    local prompt
    local uncertain = view.session:queue_inspect().uncertain
    if state.temporary then
      prompt = "Close temporary Session? " .. TEMPORARY_LOSS
      if uncertain then
        prompt = prompt .. " The unreconciled saved queue may remain for review."
      elseif session_is_active(status) or has_queued_prompt then
        prompt = prompt .. " Active work stops and queued prompts are discarded."
      end
    elseif uncertain then
      prompt = "close local louiselm Session? The unreconciled saved queue may remain for review. "
    else
      prompt = has_queued_prompt and "close active louiselm session and discard queued prompt? "
        or "close active louiselm session? "
    end
    -- A second ui.select can toggle away the permission picker without opening
    -- a confirmation. Native confirm leaves that decision alone on Keep/Escape.
    nvim.cmd.stopinsert()
    local choice = nvim.fn.confirm(prompt, "&Close\n&Keep", 2)
    if choice == 1 and not self.disposed and self.views[view.session:inspect().id] == view then
      close_view(self, view)
    end
    return true
  end
  close_view(self, view)
  return true
end

---Cancel the current session turn.
---@param self louiselm.ui.Chat
---@return boolean sent
---@return string? error_message Lifecycle or session error.
function Chat:cancel()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local state = view.session:inspect()
  local offer = state.stop_recovery
  if not offer then
    return view.session:cancel()
  end
  local prompt = "No reply to Stop in " .. state.id .. ". The turn outcome is uncertain."
  if #offer.siblings > 0 then
    prompt = prompt .. " The shared process stays open for " .. table.concat(offer.siblings, ", ") .. "."
  end
  if state.temporary then
    prompt = prompt .. " This temporary Session cannot resume."
  end
  if has_queued_work(view.session) then
    prompt = prompt .. " Closing discards queued prompts."
  end
  local close = "Close this Session and keep the draft"
  Picker.select({ "Keep waiting", close }, { prompt = prompt }, function(choice)
    if choice ~= close or self.disposed or self.current_id ~= state.id or self.views[state.id] ~= view then
      return
    end
    -- The Agent can answer or a shared worker can join while the picker is open.
    if not nvim.deep_equal(view.session:inspect().stop_recovery, offer) then
      return
    end
    local function finished(ok)
      if
        not ok
        and not self.disposed
        and self.views[state.id] == view
        and nvim.api.nvim_buf_is_valid(view.renderer.buffer)
      then
        view.renderer:failure("Close was not confirmed. Check the Agent before sending again.")
      end
    end
    view.session:dispose("Closed after Stop · turn outcome uncertain", finished)
  end)
  return true
end

---Stop the exact active turn and reserve the current visible draft and context.
---@param self louiselm.ui.Chat
---@return boolean? started
---@return string? error_message
function Chat:stop_and_send()
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return nil, "no chat session is attached"
  end
  if view.replay_events ~= nil then
    return nil, "Session history is still loading"
  end
  local state = view.session:inspect()
  if state.turn_id == nil then
    return nil, "session has no active turn"
  end
  local visible, conflict = reconcile_draft(self, view)
  if visible == nil then
    return nil, conflict
  end
  local text, err = view.draft:prompt_text(visible, true)
  if text == nil then
    return nil, err
  end
  return queue_prompt(self, view, text, state.turn_id)
end

---Inspect, continue, cancel, reorder, or replace submitted waiting instructions.
---@param self louiselm.ui.Chat
---@return boolean opened
---@return string? error_message
function Chat:manage_queue()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local queue = view.session:queue_inspect()
  if queue.disposed or view.session:inspect().status == "disposed" then
    return false, "Session is closed"
  end
  local choices = {}
  if queue.paused and not queue.uncertain then
    choices[#choices + 1] = { action = "continue", label = "Continue queue" }
  end
  if queue.active ~= nil then
    local active_text = queue.active.display_text:match("^[^\n]*") or ""
    choices[#choices + 1] = {
      action = "active",
      index = 0,
      entry = queue.active,
      label = (queue.active_status or "admitting") .. ": " .. active_text,
    }
  end
  if queue.replacement ~= nil then
    local replacement = queue.replacement
    local first_line = replacement.entry.display_text:match("^[^\n]*") or ""
    choices[#choices + 1] = {
      action = "replacement",
      index = 0,
      entry = replacement.entry,
      label = "replacement "
        .. replacement.status
        .. " (cancellation "
        .. replacement.cancellation
        .. "): "
        .. first_line,
    }
  end
  for index, entry in ipairs(queue.entries) do
    local first_line = entry.display_text:match("^[^\n]*") or ""
    choices[#choices + 1] = { action = "entry", index = index, entry = entry, label = index .. ". " .. first_line }
  end
  if queue.uncertain_proposal ~= nil then
    local replacement = queue.uncertain_proposal.replacement
    if replacement ~= nil then
      local first_line = replacement.entry.display_text:match("^[^\n]*") or ""
      choices[#choices + 1] = {
        action = "proposal",
        index = 0,
        entry = replacement.entry,
        label = "unconfirmed replacement: " .. first_line,
      }
    end
    for index, entry in ipairs(queue.uncertain_proposal.entries) do
      local first_line = entry.display_text:match("^[^\n]*") or ""
      choices[#choices + 1] = {
        action = "proposal",
        index = index,
        entry = entry,
        label = "unconfirmed " .. index .. ". " .. first_line,
      }
    end
  end
  if #choices == 0 then
    return false, queue.reason or "Session queue is empty"
  end
  local function current()
    return not self.disposed and self.views[view.session:inspect().id] == view
  end
  local function result(ok, err)
    if current() and not ok then
      nvim.notify("louiselm: " .. (err or "queue change failed"), nvim.log.levels.ERROR)
    end
  end
  local function start(ok, err)
    if not ok then
      result(false, err)
    end
  end
  Picker.select(choices, {
    prompt = queue.reason and ("Session queue (" .. queue.reason .. "): ") or "Session queue: ",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice == nil or not current() then
      return
    end
    if choice.action == "continue" then
      start(view.session:queue_continue(queue.revision, result))
      return
    end
    local entry, index = choice.entry, choice.index
    local actions = { "Inspect" }
    if choice.action == "active" and queue.recovery_review then
      actions[#actions + 1] = "Settled, drop it"
      actions[#actions + 1] = "Resend once"
    elseif choice.action == "entry" or (choice.action == "active" and queue.active_status == "not_sent") then
      actions[#actions + 1] = "Cancel"
      actions[#actions + 1] = "Replace"
    elseif choice.action == "replacement" and queue.replacement.status == "unsent" then
      actions[#actions + 1] = "Cancel"
    end
    if choice.action == "entry" then
      if index > 1 then
        actions[#actions + 1] = "Move earlier"
      end
      if index < #queue.entries then
        actions[#actions + 1] = "Move later"
      end
    end
    Picker.select(actions, { prompt = "Waiting instruction: " }, function(action)
      if action == nil or not current() then
        return
      end
      if action == "Inspect" then
        local lines = nvim.split(nvim.inspect(entry.prompt), "\n", { plain = true })
        local window
        window = Inspector.open(lines, function()
          self.tool_inspect_windows[window] = nil
        end, "Waiting instruction")
        self.tool_inspect_windows[window] = true
      elseif action == "Cancel" then
        start(view.session:queue_cancel(entry.id, queue.revision, result))
      elseif action == "Settled, drop it" or action == "Resend once" then
        local verdict = action == "Settled, drop it" and "drop" or "resend"
        start(view.session:queue_resolve_active(entry.id, queue.revision, verdict, result))
      elseif action == "Replace" then
        nvim.ui.input({ prompt = "Replacement text (without context): ", default = entry.display_text }, function(value)
          if value ~= nil and value ~= "" and current() then
            start(view.session:queue_replace(entry.id, queue.revision, value, result))
          end
        end)
      else
        local target = action == "Move earlier" and index - 1 or index + 1
        start(view.session:queue_move(entry.id, target, queue.revision, result))
      end
    end)
  end)
  return true
end

---Inspect current configuration. While busy only Reader can be switched off.
---@param self louiselm.ui.Chat
---@return boolean opened
---@return string? error_message Lifecycle or state error.
function Chat:session_options()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local state = view.session:inspect()
  if #state.config_options == 0 and not state.reader then
    return false, "session has no standard ACP options"
  end
  open_session_options(self, view, false)
  return true
end

---Open and refresh the account-limit detail view for one configured Agent.
---@param self louiselm.ui.Chat
---@param agent_name? string Configured Agent; defaults to the active Session's Agent.
---@return boolean opened
---@return string? error_message Validation or API error.
function Chat:show_limits(agent_name)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if agent_name == nil then
    local view = self.current_id and self.views[self.current_id]
    if view == nil then
      return false, "no chat session is attached; pass an Agent name"
    end
    agent_name = view.session:inspect().agent
  end
  local state, inspect_error = self.api:inspect_agent_limits(agent_name)
  if state == nil then
    return false, inspect_error or "could not inspect Agent account limits"
  end
  local previous = self.limits_buffers[agent_name]
  if previous ~= nil and nvim.api.nvim_buf_is_valid(previous) then
    nvim.api.nvim_buf_delete(previous, { force = true })
  end
  local buffer = Limits.open(agent_name, state)
  self.limits_buffers[agent_name] = buffer
  refresh_limits(self, agent_name)
  return true
end

---Change one option on the current idle session.
---@param self louiselm.ui.Chat
---@param id string Option identifier.
---@param value string|boolean New typed option value.
---@param callback? fun(options: louiselm.session.ConfigOption[]?, error?: string) Completion callback.
---@return string|number? request_id
---@return string? error_message
function Chat:set_config_option(id, value, callback)
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return nil, "no chat session is attached"
  end
  return view.session:set_config_option(id, value, callback)
end

---Persist Auto or a whole-pair pin for the current idle Session.
---@param self louiselm.ui.Chat
---@param enabled boolean True explicitly returns to Auto; false pins the confirmed pair.
---@param callback? fun(error?: string) Durable acknowledgement; suppressed after Session Disposal.
---@return boolean accepted
---@return string? error_message Lifecycle, configuration or validation error.
function Chat:set_auto(enabled, callback)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  return view.session:set_auto(enabled, callback)
end

---Submit text to the current Session queue; slash commands are passed through unchanged.
---@param self louiselm.ui.Chat
---@param text? string Prompt text; defaults to the current buffer prompt line.
---@return boolean? started Admission started, or nil on immediate failure.
---@return string? error_message Validation or session error.
function Chat:submit(text)
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return nil, "no chat session is attached"
  end
  local from_buffer = text == nil
  if view.replay_events ~= nil or (from_buffer and view.replay_active) then
    if from_buffer then
      submit_hint(view, "Loading history. Press Enter again when ready.")
    end
    return nil, "Session history is still loading"
  end
  if text ~= nil and type(text) ~= "string" then
    return nil, "prompt must be a non-empty string"
  end
  local visible_text, conflict = reconcile_draft(self, view)
  if visible_text == nil then
    return nil, conflict
  end
  if from_buffer then
    text = visible_text
  end
  local text_error
  text, text_error = view.draft:prompt_text(text, from_buffer)
  if text == nil then
    if from_buffer then
      submit_hint(view, "Type a prompt or add context before sending.")
    end
    return nil, text_error
  end
  local status = view.session:inspect().status
  if not from_buffer then
    view.input_revision = view.input_revision + 1
    set_prompt_line(view, view.draft.context_prefix .. text)
  end
  if status == "starting" then
    local message = "Still starting. Draft kept. Press Enter in Insert mode when ready."
    nvim.notify("louiselm: " .. message, nvim.log.levels.WARN)
    return nil, message
  end
  if status ~= "ready" and not ACTIVE_TURN_STATUS[status] then
    self.notify_error("session is not ready")
    return nil, "session is not ready"
  end
  -- Stop and Send reports its own immediate refusal through the command.
  local started, err = queue_prompt(self, view, text)
  if err then
    self.notify_error(err)
  end
  return started, err
end

---Queue a context item for the current chat prompt.
---@param self louiselm.ui.Chat
---@param item louiselm.ui.ContextItem Context item.
---@return boolean queued
---@return string? error_message Validation or lifecycle error.
function Chat:queue_context(item)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  return queue_context(self, view, item)
end

---@param self louiselm.ui.Chat
---@param capture fun(buffer: integer): louiselm.ui.ContextItem?, string?
---@param buffer? integer
---@return boolean queued
---@return string? error_message
local function queue_source(self, capture, buffer)
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  buffer = buffer or context_source(view)
  if not nvim.api.nvim_buf_is_loaded(buffer) then
    return false, "context source buffer is no longer loaded"
  end
  local item, err = capture(buffer)
  if item == nil then
    return false, err
  end
  return queue_context(self, view, item)
end

---Queue the invoking buffer path or, inside Chat, the view's source path.
---@param self louiselm.ui.Chat
---@return boolean queued
---@return string? error_message Context or lifecycle error.
function Chat:mention_buffer()
  return queue_source(self, Context.buffer)
end

---Queue error and warning diagnostics from the invoking buffer or Chat source.
---@param self louiselm.ui.Chat
---@return boolean queued
---@return string? error_message Context or lifecycle error.
function Chat:mention_diagnostics()
  return queue_source(self, Context.diagnostics.context)
end

---Queue the active Visual selection or completed marks in the invoking buffer or Chat source.
---@param self louiselm.ui.Chat
---@param buffer? integer Override the source buffer for completed marks.
---@return boolean queued
---@return string? error_message Context or selection error.
function Chat:send_selection(buffer)
  return queue_source(self, Context.selection, buffer)
end

---Queue the chosen file in the Session that opened the picker, even after a switch.
---@param self louiselm.ui.Chat
---@param root? string Directory to scan.
---@return boolean started
---@return string? error_message Picker or lifecycle error.
function Chat:pick_file(root)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  if view.cancel_file_scan then
    cancel_file_scan(view)
    nvim.notify("louiselm: file search cancelled")
    return true
  end
  local cancel, list_error = Context.files.pick(root, function(path, search_error)
    if search_error then
      self.notify_error(search_error)
      return
    end
    if path == nil or self.disposed then
      return
    end
    local status = view.session:inspect().status
    if status == "disposing" or status == "disposed" then
      nvim.notify("louiselm: file choice discarded because the Session stopped", nvim.log.levels.WARN)
      return
    end
    local item, err = Context.files.context(path)
    if not item then
      nvim.notify("louiselm: " .. err, nvim.log.levels.ERROR)
      return
    end
    local _, queue_error = queue_context(self, view, item)
    if queue_error then
      nvim.notify("louiselm: " .. queue_error, nvim.log.levels.ERROR)
    end
  end, function()
    view.cancel_file_scan = nil
    return not self.disposed
      and self.views[self.current_id] == view
      and nvim.api.nvim_buf_is_loaded(view.renderer.buffer)
      and not self.decisions:is_active()
  end)
  view.cancel_file_scan = cancel
  return cancel ~= nil, list_error
end

---Pick a skill and queue its slash invocation for the active chat prompt.
---@param self louiselm.ui.Chat
---@return boolean started
---@return string? error_message Picker or lifecycle error.
function Chat:pick_skill()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local state = view.session:inspect()
  if state.skills_policy == "off" then
    return false,
      "skill picker is disabled; set skills.policy or the Agent's skills.policy before creating a Session; run :checkhealth louiselm"
  end
  local skills = self.skills
  if #self.skill_paths > 0 then
    local diagnostics
    skills, diagnostics = Skills.discover(self.skill_paths, state.working_dir)
    for _, diagnostic in ipairs(diagnostics) do
      if diagnostic.code == "missing_dependency" then
        return false, diagnostic.message
      end
    end
    if #diagnostics == 0 then
      self.skill_warning_signature = nil
    else
      local signature_parts = {}
      for _, diagnostic in ipairs(diagnostics) do
        signature_parts[#signature_parts + 1] = diagnostic.path .. "\0" .. diagnostic.message
      end
      local signature = table.concat(signature_parts, "\0")
      if signature ~= self.skill_warning_signature then
        nvim.notify(
          string.format(
            "louiselm: skill discovery found %d issue(s); run :checkhealth louiselm for details",
            #diagnostics
          ),
          nvim.log.levels.WARN
        )
        self.skill_warning_signature = signature
      end
    end
  end
  if #skills == 0 then
    return false, "no chat skills configured"
  end
  return Context.skills.pick(skills, function(skill, error_message)
    if skill ~= nil then
      local content = Skills.read(skill.path)
      local selected = {
        name = skill.name,
        description = skill.description,
        path = skill.path,
        content = content,
        explicit_only = skill.explicit_only == true,
        phase = skill.phase,
      }
      local queued, queue_error = queue_skill(self, view, selected, state.skills_policy == "native")
      if not queued or queue_error ~= nil then
        nvim.notify("louiselm: " .. (queue_error or "could not queue skill"), nvim.log.levels.ERROR)
      end
    elseif error_message ~= nil then
      nvim.notify("louiselm: " .. error_message, nvim.log.levels.ERROR)
    end
  end)
end

---Create a session and attach it; select an agent when no name is supplied.
---@param self louiselm.ui.Chat
---@param agent_name? string Configured agent name.
---@param options? louiselm.session.Options Session creation options.
---@return louiselm.session.Session? session Created session, or nil while the picker is open.
---@return string? error_message Validation or creation error.
function Chat:new_session(agent_name, options)
  if self.disposed then
    return nil, "chat UI is disposed"
  end
  if agent_name == nil then
    if #self.agents == 0 then
      return nil, "no chat agents configured"
    end
    if #self.agents > 1 then
      if self.decisions:is_active() then
        return nil, DECISION_OPEN_ERROR
      end
      Picker.select(self.agents, {
        prompt = "louiselm agent: ",
        format_item = function(name)
          local command = self.agent_commands[name]
          return command and nvim.fn.executable(command) == 0 and name .. " (command not found)" or name
        end,
      }, function(choice)
        if choice ~= nil then
          local _, err = self:new_session(choice, options)
          if err then
            nvim.notify("louiselm: " .. err, nvim.log.levels.ERROR)
          end
        end
      end)
      return nil
    end
    agent_name = self.agents[1]
  end
  if type(agent_name) ~= "string" or agent_name == "" then
    return nil, "agent name must be a non-empty string"
  end
  local session, session_error = self.api:create_session(agent_name, options)
  if session == nil then
    return nil, session_error
  end
  local attached, attach_error = self:attach(session)
  if not attached then
    local _, dispose_error = session:dispose()
    return nil, dispose_error or attach_error
  end
  local state = session:inspect()
  local view = self.views[state.id]
  for _, item in ipairs(self.initial_contexts) do
    local queued, queue_error = queue_context(self, view, item)
    if not queued then
      return nil, queue_error
    end
  end
  local catalog = Catalog.resolve(state, self.skill_paths, self.skill_catalog)
  if catalog then
    view.draft:set_catalog(catalog)
  end
  local instructions = self.instructions_context or Instructions.link(self.instructions_file, state.working_dir)
  if instructions then
    local queued, queue_error = queue_context(self, view, instructions)
    if not queued then
      return nil, queue_error
    end
  end
  return session
end

---Hand the current session's reviewed transcript off to a configured Agent:
---pick a target Agent, create and seed its session the same way
---`new_session` does, then open the editable transcript review buffer.
---@param self louiselm.ui.Chat
---@return boolean started
---@return string? error_message Validation or session-state error.
function Chat:hand_off()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local source_id = self.current_id
  local source_view = source_id and self.views[source_id]
  if source_view == nil then
    return false, "no chat session is attached"
  end
  local source_state = source_view.session:inspect()
  if
    (source_state.status ~= "ready" and source_state.status ~= "error")
    or #source_view.session:queue_inspect().entries > 0
  then
    return false, "current session has an active turn; finish or cancel it before handing off"
  end
  if #self.agents < 2 then
    return false, "handoff requires at least two configured agents"
  end

  local candidates = self.agents

  Picker.select(candidates, { prompt = "louiselm handoff target: " }, function(agent_name)
    if agent_name == nil or self.disposed or self.views[source_id] ~= source_view then
      return
    end
    local target_session, session_error = self:new_session(agent_name)
    if target_session == nil then
      nvim.notify("louiselm: " .. (session_error or "could not create handoff target session"), nvim.log.levels.ERROR)
      return
    end
    local _, handoff_error = self:open_handoff(target_session, source_id)
    if handoff_error ~= nil then
      nvim.notify("louiselm: " .. handoff_error, nvim.log.levels.ERROR)
    end
  end)
  return true
end

local resume_current_session

---@param self louiselm.ui.Chat
---@param view louiselm.ui.ChatView
local function choose_resume_permissions(self, view)
  local id = view.session:inspect().id
  if
    self.disposed
    or self.views[id] ~= view
    or self.current_id ~= id
    or view.resume_choice ~= nil
    or self.decisions:is_active()
  then
    return
  end
  local choice = {}
  view.resume_choice = choice
  local items = { { name = "Cancel", description = "Keep this Session stopped; retain its draft" } }
  for _, mode in ipairs(view.resume_permission_modes or {}) do
    items[#items + 1] = mode
  end
  Picker.select(items, {
    prompt = "Resume: choosing a mode replaces saved permissions: ",
    format_item = function(item)
      return item.name .. (item.description and (" — " .. item.description) or "")
    end,
  }, function(selected)
    if view.resume_choice ~= choice then
      return
    end
    view.resume_choice = nil
    if
      selected == nil
      or selected == items[1]
      or not nvim.tbl_contains(items, selected)
      or self.disposed
      or self.views[id] ~= view
      or self.current_id ~= id
    then
      return
    end
    local started, resume_error = resume_current_session(self, selected.id)
    if not started then
      nvim.notify("louiselm: " .. (resume_error or "could not resume Session"), nvim.log.levels.ERROR)
    end
  end)
end

---@param self louiselm.ui.Chat
---@param agent string?
---@param acp_session_id string
---@return string? id
---@return boolean? ambiguous
local function active_conversation(self, agent, acp_session_id)
  local found
  for _, id in ipairs(self.api:list_sessions()) do
    local existing = self.api:get_session(id)
    local state = existing and existing:inspect()
    if
      state
      and (not agent or state.agent == agent)
      and state.acp_session_id == acp_session_id
      and state.status ~= "disposed"
      and state.status ~= "error"
    then
      if found then
        return found, true
      end
      found = id
    end
  end
  return found
end

---@param self louiselm.ui.Chat
---@param resume_mode? string Explicit replacement, never inferred from approval policy.
---@return boolean started
---@return string? error_message
resume_current_session = function(self, resume_mode)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  local view = self.current_id and self.views[self.current_id]
  if view == nil then
    return false, "no chat session is attached"
  end
  local state = view.session:inspect()
  if state.temporary then
    return false, "Temporary Sessions cannot be resumed. Use :LouiselmSessionNew temporary to start another."
  end
  if state.status ~= "disposed" and state.status ~= "error" then
    return false, "current Session is still active"
  end
  if state.acp_session_id == nil then
    return false, "current Session has no ACP Session id to resume"
  end
  if view.resuming ~= nil or view.resume_choice ~= nil then
    return true
  end
  if resume_mode == nil and view.resume_permission_modes ~= nil then
    choose_resume_permissions(self, view)
    return true
  end
  if active_conversation(self, state.agent, state.acp_session_id) then
    return false, "this conversation already has an active Session; switch to it"
  end

  local settled = false
  local session, load_error
  session, load_error = self.api:load_session(state.agent, state.acp_session_id, {
    cwd = state.working_dir,
    name = state.name ~= state.id and state.name ~= state.acp_session_id and state.name or nil,
    resume_mode = resume_mode,
  }, function(ready, ready_error)
    nvim.schedule(function()
      if settled then
        return
      end
      settled = true
      if self.disposed or self.views[state.id] ~= view or view.resuming ~= session or session == nil then
        return
      end
      local loading = view.resuming
      view.resuming = nil
      local replacement = self.views[loading:inspect().id]
      if ready == nil or ready ~= loading or ready:inspect().status ~= "ready" or replacement == nil then
        local modes = loading:inspect().resume_permission_modes
        if replacement ~= nil then
          close_view(self, replacement)
        else
          local _, dispose_error = loading:dispose()
          if dispose_error ~= nil then
            ready_error = (ready_error or "could not resume Session") .. "; " .. dispose_error
          end
        end
        if modes ~= nil then
          view.resume_permission_modes = modes
          view.renderer:append({
            "Saved permissions cannot be restored. Resume requires an explicit replacement mode or Cancel.",
          })
          choose_resume_permissions(self, view)
          return
        end
        local message = ready_error or "could not resume Session"
        view.renderer:failure("Resume failed: " .. message .. ". Use :LouiselmResume to retry.")
        nvim.notify("louiselm: " .. message, nvim.log.levels.ERROR)
        return
      end
      -- Capture at success, so edits made during load stay with the conversation.
      -- Draft snapshots deliberately exclude the committed next-turn queue.
      local text = view.renderer:prompt_text()
      replacement.draft = view.draft:snapshot()
      replacement.source_buffer = view.source_buffer
      replacement.workflow_phase = view.workflow_phase
      replacement.last_forensics_path = view.last_forensics_path
      replacement.renderer:replace_prompt(text)
      close_view(self, view, ready:inspect().id)
      if self.attention ~= nil then
        self.attention:session_resumed(state.acp_session_id)
      end
    end)
  end)
  if session == nil then
    settled = true
    return false, load_error or "could not resume Session"
  end
  view.resuming = session
  local attached, attach_error = self:attach(session, { background = true })
  if not attached then
    settled = true
    view.resuming = nil
    local _, dispose_error = session:dispose()
    return false, dispose_error or attach_error
  end
  view.renderer:append({ "Resuming this Session…" })
  return true
end

---Reload the current stopped conversation without discovery or automatic submission.
---The old view and its editable draft survive failed loads; success replaces the view.
---@param self louiselm.ui.Chat
---@return boolean started
---@return string? error_message Missing identity, managed/active Session or immediate load failure.
function Chat:resume_current_session()
  return resume_current_session(self)
end

local FULL_HISTORY = "Search full history"

---@param sessions louiselm.session.DiscoveredSession[]
---@param all_workspaces boolean?
---@param recent boolean
---@param pattern string?
---@param choose fun(selected?: louiselm.session.DiscoveredSession|string, query?: string)
local function select_history(sessions, all_workspaces, recent, pattern, choose)
  -- A second Snacks select would close the first without calling our callback.
  local provider = package.loaded["snacks.picker"]
  if type(provider) == "table" and provider.select == nvim.ui.select and provider.get({ source = "select" })[1] then
    choose(nil)
    nvim.notify("louiselm: finish the open picker and try Resume again", nvim.log.levels.WARN)
    return
  end
  local title = all_workspaces and "louiselm session (all workspaces)" or "louiselm session"
  local items = sessions ---@type (louiselm.session.DiscoveredSession|string)[]
  local snacks = { pattern = pattern }
  local shortcut, filter
  if recent then
    -- Keep Enter on the newest Session. The action stays in the first screen even on long lists.
    items = nvim.list_slice(sessions)
    table.insert(items, 2, FULL_HISTORY)
    snacks.title = "Ctrl-L  " .. FULL_HISTORY .. " · " .. title
    snacks.on_show = function(picker)
      filter = picker.input.filter
    end
    -- The action row itself can be filtered out, including when there are no matches.
    snacks.win = {
      input = { keys = { ["<C-l>"] = { "full_history", mode = { "n", "i" } } } },
      list = { keys = { ["<C-l>"] = "full_history" } },
    }
    snacks.actions = {
      full_history = function(picker)
        shortcut = picker.input:get()
        picker:close()
      end,
    }
  end
  local selecting = true
  Picker.select(items, {
    prompt = title .. ": ",
    snacks = snacks,
    format_item = function(item)
      return type(item) == "string" and item or discovered_session_summary(item)
    end,
  }, function(item)
    if shortcut or item == FULL_HISTORY then
      choose(FULL_HISTORY, shortcut or (filter and filter.pattern))
    elseif selecting and item ~= nil then
      -- Native inputlist() returns inside the scheduled discovery callback.
      -- Let Neovim leave the picker before opening Chat in Insert mode.
      nvim.defer_fn(function()
        choose(item)
      end, 0)
    else
      choose(item)
    end
  end)
  selecting = false
end

---@param self louiselm.ui.Chat
---@param all_workspaces? boolean
---@param target? {id:string, agent?:string, fallback:fun(reason:string)}
local function discover_for_resume(self, all_workspaces, target)
  local options = {}
  if not all_workspaces then
    options.cwd = nvim.fn.getcwd()
  end

  local discovery = {}
  self.resume_discovery = discovery
  local discovered, pattern = false, nil
  local function cancel()
    if self.resume_discovery == discovery then
      stop_resume_discovery(self)
      self.resume_discovery = nil
    end
  end

  local function expand(more, query)
    local loading = DecisionPrompt.new()
    discovery.loading = loading
    local shown, err = loading:inspect({ "Loading full history…  Esc to cancel" }, "Resume", cancel)
    if not shown or not loading:contains_current() then
      cancel()
      nvim.notify("louiselm: " .. (err or "could not show loading status"), nvim.log.levels.ERROR)
      return
    end
    -- Closing the window directly also cancels, even if an Agent never replies.
    nvim.api.nvim_create_autocmd("BufWinLeave", {
      buffer = loading.buffer,
      once = true,
      callback = nvim.schedule_wrap(function()
        if discovery.loading == loading then
          cancel()
        end
      end),
    })
    pattern = query
    discovered = false
    more()
  end

  ---@param sessions louiselm.session.DiscoveredSession[]
  ---@param errors louiselm.session.DiscoveryError[]
  ---@param more? fun()
  local function show(sessions, errors, more)
    -- ACP process callbacks are fast events; all selection and buffer work stays on the main loop.
    nvim.schedule(function()
      if discovered or self.disposed or self.resume_discovery ~= discovery then
        return
      end
      discovered = true
      if not more then
        discovery.cancel = nil
        if discovery.loading then
          local visible = discovery.loading:contains_current()
          stop_resume_discovery(self)
          if not visible then
            self.resume_discovery = nil
            return
          end
        end
      end
      if not target and self.decisions:is_active() then
        cancel()
        return
      end
      if not target and #errors > 0 then
        local message = "session discovery: " .. discovery_error_summary(errors)
        if #sessions == 0 then
          self.notify_error(message)
        else
          nvim.notify("louiselm: " .. message, nvim.log.levels.WARN)
        end
      end
      if not target and #sessions == 0 then
        self.resume_discovery = nil
        if #errors == 0 then
          nvim.notify("louiselm: no recoverable sessions found", nvim.log.levels.INFO)
        end
        return
      end

      local selected_once = false
      local function load(selected, query)
        if selected_once or self.disposed or self.resume_discovery ~= discovery then
          return
        end
        selected_once = true
        if more and selected == FULL_HISTORY and not self.decisions:is_active() then
          return expand(more, query)
        end
        stop_resume_discovery(self)
        if selected == nil or not nvim.tbl_contains(sessions, selected) or self.decisions:is_active() then
          self.resume_discovery = nil
          if target then
            target.fallback("Recovery unavailable while another decision is open.")
          end
          return
        end
        -- A Session may have opened since discovery, even while the picker was visible.
        local existing = active_conversation(self, selected.agent, selected.session_id)
        if existing then
          self.resume_discovery = nil
          local switched, err = self:switch(existing)
          if not switched and target then
            target.fallback("Could not switch to the live Session.")
          elseif not switched then
            nvim.notify(
              "louiselm: this conversation is already open. " .. (err or "Could not switch to it"),
              nvim.log.levels.WARN
            )
          end
          return
        end
        local settled = false
        local session, load_error
        session, load_error = self.api:load_session(selected.agent, selected.session_id, {
          cwd = selected.cwd,
        }, function(ready_session, ready_error)
          nvim.schedule(function()
            if settled or self.disposed or self.resume_discovery ~= discovery or session == nil then
              return
            end
            settled = true
            self.resume_discovery = nil
            local state = session:inspect()
            local view = self.views[state.id]
            if view == nil or view.session ~= session then
              return
            end
            if ready_session == session and state.status == "ready" and ready_error == nil then
              if self.attention ~= nil then
                self.attention:session_resumed(state.acp_session_id)
              end
              return
            end
            view.resume_permission_modes = state.resume_permission_modes
            if target then
              close_view(self, view)
              return target.fallback(
                view.resume_permission_modes and "Recovery requires a permission choice. Use :LouiselmResume!."
                  or "Recovery failed. The Agent could not load this Session."
              )
            end
            local _, dispose_error = session:dispose()
            if dispose_error ~= nil then
              nvim.notify("louiselm: " .. dispose_error, nvim.log.levels.ERROR)
            end
            if view.resume_permission_modes ~= nil then
              choose_resume_permissions(self, view)
            else
              nvim.notify("louiselm: " .. (ready_error or "could not load session"), nvim.log.levels.ERROR)
            end
          end)
        end)
        if session == nil then
          settled = true
          self.resume_discovery = nil
          if target then
            return target.fallback("Recovery failed. Could not start the Agent.")
          end
          nvim.notify("louiselm: " .. (load_error or "could not load session"), nvim.log.levels.ERROR)
          return
        end
        discovery.session = session
        local attached, attach_error = self:attach(session)
        if not attached then
          self.resume_discovery = nil
          local _, dispose_error = session:dispose()
          if target then
            return target.fallback("Recovery failed. Could not attach the Session.")
          end
          nvim.notify(
            "louiselm: " .. (dispose_error or attach_error or "could not attach loaded session"),
            nvim.log.levels.ERROR
          )
        end
      end
      if target then
        local match
        for _, item in ipairs(sessions) do
          if item.session_id == target.id and (not target.agent or target.agent == item.agent) then
            if match then
              self.resume_discovery = nil
              return target.fallback("Multiple Agents list this Session.")
            end
            match = item
          end
        end
        if not match then
          self.resume_discovery = nil
          return target.fallback(
            #errors > 0 and "Session discovery failed." or "No matching Session available for recovery."
          )
        end
        return load(match)
      end
      local opened, picker_error = pcall(select_history, sessions, all_workspaces, more ~= nil, pattern, load)
      if not opened then
        cancel()
        local reason = type(picker_error) == "string" and "Resume picker failed" or "Resume picker raised an error"
        nvim.notify("louiselm: " .. reason, nvim.log.levels.ERROR)
      end
    end)
  end
  if not target then
    options.on_recent = show
  end
  local started, discovery_error, cancel_read = self.api:discover_sessions(options, show)
  discovery.cancel = cancel_read
  if not started and self.resume_discovery == discovery then
    self.resume_discovery = nil
  end
  return started, discovery_error
end

---Recover the current stopped Session, or discover a prior ACP session to load.
---@param self louiselm.ui.Chat
---@param all_workspaces? boolean Omit the current-workspace filter when true.
---@return boolean started
---@return string? error_message Validation or discovery startup error.
function Chat:resume_session(all_workspaces)
  if self.disposed then
    return false, "chat UI is disposed"
  end
  if self.decisions:is_active() then
    return false, DECISION_OPEN_ERROR
  end
  if all_workspaces ~= nil and type(all_workspaces) ~= "boolean" then
    return false, "all_workspaces must be a boolean"
  end
  if self.resume_discovery ~= nil then
    return true
  end
  local current = self.current_id and self.views[self.current_id]
  if current ~= nil and (current.resuming ~= nil or current.resume_choice ~= nil) then
    return true
  end
  if current ~= nil and not all_workspaces then
    local status = current.session:inspect().status
    if status == "disposed" or status == "error" then
      return self:resume_current_session()
    end
  end
  return discover_for_resume(self, all_workspaces)
end

---Switch to a live Recall hit or recover a unique match from Agent discovery.
---Only discovery supplies the workspace used to launch a Session.
---@param self louiselm.ui.Chat
---@param hit louiselm.ui.RecallHit
---@param fallback fun(reason:string) Read the transcript if recovery fails.
---@return nil
function Chat:recover_hit(hit, fallback)
  local id = hit.session_id:match("^%w+:(.+)$")
  if not id or self.disposed or self.resume_discovery or self.decisions:is_active() then
    return fallback("Session recovery unavailable while another operation is active.")
  end
  local found, ambiguous = active_conversation(self, hit.agent, id)
  if ambiguous then
    return fallback("Multiple live Sessions match this hit.")
  end
  if found then
    local switched = self:switch(found)
    if not switched then
      fallback("Could not switch to the live Session.")
    end
    return
  end
  local started = discover_for_resume(self, true, { id = id, agent = hit.agent, fallback = fallback })
  if not started then
    fallback("Could not start Session discovery.")
  end
end

---Open a left sidebar with the invoking Session's modified files and edition lines.
---@param self louiselm.ui.Chat
---@return boolean opened
---@return string? error_message
function Chat:session_overview()
  if self.disposed then
    return false, "chat UI is disposed"
  end
  local SessionOverview = require("louiselm.ui.session_overview")
  return SessionOverview.open(self)
end

---Remove chat buffers and event listeners without disposing the sessions.
---@param self louiselm.ui.Chat
---@return boolean disposed
function Chat:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  if self.resume_discovery ~= nil then
    local session = self.resume_discovery.session
    stop_resume_discovery(self)
    self.resume_discovery = nil
    if session ~= nil then
      local _, dispose_error = session:dispose()
      if dispose_error ~= nil then
        nvim.notify("louiselm: " .. dispose_error, nvim.log.levels.ERROR)
      end
    end
  end
  local pending = {}
  for cancel in pairs(self.markdown_reads) do
    pending[#pending + 1] = cancel
  end
  for _, cancel in ipairs(pending) do
    cancel()
  end
  if self.winbar_hover_namespace ~= nil then
    nvim.on_key(nil, self.winbar_hover_namespace)
    self.winbar_hover_namespace = nil
  end
  if self.winbar_hover_autocmd ~= nil then
    nvim.api.nvim_del_autocmd(self.winbar_hover_autocmd)
    self.winbar_hover_autocmd = nil
  end
  local SessionOverview = require("louiselm.ui.session_overview")
  SessionOverview.close(self)
  if self.focus_autocmd then
    nvim.api.nvim_del_autocmd(self.focus_autocmd)
    self.focus_autocmd = nil
  end
  if self.winbar_resize_autocmd ~= nil then
    nvim.api.nvim_del_autocmd(self.winbar_resize_autocmd)
    self.winbar_resize_autocmd = nil
  end
  if self.attention ~= nil then
    self.attention:dispose()
  end
  self.limits_unsubscribe()
  for agent_name in pairs(self.limits_timers) do
    close_limits_timer(self, agent_name)
  end
  restore_winbars(self)
  local retire = {}
  for _, view in pairs(self.views) do
    view.unsubscribe()
    if release_view(self, view, true) then
      retire[view.session] = true
    end
  end
  if self.owns_decisions then
    self.decisions.dispose_when_unattached = true
  end
  if self.decisions.dispose_when_unattached and (self.decisions.chat_owners or 0) == 0 then
    self.decisions:dispose()
  else
    for session in pairs(retire) do
      self.decisions:retire(session)
    end
    self.decisions:present_next(self.session_picker_suspension)
  end
  self.session_picker_suspension = nil
  for window in pairs(self.tool_inspect_windows) do
    if nvim.api.nvim_win_is_valid(window) then
      nvim.api.nvim_win_close(window, true)
    end
  end
  self.tool_inspect_windows = {}
  for _, buffer in pairs(self.limits_buffers) do
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end
  self.limits_buffers = {}
  self.handoffs:dispose()
  for id, view in pairs(self.views) do
    if view.resuming ~= nil then
      local _, dispose_error = view.resuming:dispose()
      view.resuming = nil
      if dispose_error ~= nil then
        nvim.notify("louiselm: " .. dispose_error, nvim.log.levels.ERROR)
      end
    end
    view.unsubscribe()
    view.renderer:dispose()
    self.views[id] = nil
  end
  self.current_id = nil
  self.view_order = {}
  self.winbar_targets = {}
  return true
end

return M
