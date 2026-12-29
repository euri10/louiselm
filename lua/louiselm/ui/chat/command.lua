---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local Agent = require("louiselm.agent")
local Beads = require("louiselm.ui.beads")
local BugReport = require("louiselm.ui.bug_report")
local ForensicsStore = require("louiselm.forensics.store")
local ForensicsView = require("louiselm.forensics.view")
local EvidenceExport = require("louiselm.forensics.export")
local Provenance = require("louiselm.ui.provenance")
local Abandonment = require("louiselm.ui.abandonment")
local Workflow = require("louiselm.routing")
local Qualification = require("louiselm.routing.qualification")
local Paths = require("louiselm.paths")
local Config = require("louiselm.config")
local AttentionPaste = require("louiselm.ui.attention_paste")
local Decisions = require("louiselm.ui.chat.decisions")
local SessionControl = require("louiselm.ui.session_control")

local M = {}
local configured ---@type table?
local dispose_registered ---@type fun()?
local staleness_generation = 0
local control_request ---@type (fun(request: unknown, hooks?: louiselm.ui.ReportHooks): louiselm.SessionControlSnapshot|louiselm.SessionControlSnapshot[]|louiselm.SessionControlDiscovery|nil, string?)?
local phone_subject ---@type (fun(session: louiselm.session.Session): table?, string?)?
-- Controllers from earlier registrations, newest last. They answer read-only so
-- a request queued behind a busy editor, or an exact retry, finds its original
-- record after setup() runs again instead of launching a second child. Only
-- registrations that started an operation retire one, each bounded to 128
-- records (louiselm-ungwb).
local retired_controls = {} ---@type louiselm.ui.SessionControl[]

---@param id string
---@return louiselm.ui.SessionControl? owner Newest retired controller holding the key.
local function retired_control(id)
  for index = #retired_controls, 1, -1 do
    if retired_controls[index]:knows(id) then
      return retired_controls[index]
    end
  end
end

---Identify one exact Session on the current phone-control connection.
---@param session louiselm.session.Session
---@return table? identity
---@return string? error_code
function M.phone_control_subject(session)
  if phone_subject == nil then
    return nil, "unavailable"
  end
  return phone_subject(session)
end

---Operate on the configured editor's explicitly identified child Sessions.
---@param request unknown Data-only request, validated before constructing an owner.
---@return louiselm.SessionControlSnapshot|louiselm.SessionControlSnapshot[]|louiselm.SessionControlDiscovery|nil snapshot Compact state or advertisements.
---@return string? error_message Unavailable registration, invalid request or operation failure.
function M.session_control(request)
  if type(request) == "table" and request.action == "batch" then
    for key in pairs(request) do
      if key ~= "action" and key ~= "manifest" then
        return nil, "batch has unknown field " .. tostring(key)
      end
    end
    local rows, err = require("louiselm.ui.session_batch").expand(request.manifest)
    if not rows then
      return nil, err
    end
    if not rows[1].coordination then
      return nil, "batch review requires coordination"
    end
    request = { action = "batch", requests = rows }
  else
    local err = SessionControl.validate(request)
    if err then
      return nil, err
    end
  end
  if nvim.in_fast_event() then
    return nil, "Session controls require the editor main loop"
  end
  if control_request == nil then
    return nil, "Session controls are unavailable; call louiselm.setup first"
  end
  return control_request(request)
end

local function session_module()
  return require("louiselm.session")
end

---@return string path
local function abandonment_path()
  return nvim.fs.joinpath(Paths.state(), "abandoned.json")
end

---@param chat louiselm.ui.Chat?
---@return louiselm.ui.AbandonedSession[] sessions
---@return string[] blocked
local function exit_snapshot(chat)
  local staged = chat and chat:staged_context() or {}
  local sessions = {}
  local blocked = {}
  for _, verdict in ipairs(session_module().exit_verdict()) do
    local session_staged = staged[verdict.session] or { contexts = 0, pending_skill = false }
    sessions[#sessions + 1] = {
      agent = verdict.agent,
      acp_session_id = verdict.acp_session_id,
      recoverable = verdict.recoverable,
      turn_active = verdict.turn_active,
      staged = session_staged,
    }
    local reasons = {}
    if not verdict.recoverable then
      reasons[#reasons + 1] = "cannot resume"
    end
    if verdict.turn_active then
      reasons[#reasons + 1] = "turn in flight"
    end
    if session_staged.contexts > 0 then
      reasons[#reasons + 1] =
        string.format("%d queued context%s", session_staged.contexts, session_staged.contexts == 1 and "" or "s")
    end
    if session_staged.pending_skill then
      reasons[#reasons + 1] = "skill selection pending"
    end
    if #reasons > 0 then
      blocked[#blocked + 1] = verdict.agent .. ": " .. table.concat(reasons, ", ")
    end
  end
  return sessions, blocked
end

---@param value table<string, louiselm.agent.Definition>
---@return string[] names
local function sorted_agent_names(value)
  local names = {}
  for name in pairs(value) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

---@return table<string, louiselm.agent.Definition>? definitions
local function require_configured_agents()
  local definitions = configured and configured.agents
  if type(definitions) == "table" and next(definitions) ~= nil then
    return definitions
  end
  nvim.notify(
    "louiselm: no Agent configured. See :help louiselm.setup() and :checkhealth louiselm",
    nvim.log.levels.WARN
  )
  return nil
end

---@param config table
---@return louiselm.skills.Policy? policy
---@return string? error_message
local function configured_skill_policy(config)
  local value = type(config.skills) == "table" and config.skills.policy or nil
  return require("louiselm.skills").policy(value)
end

---@param definitions louiselm.agent.Definitions
---@return louiselm.routing.Coordinator? workflow
---@return string? error_message
local function configured_workflow(definitions)
  local path = nvim.fs.joinpath(Paths.state(), "routing-evidence.json")
  return Workflow.new(definitions, path)
end

---@param action "approve"|"reject"
---@param report_path string Explicitly selected comparison report JSON file.
local function decide_comparison(action, report_path)
  local stat = nvim.uv.fs_stat(report_path)
  if stat == nil or stat.type ~= "file" or stat.size > 1024 * 1024 then
    nvim.notify("louiselm: select a regular comparison report file under 1 MiB", nvim.log.levels.ERROR)
    return
  end
  local read_ok, lines = pcall(nvim.fn.readfile, report_path)
  if not read_ok then
    nvim.notify("louiselm: could not read selected comparison report", nvim.log.levels.ERROR)
    return
  end
  local decoded_ok, report = pcall(nvim.json.decode, table.concat(lines, "\n"))
  if not decoded_ok then
    nvim.notify("louiselm: selected comparison report is not valid JSON", nvim.log.levels.ERROR)
    return
  end
  local path = nvim.fs.joinpath(Paths.state(), "routing-evidence.json.qualifications.json")
  local store, store_error = Qualification.new(path)
  if store == nil then
    nvim.notify("louiselm: " .. (store_error or "could not open comparison approvals"), nvim.log.levels.ERROR)
    return
  end
  store:decide({ action = action, report = report }, function(result, decision_error)
    if result == nil then
      nvim.notify("louiselm: " .. (decision_error or "could not save comparison decision"), nvim.log.levels.ERROR)
      return
    end
    local verb = action == "approve" and "approved" or "rejected"
    nvim.notify("louiselm: comparison " .. verb .. " at approval revision " .. result.revision)
  end)
end

-- Probe errors can contain arbitrary stderr or spawn arguments. Only expose
-- known diagnostics and the installed-version process's numeric exit status.
---@param result? louiselm.agent.HealthResult
---@return string?
local function staleness_failure(result)
  if result == nil then
    return "could not start version check"
  end
  if not result.ok then
    if result.code == 0 then
      return "version command returned no output"
    elseif result.code ~= nil then
      return string.format("version command failed (exit %d)", result.code)
    elseif result.error == "executable not found on PATH" then
      return "version executable not found on PATH"
    end
    return "version command failed"
  end
  if result.latest_error == "executable not found on PATH" then
    return "latest-version executable not found on PATH"
  elseif result.latest_error == "latest-version command returned no output" then
    return "latest-version command returned no output"
  elseif result.latest_error ~= nil or (result.outdated == nil and result.latest_version == nil) then
    return "latest-version command failed"
  end
end

---Check configured Agents without blocking chat creation. Publish failures
---and upgrade guidance together once all checks resolve.
---@param definitions table<string, louiselm.agent.Definition>
local function check_agent_staleness(definitions)
  staleness_generation = staleness_generation + 1
  local generation = staleness_generation
  local names = sorted_agent_names(definitions)
  local remaining = #names
  local results = {} ---@type table<string, louiselm.agent.HealthResult>

  local function publish()
    if generation ~= staleness_generation then
      return
    end
    local lines, commands = {}, {}
    local outdated = 0
    local level = nvim.log.levels.INFO
    for _, name in ipairs(names) do
      local result = results[name]
      local failure = definitions[name].latest and staleness_failure(result)
      if failure then
        level = nvim.log.levels.WARN
        lines[#lines + 1] = string.format("louiselm: could not check %s: %s", name, failure)
      elseif result ~= nil and result.latest_version ~= nil and result.outdated == nil then
        lines[#lines + 1] = "louiselm: cannot compare versions for " .. name
      elseif result ~= nil and result.outdated then
        level = nvim.log.levels.WARN
        outdated = outdated + 1
        lines[#lines + 1] = string.format(
          "louiselm: %s is outdated (%s installed, %s upstream)",
          name,
          result.version,
          result.latest_version
        )
        local upgrade = definitions[name].upgrade
        if type(upgrade) == "string" then
          lines[#lines + 1] = "  Manual update: " .. upgrade:gsub("\n", "\n  ")
        elseif upgrade ~= nil then
          local argv = {}
          for _, argument in ipairs(upgrade) do
            argv[#argv + 1] = nvim.fn.shellescape(argument)
          end
          local command = table.concat(argv, " ")
          commands[#commands + 1] = command
          lines[#lines + 1] = "  Upgrade: " .. command
        else
          lines[#lines + 1] =
            "  No upgrade instructions configured. Check this agent's installation instructions before updating."
        end
      end
    end
    if outdated > 1 and #commands == outdated then
      lines[#lines + 1] = "Upgrade all: " .. table.concat(commands, " && ")
    end
    if #lines > 0 then
      nvim.notify(table.concat(lines, "\n"), level)
    end
  end

  for _, name in ipairs(names) do
    local finished = false
    ---@param result? louiselm.agent.HealthResult
    local function complete(result)
      if finished or generation ~= staleness_generation then
        return
      end
      finished = true
      results[name] = result
      remaining = remaining - 1
      if remaining == 0 then
        if nvim.in_fast_event() then
          nvim.schedule(publish)
        else
          publish()
        end
      end
    end
    local _, check_error = Agent.check(definitions[name], complete)
    if check_error ~= nil then
      complete()
    end
  end
end

---Publish the validated setup configuration to the chat command.
---@param config? unknown Validated configuration, or nil to restore defaults.
---@return boolean configured True when the configuration is accepted.
---@return string? error_message Why the configuration was rejected.
function M.configure(config)
  if config == nil then
    configured = nil
    return true
  end
  if type(config) ~= "table" then
    return false, "chat command configuration must be a table"
  end
  configured = nvim.deepcopy(config)
  return true
end

---Surface and clear recovery guidance left by the previous editor exit.
---@return boolean surfaced True when a valid breadcrumb was reported.
function M.surface_abandonment()
  local breadcrumb, breadcrumb_error = Abandonment.consume(abandonment_path())
  if breadcrumb ~= nil then
    nvim.notify(breadcrumb, nvim.log.levels.WARN)
    return true
  end
  if breadcrumb_error ~= nil then
    nvim.notify("louiselm: " .. breadcrumb_error, nvim.log.levels.WARN)
  end
  return false
end

---Handle a click from a LouiseLM Session winbar; clicks before registration or without an active chat are ignored.
---@param _target integer Numeric target encoded in the winbar.
---@param _clicks integer Number of consecutive clicks.
---@param _button string Mouse button name.
---@param _modifiers string Active mouse modifiers.
function M.winbar_click(_target, _clicks, _button, _modifiers) end

-- Winbar/statusline `%{N}@{Function}@` click syntax requires {Function} to be
-- a plain dotted name Vim can resolve at click time -- a call expression like
-- `v:lua.require('...').winbar_click` embedded in that field is never
-- invoked (louiselm-7ios: silently inert, no error). A stable global forwards
-- to the current `M.winbar_click`, which `M.register()` below reassigns.
_G.__louiselm_winbar_click = function(...)
  return M.winbar_click(...)
end

---Register the interactive chat command.
---@param open_form? fun(url: string): table?, string? Open the empty bug form or return a launch error.
---@return boolean registered Always true after the command is registered.
function M.register(open_form)
  if dispose_registered ~= nil then
    dispose_registered()
    dispose_registered = nil
  end
  local chat ---@type louiselm.ui.Chat?
  local control ---@type louiselm.ui.SessionControl?
  local review_prompt ---@type louiselm.ui.DecisionPrompt?
  local attention_paste = AttentionPaste.new()
  local usage ---@type louiselm.ui.UsageView?
  local dispose_recall ---@type fun()?
  local dispose_report ---@type fun()?
  local attention_view ---@type louiselm.ui.AttentionView?
  local inline ---@type louiselm.ui.Inline?
  local jsonl ---@type louiselm.ui.JsonlView?
  local export_cancel ---@type fun()?
  local view_cancel ---@type fun()?
  local markdown_cancel ---@type fun()?
  local disposed = false
  local ensure_chat
  local phone, phone_error = require("louiselm.phone_control").start(configured, function()
    local current = ensure_chat()
    return current and current.api
  end, function(session)
    local current = ensure_chat()
    if current == nil or session.owner ~= current.api then
      nvim.notify("louiselm: created Session could not be shown", nvim.log.levels.WARN)
      return false, "chat owner unavailable"
    end
    local attached, err = current:attach(session, { background = true })
    if not attached then
      nvim.notify("louiselm: created Session could not be shown", nvim.log.levels.WARN)
    end
    return attached, err
  end)
  if phone_error ~= nil then
    nvim.notify("louiselm: phone-control setup unavailable", nvim.log.levels.WARN)
  end
  phone_subject = function(session)
    if phone == nil then
      return nil, "unavailable"
    end
    return phone:subject(session)
  end
  local function dispose_phone()
    if phone == nil then
      return
    end
    local stopped = phone:dispose()
    if not stopped then
      nvim.notify("louiselm: phone-control verifier could not be stopped", nvim.log.levels.WARN)
    end
  end
  local restore_mousemove ---@type boolean?
  local mousemove_observer ---@type integer?

  local notify_error = BugReport.error_notifier()
  ---@param message string?
  local function report_error(message)
    if disposed or message == nil then
      return
    end
    local view = chat and chat.current_id and chat.views[chat.current_id]
    if view then
      view.renderer.failed_send_tick = nil
    end
    notify_error(message)
  end

  local decisions = Decisions.new({
    is_visible = function(session)
      local buffer = nvim.api.nvim_get_current_buf()
      if inline ~= nil and not inline.disposed and inline.session == session then
        return inline.buffer == buffer
      end
      if chat == nil or chat.disposed then
        return false
      end
      local view = chat.views[session:inspect().id]
      return view ~= nil and view.session == session and view.renderer.buffer == buffer
    end,
    is_live = function(session)
      if disposed then
        return false
      end
      if inline ~= nil and not inline.disposed and inline.session == session then
        return inline.buffer ~= nil and nvim.api.nvim_buf_is_valid(inline.buffer)
      end
      if chat == nil or chat.disposed then
        return false
      end
      local view = chat.views[session:inspect().id]
      return view ~= nil and view.session == session and nvim.api.nvim_buf_is_valid(view.renderer.buffer)
    end,
    report_error = function(session, message)
      local view = chat and chat.views[session:inspect().id]
      if view ~= nil and view.session == session then
        view.renderer:failure("Error: " .. message)
      else
        report_error(message)
      end
    end,
  })

  ---@param method "switch_session"|"hand_off"|"inspect_tool"|"inspect_mcp"|"close_session"|"cancel"|"stop_and_send"|"manage_queue"|"session_options"|"pick_skill"|"mention_buffer"|"mention_diagnostics"
  ---@return fun()
  local function chat_command(method)
    return function()
      if chat == nil then
        report_error("no chat session is open")
        return
      end
      local _, command_error = chat[method](chat)
      report_error(command_error)
    end
  end

  local function open_tutor()
    local paths = nvim.api.nvim_get_runtime_file("docs/tutorial.md", false)
    local path = paths[1]
    if path == nil then
      report_error("could not find the bundled Tutor")
      return
    end

    local opened, open_error = pcall(
      nvim.api.nvim_cmd,
      { cmd = "edit", args = { path }, magic = { file = false, bar = false } },
      {}
    )
    if not opened then
      report_error(tostring(open_error))
      return
    end
    local buffer = nvim.api.nvim_get_current_buf()
    nvim.api.nvim_set_option_value("filetype", "markdown", { buf = buffer })
    nvim.api.nvim_set_option_value("modifiable", false, { buf = buffer })
  end

  M.winbar_click = function(target, _, button)
    if button ~= "l" or chat == nil then
      return
    end
    local mouse_position = nvim.fn.getmousepos()
    local clicked_window = type(mouse_position.winid) == "number" and mouse_position.winid or nil
    local _, click_error = chat:winbar_click(target, clicked_window)
    report_error(click_error)
  end

  ---@return louiselm.ui.Chat? value
  ensure_chat = function()
    if chat ~= nil then
      return chat
    end
    local definitions = require_configured_agents()
    if definitions == nil then
      return nil
    end
    local names = sorted_agent_names(definitions)
    check_agent_staleness(definitions)
    local default_policy, policy_error = configured_skill_policy(configured or {})
    if default_policy == nil then
      report_error(policy_error or "invalid skills policy")
      return nil
    end
    local sessions, session_errors = session_module().new(definitions, default_policy, {
      mcp = configured and configured.mcp,
    })
    if sessions == nil then
      report_error("invalid agent configuration (" .. #session_errors .. " errors)")
      return nil
    end
    local workflow, workflow_error = configured_workflow(definitions)
    if workflow == nil then
      report_error(workflow_error or "could not initialize workflow routing")
      return nil
    end
    local new_chat, chat_error = require("louiselm.ui.chat").new(sessions, {
      agents = names,
      decisions = decisions,
      skill_paths = configured and configured.skills and configured.skills.paths or nil,
      instructions_file = configured and configured.context and configured.context.instructions_file or nil,
      workflow = workflow,
      attention = Config.enabled(configured, "attention"),
      attention_paste = attention_paste,
    })
    if new_chat == nil then
      local disposed, dispose_error = sessions:dispose()
      report_error(chat_error)
      if not disposed then
        report_error(dispose_error)
      end
      return nil
    end
    for name, definition in pairs(definitions) do
      -- Neovim's executable() cannot see an Agent's private PATH.
      if not (definition.env and definition.env.PATH) then
        new_chat.agent_commands[name] = definition.command
      end
    end
    chat = new_chat
    -- The command registration owns the one interactive UI and its global option.
    -- Headless APIs and independently constructed Chat objects leave options alone.
    restore_mousemove = nvim.o.mousemoveevent
    nvim.o.mousemoveevent = true
    mousemove_observer = nvim.api.nvim_create_autocmd("OptionSet", {
      pattern = "mousemoveevent",
      callback = function()
        restore_mousemove = nil -- A later user change supersedes our saved value.
      end,
    })
    return chat
  end

  control_request = function(request, hooks)
    if request.action == "discover" then
      return SessionControl.discover(chat and chat.api, configured and configured.agents or {}, request)
    end
    local rows = request.requests
    for _, row in ipairs(rows or { request }) do
      local owner = control ~= nil and control:knows(row.id) and control or retired_control(row.id)
      if owner then
        if rows then
          return owner:assign(rows)
        end
        return owner:request(request)
      end
    end
    local first = rows and rows[1] or request
    if first.coordination and not (configured and configured.agents and configured.agents[first.agent]) then
      return nil, "unknown configured Agent"
    end
    if control == nil then
      if not rows and request.action ~= "start" and request.action ~= "resume" then
        return nil, SessionControl.NOT_RECEIVED
      end
      if configured == nil or type(configured.agents) ~= "table" or next(configured.agents) == nil then
        return nil, "no configured Agent; call louiselm.setup with agents first"
      end
      local current = ensure_chat()
      if current == nil then
        return nil, "could not initialize the configured Session owner"
      end
      control = SessionControl.new(
        current.api,
        function(session)
          local attached, err = current:attach(session, { background = true })
          if not attached then
            return nil, err
          end
          local id = session:inspect().id
          local buffer, buffer_error = current:buffer(id)
          return buffer, buffer_error, function()
            current:discard_empty_background(id)
          end
        end,
        current.skill_paths,
        function(acp_session_id)
          if not current.disposed and current.attention ~= nil then
            current.attention:session_resumed(acp_session_id)
          end
        end,
        configured.agents,
        function(snapshot)
          local view = current.views[snapshot.session_id]
          if view and snapshot.sources then
            local choices = { "Launch " .. snapshot.task_phase }
            local trial = snapshot.comparison
            if trial then
              choices[#choices + 1] = "Comparison "
                .. trial.arm
                .. (trial.retry_of and " rescue" or "")
                .. " • check "
                .. trial.check
            end
            local keys = nvim.tbl_keys(snapshot.sources)
            table.sort(keys)
            for _, key in ipairs(keys) do
              choices[#choices + 1] = nvim.json.encode(key)
                .. "="
                .. nvim.json.encode(snapshot.options[key])
                .. " ("
                .. snapshot.sources[key]
                .. ")"
            end
            view.renderer:append({ table.concat(choices, "  ") })
          end
        end
      )
    end
    if rows then
      return control:assign(rows)
    end
    return control:request(request, hooks)
  end

  local reminder
  if configured and configured.monthly_usage then
    reminder = require("louiselm.ui.monthly_usage").new(configured.monthly_usage, control_request)
    reminder.start()
  end
  nvim.api.nvim_create_user_command("LouiselmReport", function()
    if reminder then
      reminder.choose()
    else
      nvim.api.nvim_echo({ { "Monthly usage reports are off. Set monthly_usage to a configured Agent." } }, true, {})
    end
  end, { desc = "Answer this month's usage report offer", force = true })

  local exit_group = nvim.api.nvim_create_augroup("louiselm.exit", { clear = true })
  nvim.api.nvim_create_autocmd("ExitPre", {
    group = exit_group,
    callback = function()
      local sessions, blocked = exit_snapshot(chat)
      if #blocked == 0 then
        return
      end
      nvim.notify(
        string.format(
          "louiselm: %d live Session%s (%s). :qa to exit anyway.",
          #sessions,
          #sessions == 1 and "" or "s",
          table.concat(blocked, "; ")
        ),
        nvim.log.levels.WARN
      )
      -- ExitPre has no cancellation API in Neovim. Make the pending :q close
      -- a temporary duplicate window instead, leaving the chat window alive.
      nvim.api.nvim_open_win(nvim.api.nvim_get_current_buf(), true, { split = "below" })
    end,
    desc = "Protect live louiselm Sessions from accidental abandonment",
  })

  nvim.api.nvim_create_autocmd("VimLeavePre", {
    group = exit_group,
    callback = function()
      dispose_phone()
      local verdicts = session_module().exit_verdict()
      local sessions = exit_snapshot(chat)
      if #sessions > 0 then
        Abandonment.write(abandonment_path(), sessions)
      end
      local attention = chat and chat.attention or nil
      if attention ~= nil then
        attention:begin_exit()
      end
      local stopped, stop_error = session_module().abandon_all()
      if attention ~= nil then
        local recorded, record_error = attention:end_exit(verdicts, stopped)
        if not recorded then
          nvim.notify(
            "louiselm: Session stop evidence unavailable: " .. (record_error or stop_error or "unknown error"),
            nvim.log.levels.WARN
          )
        end
      elseif not stopped then
        nvim.notify(
          "louiselm: Session stop evidence unavailable: " .. (stop_error or "unknown error"),
          nvim.log.levels.WARN
        )
      end
    end,
    desc = "Stop live louiselm Sessions and record restart guidance",
  })

  ---@return louiselm.ui.Chat? value
  local function open_chat()
    if chat ~= nil then
      check_agent_staleness(require_configured_agents() or {})
    end
    local current = ensure_chat()
    if current == nil then
      return nil
    end
    local buffer = current:buffer()
    if buffer ~= nil then
      nvim.api.nvim_set_current_buf(buffer)
      return current
    end
    if #current.view_order > 0 then
      local _, switch_error = current:switch(current.view_order[1])
      report_error(switch_error)
      return current
    end
    local _, session_error = current:new_session()
    report_error(session_error)
    return current
  end

  local function inspect_bead()
    if not Config.enabled(configured, "beads") then
      report_error("Beads is disabled; set beads.enabled = true and run :checkhealth louiselm")
      return
    end
    local buffer = chat and chat:buffer() or nil
    if chat == nil or buffer == nil or nvim.api.nvim_get_current_buf() ~= buffer then
      report_error("put the cursor on the task ID in the current Chat")
      return
    end
    local view = chat.current_id and chat.views[chat.current_id]
    local state = view and view.session:inspect()
    local _, inspect_error = Beads.inspect(buffer, {
      cwd = state and state.working_dir or nil,
      is_active = function()
        return chat ~= nil and chat:buffer() == buffer
      end,
      on_error = report_error,
      sibling_roots = configured and configured.beads and configured.beads.sibling_roots or nil,
    })
    report_error(inspect_error)
  end

  local function inspect_provenance()
    local buffer = nvim.api.nvim_get_current_buf()
    local _, inspect_error = Provenance.inspect(buffer, {
      definitions = configured and configured.agents or {},
      beads = Config.enabled(configured, "beads"),
      on_error = report_error,
    })
    report_error(inspect_error)
  end

  nvim.api.nvim_create_user_command("LouiselmChat", function()
    open_chat()
  end, { desc = "Open the louiselm chat buffer", force = true })

  nvim.api.nvim_create_user_command("LouiselmBugReport", function()
    local view = chat and chat.current_id and chat.views[chat.current_id]
    local action
    if
      view
      and not view.closing
      and view.renderer.buffer == nvim.api.nvim_get_current_buf()
      and view.renderer.failed_send_tick == nvim.api.nvim_buf_get_changedtick(0)
      and view.session:inspect().status ~= "disposed"
    then
      action = "Send message"
    end
    if dispose_report then
      dispose_report()
    end
    dispose_report = BugReport.open(action, nil, open_form)
  end, {
    desc = "Prepare a local Markdown bug report with or without a chat. Press i to type, Esc then Enter to review, Esc to edit or q in Normal mode to cancel.",
    force = true,
  })

  local function open_review(present, id)
    if decisions:is_active() then
      report_error("answer the open decision first")
      return
    end
    if not control then
      report_error("no pending assignment or proposal")
      return
    end
    if review_prompt then
      review_prompt:dispose()
    end
    local err
    review_prompt, err = present(control, id, report_error)
    report_error(err)
  end

  local coordination = require("louiselm.ui.coordination")
  nvim.api.nvim_create_user_command("LouiselmReviewFollowup", function(options)
    open_review(coordination.present, options.args)
  end, { nargs = 1, desc = "Review one pending coordinator instruction by proposal ID", force = true })

  nvim.api.nvim_create_user_command("LouiselmCoordinate", function(options)
    if not control then
      report_error("unknown launch")
      return
    end
    local _, err = coordination.command(control, options.fargs)
    report_error(err)
  end, { nargs = "+", desc = "Appoint, transfer, rescope, revoke or hand back a delegated Session", force = true })

  nvim.api.nvim_create_user_command("LouiselmReviewAssignments", function(options)
    open_review(coordination.present_assignment, options.args ~= "" and options.args or nil)
  end, { nargs = "?", desc = "Review the oldest pending worker assignment or a named operation", force = true })

  nvim.api.nvim_create_user_command("LouiselmApproveComparison", function(options)
    decide_comparison("approve", options.args)
  end, { nargs = 1, complete = "file", desc = "Approve one selected comparison report", force = true })

  nvim.api.nvim_create_user_command("LouiselmRejectComparison", function(options)
    decide_comparison("reject", options.args)
  end, { nargs = 1, complete = "file", desc = "Reject one selected comparison report", force = true })

  nvim.api.nvim_create_user_command("LouiselmTutor", open_tutor, {
    desc = "Open the LouiseLM onboarding Tutor",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmUsage", function()
    if usage ~= nil then
      usage:dispose()
    end
    local err
    local view = chat and chat.current_id and chat.views[chat.current_id]
    local session = view and view.renderer.buffer == nvim.api.nvim_get_current_buf() and view.session or nil
    usage, err = require("louiselm.ui.usage").open({ session = session })
    report_error(err and err.message)
  end, { desc = "Explore recorded usage: UTC ranges, joint filters, groups and turn details", force = true })

  nvim.api.nvim_create_user_command("LouiselmAttention", function()
    if not Config.enabled(configured, "attention") then
      report_error("Attention is disabled; set attention.enabled = true")
      return
    end
    if attention_view ~= nil then
      attention_view:dispose()
    end
    local err
    attention_view, err = require("louiselm.ui.attention_view").open(nil, {
      agent_names = sorted_agent_names(configured and configured.agents or {}),
    })
    report_error(err)
  end, { desc = "Inspect durable Attention and recorded turn results", force = true })

  nvim.api.nvim_create_user_command("LouiselmInspectBead", inspect_bead, {
    desc = "Inspect the task ID under the cursor in the current Chat",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmInspectProvenance", inspect_provenance, {
    desc = "Inspect commit, issue, or Session Provenance under the cursor",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmProvenanceDecisions", function()
    local _, decisions_error =
      Provenance.show_decisions({ beads = Config.enabled(configured, "beads"), on_error = report_error })
    report_error(decisions_error)
  end, { desc = "Show the Provenance Decision index", force = true })

  nvim.api.nvim_create_user_command("LouiselmSessionNew", function(arguments)
    if arguments.args ~= "" and arguments.args ~= "temporary" then
      report_error("use :LouiselmSessionNew [temporary]")
      return
    end
    if chat ~= nil then
      check_agent_staleness(require_configured_agents() or {})
    end
    local current = ensure_chat()
    if current == nil then
      return
    end
    local _, session_error = current:new_session(nil, { temporary = arguments.args == "temporary" })
    report_error(session_error)
  end, {
    nargs = "?",
    complete = function()
      return { "temporary" }
    end,
    desc = "Create a Session, optionally temporary without Codex history or Resume",
    force = true,
  })

  nvim.api.nvim_create_user_command(
    "LouiselmResume",
    function(arguments)
      local current = ensure_chat()
      if current == nil then
        return
      end
      local _, resume_error = current:resume_session(arguments.bang)
      report_error(resume_error)
    end,
    { bang = true, desc = "Recover the stopped Session or select a prior one; ! lists all workspaces", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmRecall", function()
    if dispose_recall then
      dispose_recall()
    end
    dispose_recall = require("louiselm.ui.recall").open(function(hit, fallback)
      local current = ensure_chat()
      if not current then
        return fallback("No configured Agent available for recovery.")
      end
      current:recover_hit(hit, fallback)
    end)
  end, { desc = "Search Recall transcripts", force = true })

  nvim.api.nvim_create_user_command(
    "LouiselmSessionSwitch",
    chat_command("switch_session"),
    { desc = "Switch between louiselm sessions", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmSessionOverview", function()
    local current = ensure_chat()
    if current == nil then
      report_error("could not open chat")
      return
    end
    local _, overview_error = current:session_overview()
    report_error(overview_error)
  end, {
    desc = "Open the current Session's file overview; closes when another Session gains focus",
    force = true,
  })

  nvim.api.nvim_create_user_command(
    "LouiselmHandOff",
    chat_command("hand_off"),
    { desc = "Hand the current session's reviewed transcript off to another agent", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmSessionRename", function()
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    nvim.ui.input({ prompt = "louiselm session name: " }, function(name)
      if name == nil then
        return
      end
      local _, rename_error = chat:rename_session(name)
      report_error(rename_error)
    end)
  end, { desc = "Rename the current louiselm session", force = true })

  nvim.api.nvim_create_user_command("LouiselmSessionId", function()
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    local session_id, session_error = chat:session_id()
    if session_id == nil then
      report_error(session_error)
      return
    end
    local ok, copied = pcall(function()
      return nvim.fn.has("clipboard") == 1 and nvim.fn.setreg("+", session_id, "v") == 0
    end)
    local message = ok and copied and "copied session id " or "copy session id manually: "
    nvim.notify("louiselm: " .. message .. session_id, nvim.log.levels.INFO)
  end, { desc = "Copy the current agent-scoped ACP session id or show it for manual copying", force = true })

  nvim.api.nvim_create_user_command("LouiselmForensics", function(arguments)
    local function report_path(path, error_message)
      if error_message ~= nil then
        report_error(error_message)
      elseif path ~= nil then
        nvim.notify("louiselm: Forensics record written to " .. path, nvim.log.levels.INFO)
      end
    end
    -- An explicit subject diagnoses any live Session, including one whose own
    -- chat is the thing that is broken. Only the bare form needs a chat, and
    -- only because that is what supplies the diagnosing Session and the queue.
    if #arguments.fargs > 0 then
      if #arguments.fargs ~= 2 and #arguments.fargs ~= 3 then
        report_error(
          "use :LouiselmForensics AGENT ACP_SESSION_ID [acp_log:/PATH|agent_transcript:/PATH], or no argument for the current Session"
        )
        return
      end
      local options
      if arguments.fargs[3] ~= nil then
        local kind, path = arguments.fargs[3]:match("^([^:]+):(.+)$")
        if (kind ~= "acp_log" and kind ~= "agent_transcript") or path == nil then
          report_error("Forensics source must be acp_log:/absolute/path or agent_transcript:/absolute/path")
          return
        end
        options = { source = { kind = kind, path = path } }
      end
      local started, forensics_error =
        session_module().collect_forensics(arguments.fargs[1], arguments.fargs[2], options, report_path)
      if not started then
        report_error(forensics_error)
      end
      return
    end
    if chat == nil then
      report_error("no chat session is open; use :LouiselmForensics AGENT ACP_SESSION_ID to diagnose another Session")
      return
    end
    local started, forensics_error = chat:collect_forensics(report_path)
    if not started then
      report_error(forensics_error)
    end
  end, {
    nargs = "*",
    desc = "Collect private Forensics for the current or a named Session",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmForensicsView", function(arguments)
    local path = arguments.args
    if path == "" then
      if chat == nil then
        report_error("no chat session is open")
        return
      end
      local latest, latest_error = chat:latest_forensics_path()
      if latest == nil then
        report_error(latest_error)
        return
      end
      path = latest
    end
    local store, store_error = ForensicsStore.new(nvim.fs.dirname(path))
    if store == nil then
      report_error(store_error)
      return
    end
    if view_cancel then
      view_cancel()
    end
    local cancel, inspection_error
    cancel, inspection_error = store:inspect_current(path, function(inspection)
      if disposed or view_cancel ~= cancel then
        return
      end
      view_cancel = nil
      local rendered_ok, rendered = pcall(ForensicsView.lines, inspection)
      if not rendered_ok then
        report_error("could not render Forensics inspection")
        return
      end
      local buffer = nvim.api.nvim_create_buf(false, true)
      nvim.api.nvim_buf_set_name(buffer, "louiselm://forensics-view")
      nvim.bo[buffer].buftype = "nofile"
      nvim.bo[buffer].bufhidden = "wipe"
      nvim.bo[buffer].swapfile = false
      nvim.bo[buffer].filetype = "markdown"
      nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, rendered)
      nvim.bo[buffer].modifiable = false
      nvim.api.nvim_set_current_buf(buffer)
    end)
    view_cancel = cancel
    report_error(inspection_error)
  end, { nargs = "?", desc = "View a Forensics record", complete = "file", force = true })

  nvim.api.nvim_create_user_command("LouiselmForensicsExport", function(arguments)
    if #arguments.fargs < 3 then
      report_error("use :LouiselmForensicsExport RECORD OUTPUT observation:FIELD or source:INDEX:FIRST:LAST ...")
      return
    end
    if export_cancel then
      report_error("an Evidence export is already running")
      return
    end
    local selections = {}
    for index = 3, #arguments.fargs do
      selections[#selections + 1] = arguments.fargs[index]
    end
    local cancel, export_error = EvidenceExport.write(
      arguments.fargs[1],
      arguments.fargs[2],
      selections,
      function(path, err)
        export_cancel = nil
        if disposed then
          return
        end
        if path then
          nvim.notify(
            "louiselm: Evidence export written to " .. path .. "; inspect item states for omitted evidence",
            nvim.log.levels.INFO
          )
        end
        report_error(err)
      end
    )
    export_cancel = cancel
    report_error(export_error)
  end, { nargs = "+", desc = "Export selected redacted Forensics evidence to a new file", force = true })

  nvim.api.nvim_create_user_command("LouiselmToMarkdown", function(arguments)
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    local session_id = arguments.args ~= "" and arguments.args or nil
    -- Validate an explicitly typed session id up front: prompting first and
    -- failing afterwards makes the user enter a destination path for an
    -- export that cannot happen (louiselm-euj). With no argument there is
    -- nothing to check here -- Chat:to_markdown resolves the current session.
    if session_id ~= nil then
      local attached, attach_error = chat:is_attached(session_id)
      if not attached then
        report_error(attach_error)
        return
      end
    end
    nvim.ui.input({ prompt = "louiselm markdown path (blank for default): " }, function(path)
      if path == nil then
        return
      end
      if markdown_cancel then
        markdown_cancel()
      end
      local cancel, write_error = chat:to_markdown(session_id, path ~= "" and path or nil, function(written_path, err)
        markdown_cancel = nil
        if disposed then
          return
        end
        if written_path then
          nvim.notify("louiselm: exported transcript to " .. written_path, nvim.log.levels.INFO)
        end
        report_error(err)
      end)
      markdown_cancel = cancel
      report_error(write_error)
    end)
  end, {
    nargs = "?",
    desc = "Export Markdown for the current or named Session with sent context and proposed plans. Keep is the default for existing files.",
    force = true,
  })

  nvim.api.nvim_create_user_command(
    "LouiselmInspectTool",
    chat_command("inspect_tool"),
    { desc = "Inspect the raw payload under the cursor", force = true }
  )

  nvim.api.nvim_create_user_command(
    "LouiselmMcp",
    chat_command("inspect_mcp"),
    { desc = "Inspect the current Session's MCP configuration", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmSessionClose", function(arguments)
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    local _, close_error = chat:close_session(#arguments.fargs > 0 and arguments.fargs or nil)
    report_error(close_error)
  end, {
    nargs = "*",
    complete = function(prefix)
      local ids = {}
      for _, id in ipairs(chat and chat.view_order or {}) do
        if id:sub(1, #prefix) == prefix then
          ids[#ids + 1] = id
        end
      end
      return ids
    end,
    desc = "Close the current Session, or confirm closing the supplied Session IDs",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmCancel", function()
    local buffer = nvim.api.nvim_get_current_buf()
    local active = decisions:active_session()
    if inline ~= nil and inline.running and buffer == inline.buffer then
      local _, err = inline:cancel()
      report_error(err)
    elseif chat ~= nil and buffer == chat:buffer() then
      local _, err = chat:cancel()
      report_error(err)
    elseif inline ~= nil and inline.running and active == inline.session then
      local _, err = inline:cancel()
      report_error(err)
    elseif active ~= nil then
      local _, err = active:cancel()
      report_error(err)
    else
      chat_command("cancel")()
    end
  end, { desc = "Cancel the current louiselm turn", force = true })

  nvim.api.nvim_create_user_command(
    "LouiselmSessionOptions",
    chat_command("session_options"),
    { desc = "Inspect Session options or turn Reader off while busy", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmLimits", function(arguments)
    local current = ensure_chat()
    if current == nil then
      return
    end
    local agent_name = arguments.args ~= "" and arguments.args or nil
    local _, limits_error = current:show_limits(agent_name)
    report_error(limits_error)
  end, {
    nargs = "?",
    complete = function()
      local definitions = configured and configured.agents
      return type(definitions) == "table" and sorted_agent_names(definitions) or {}
    end,
    desc = "Inspect account limits for the active or named louiselm Agent",
    force = true,
  })

  nvim.api.nvim_create_user_command("LouiselmPermissions", function()
    local current = ensure_chat()
    if current == nil then
      return
    end
    local _, permissions_error = current:manage_permissions()
    report_error(permissions_error)
  end, { desc = "Inspect and revoke remembered louiselm permissions", force = true })

  nvim.api.nvim_create_user_command(
    "LouiselmQueue",
    chat_command("manage_queue"),
    { desc = "Inspect and manage the Session queue", force = true }
  )

  nvim.api.nvim_create_user_command(
    "LouiselmStopAndSend",
    chat_command("stop_and_send"),
    { desc = "Stop the active turn and send the current draft after acknowledgement", force = true }
  )

  nvim.api.nvim_create_user_command(
    "LouiselmPickSkill",
    chat_command("pick_skill"),
    { desc = "Pick a louiselm skill to invoke", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmPickFile", function(arguments)
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    local root = arguments.args ~= "" and arguments.args or nil
    local _, pick_error = chat:pick_file(root)
    report_error(pick_error)
  end, { nargs = "?", desc = "Pick a file path for Chat or cancel the current search", force = true })

  nvim.api.nvim_create_user_command(
    "LouiselmMentionBuffer",
    chat_command("mention_buffer"),
    { desc = "Queue the current buffer path or Chat source path", force = true }
  )

  -- Visual ':' supplies line addresses. Keep its character columns and refuse
  -- an unrelated Ex range instead of applying stale marks to another target.
  local function valid_visual_range(args)
    if args.range == 0 or (args.line1 == nvim.fn.line("'<") and args.line2 == nvim.fn.line("'>")) then
      return true
    end
    report_error("range does not match the visual selection")
    return false
  end

  nvim.api.nvim_create_user_command("LouiselmSendSelection", function(args)
    if chat == nil then
      report_error("no chat session is open")
      return
    end
    if valid_visual_range(args) then
      local _, err = chat:send_selection(args.range > 0 and 0 or nil)
      report_error(err)
    end
  end, { desc = "Queue the visual selection as louiselm context", range = true, force = true })

  nvim.api.nvim_create_user_command(
    "LouiselmDiagnostics",
    chat_command("mention_diagnostics"),
    { desc = "Queue diagnostics from the current buffer or Chat source", force = true }
  )

  nvim.api.nvim_create_user_command("LouiselmJsonl", function()
    jsonl = jsonl or require("louiselm.ui.jsonl").new()
    local _, err = jsonl:toggle(nvim.api.nvim_get_current_buf())
    report_error(err)
  end, { desc = "Toggle compact JSONL display; cursor record stays raw", force = true })

  nvim.api.nvim_create_user_command("LouiselmInline", function(args)
    if not valid_visual_range(args) then
      return
    end
    if inline == nil then
      local definitions = require_configured_agents()
      if definitions == nil then
        return
      end
      local names = sorted_agent_names(definitions)
      local default_policy, policy_error = configured_skill_policy(configured or {})
      if default_policy == nil then
        report_error(policy_error or "invalid skills policy")
        return
      end
      local sessions, session_errors = session_module().new(definitions, default_policy, {
        mcp = configured and configured.mcp,
      })
      if sessions == nil then
        report_error("invalid agent configuration (" .. #session_errors .. " errors)")
        return
      end
      inline = assert(require("louiselm.ui.inline").new(sessions, {
        agents = names,
        decisions = decisions,
      }))
    end
    if decisions:is_active() then
      report_error("a louiselm permission decision is open; answer it first")
      return
    end
    local send, err = inline:prepare()
    if not send then
      report_error(err)
      return
    end
    nvim.ui.input({ prompt = "louiselm inline: " }, function(prompt)
      if disposed or inline == nil then
        return
      end
      local _, inline_error = send(prompt)
      report_error(inline_error)
    end)
  end, { desc = "Replace the current selection with louiselm output", range = true, force = true })
  dispose_registered = function()
    if reminder then
      reminder.dispose()
    end
    if dispose_recall then
      dispose_recall()
    end
    if dispose_report then
      dispose_report()
    end
    disposed = true
    local function dispose_api(api)
      local reported = false
      local function finished(ok, err)
        if not ok and not reported then
          reported = true
          nvim.notify("louiselm: " .. (err or "Session Disposal could not be confirmed"), nvim.log.levels.ERROR)
        end
      end
      local started, err = api:dispose(finished)
      if not started then
        finished(false, err)
      end
    end
    if review_prompt then
      review_prompt:dispose()
    end
    control_request = nil
    phone_subject = nil
    dispose_phone()
    if control ~= nil then
      control:dispose()
      retired_controls[#retired_controls + 1] = control
    end
    if jsonl ~= nil then
      jsonl:dispose()
    end
    if attention_view ~= nil then
      attention_view:dispose()
    end
    if usage ~= nil then
      usage:dispose()
    end
    if mousemove_observer ~= nil then
      nvim.api.nvim_del_autocmd(mousemove_observer)
    end
    if restore_mousemove ~= nil then
      nvim.o.mousemoveevent = restore_mousemove
    end
    if export_cancel then
      export_cancel()
    end
    if view_cancel then
      view_cancel()
    end
    if markdown_cancel then
      markdown_cancel()
    end
    staleness_generation = staleness_generation + 1
    if chat ~= nil then
      chat:dispose()
      dispose_api(chat.api)
      chat = nil
    end
    if inline ~= nil then
      inline:dispose()
      dispose_api(inline.api)
      inline = nil
    end
    decisions:dispose()
    attention_paste:dispose()
  end
  return true
end

return M
