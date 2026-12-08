---Present capture-service's durable Attention state and recorded results.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local Client = require("louiselm.workflow.attention_client")
local History = require("louiselm.workflow.attention_history")
local Key = require("louiselm.workflow.attention_key")
local RunClient = require("louiselm.workflow.run_client")
local M = {}
local View = {}
View.__index = View

---@class louiselm.ui.AttentionView
---@field buffer integer Owned scratch buffer.
---@field client? louiselm.workflow.AttentionClient Snapshot subscription.
---@field writer? louiselm.workflow.AttentionClient Temporary local mutation connection.
---@field cancel_history? fun() Pending recorded-result read.
---@field snapshot? table Latest validated snapshot.
---@field mode string Current inbox or results display.
---@field reading boolean Whether a result read is in progress.
---@field socket_path string Local Attention socket.
---@field capability_path string Local operator capability path.
---@field history_root string Local proxy Session-log root.
---@field agent_names string[] Configured Agent names.
---@field result_lines? string[] Displayed results and status.
---@field row_items? table<integer, table> Inbox item at each card row.
---@field mutating? boolean Whether a dismissal is in progress.
---@field epoch integer Invalidates callbacks from earlier result views.
---@field disposed boolean
---@field dispose fun(self: louiselm.ui.AttentionView): boolean

---@class louiselm.ui.AttentionViewOptions
---@field agent_names? string[] Configured Agent names used to match old turn IDs.
---@field history_root? string Absolute proxy Session-log root.
---@field capability_path? string Local operator capability path.

local labels = {
  turn_ready = "Turn ready",
  permission_required = "Permission required",
  run_parked = "Run parked",
  promotion_pending = "Saved result awaits review",
  session_failed = "Session failed",
  skill_approval_pending = "Skill approval pending",
  skill_unverified = "Posture unverified",
  endorsement_withdrawn = "Endorsement withdrawn",
}

local codes = {
  admission_required = true,
  root_trust_failed = true,
  signature_invalid = true,
  witness_missing = true,
  native_supply_uncertain = true,
  runtime_drift = true,
  isolation_failed = true,
  broker_unavailable = true,
  audit_persistence_unavailable = true,
  provider_disclosure_missing = true,
  evidence_missing = true,
  evidence_invalidated = true,
  quarantined = true,
  unknown_failure = true,
}

local function identifier(value)
  return type(value) == "string" and #value > 0 and #value <= 256 and value:find("[%s%c]") == nil
end

local function valid_supply(item)
  local value = item.subject_id
  if type(value) ~= "string" or #value > 10 or value:match("^[1-9]%d*$") == nil then
    return false
  end
  local uid = tonumber(value)
  return uid ~= nil
    and uid <= 4294967295
    and (item.kind == "skill_approval_pending" or item.kind == "endorsement_withdrawn")
    and (item.linked_run_id == nil or item.linked_run_id == nvim.NIL)
    and (item.stage == nil or item.stage == nvim.NIL)
end

local function digest(value)
  return type(value) == "string" and #value == 71 and value:match("^sha256:[0-9a-f]+$") ~= nil
end

local function endorser_label(value)
  if type(value) ~= "string" or #value > 256 then
    return false
  end
  local nonempty = false
  -- Match the trust store's Unicode control and whitespace validation.
  for _, char in ipairs(nvim.fn.str2list(value)) do
    if char < 32 or (char >= 127 and char <= 159) then
      return false
    end
    local whitespace = char == 32
      or char == 160
      or char == 5760
      or (char >= 8192 and char <= 8202)
      or char == 8232
      or char == 8233
      or char == 8239
      or char == 8287
      or char == 12288
    nonempty = nonempty or not whitespace
  end
  return nonempty
end

local function valid_withdrawal(item)
  local value = item.withdrawal
  if item.kind ~= "endorsement_withdrawn" then
    return value == nil or value == nvim.NIL
  end
  if item.subject_kind ~= "supply" or item.code ~= nil or type(value) ~= "table" then
    return false
  end
  for field in pairs(value) do
    if field ~= "package_digest" and field ~= "withdrawal_digest" and field ~= "endorser" and field ~= "urgency" then
      return false
    end
  end
  return digest(value.package_digest)
    and digest(value.withdrawal_digest)
    and endorser_label(value.endorser)
    and (value.urgency == "relied_on" or value.urgency == "subject_only")
end

local function valid_result(item)
  local id = item.result_id
  if item.kind ~= "promotion_pending" then
    return id == nil or id == nvim.NIL
  end
  return item.subject_kind == "run"
    and type(id) == "string"
    and #id >= 1
    and #id <= 128
    and id:match("^[%w_%-]+$") ~= nil
    and (item.stage == nil or item.stage == nvim.NIL)
    and (item.linked_run_id == nil or item.linked_run_id == nvim.NIL)
end

local function write(view, lines)
  if view.disposed or not nvim.api.nvim_buf_is_valid(view.buffer) then
    return
  end
  nvim.bo[view.buffer].modifiable = true
  nvim.api.nvim_buf_set_lines(view.buffer, 0, -1, false, lines)
  nvim.bo[view.buffer].modifiable = false
end

local function render(view, snapshot)
  local lines = { "Attention", "d: dismiss stopped    D: dismiss all stopped    R: recorded results    q: close", "" }
  local row_items = {}
  for _, item in ipairs(snapshot.items) do
    if
      type(item) ~= "table"
      or labels[item.kind] == nil
      or (item.subject_kind ~= "session" and item.subject_kind ~= "run" and item.subject_kind ~= "supply")
      or not identifier(item.subject_id)
      or (item.subject_kind == "supply" and not valid_supply(item))
      or not identifier(item.source_operation_id)
      or (item.code ~= nil and codes[item.code] ~= true)
      or (item.kind == "skill_approval_pending" and item.code ~= "admission_required")
      or (item.kind == "skill_unverified" and (item.code == nil or item.code == "admission_required"))
      or not valid_withdrawal(item)
      or not valid_result(item)
      or (item.stopped ~= nil and type(item.stopped) ~= "boolean")
      or (item.stopped == true and (item.subject_kind ~= "session" or item.kind ~= "turn_ready"))
      or (item.linked_run_id ~= nil and item.linked_run_id ~= nvim.NIL and not identifier(item.linked_run_id))
    then
      write(view, { "Attention unavailable: invalid durable item" })
      return
    end
    local first_line = #lines + 1
    lines[#lines + 1] = labels[item.kind]
      .. (item.stopped and " (stopped)" or "")
      .. (item.code and (" — " .. item.code) or "")
    lines[#lines + 1] = "  " .. item.subject_kind .. ": " .. item.subject_id
    lines[#lines + 1] = "  operation: " .. item.source_operation_id
    if item.kind == "promotion_pending" then
      lines[#lines + 1] = "  saved result: " .. item.result_id
      lines[#lines + 1] = "  Inspect locally; only acceptance or explicit discard resolves this decision."
    end
    if type(item.linked_run_id) == "string" then
      lines[#lines + 1] = "  Run: " .. item.linked_run_id
    end
    if item.kind == "endorsement_withdrawn" then
      lines[#lines + 1] = "  package: " .. item.withdrawal.package_digest
      lines[#lines + 1] = "  withdrawal: " .. item.withdrawal.withdrawal_digest
      lines[#lines + 1] = "  endorser: " .. item.withdrawal.endorser
      lines[#lines + 1] = "  urgency: " .. item.withdrawal.urgency
      lines[#lines + 1] = "  Review the withdrawal; consider quarantine."
    end
    for row = first_line, #lines do
      row_items[row] = item
    end
  end
  if #snapshot.items == 0 then
    lines[#lines + 1] = "No unresolved Attention items."
  end
  if view.snapshot ~= nil and snapshot.generation < view.snapshot.generation then
    return
  end
  view.snapshot = snapshot
  if view.mode == "inbox" then
    view.row_items = row_items
    write(view, lines)
  end
end

local function dismiss_stopped(view, all)
  if view.disposed or view.mode ~= "inbox" or view.mutating or view.snapshot == nil then
    return
  end
  local selected = all and view.snapshot.items or { (view.row_items or {})[nvim.api.nvim_win_get_cursor(0)[1]] }
  local keys = {}
  for _, item in ipairs(selected) do
    if item.stopped == true and item.subject_kind == "session" and item.kind == "turn_ready" then
      keys[#keys + 1] = {
        subject_kind = item.subject_kind,
        subject_id = item.subject_id,
        kind = item.kind,
        source_operation_id = item.source_operation_id,
      }
    end
  end
  if #keys == 0 then
    return
  end
  view.mutating = true
  local epoch, generation = view.epoch, view.snapshot.generation
  local function active()
    return not view.disposed and view.mode == "inbox" and view.epoch == epoch
  end
  local function failed(message)
    if active() then
      view.mutating = false
      nvim.notify("louiselm: " .. message, nvim.log.levels.WARN)
    end
  end
  local started = RunClient.read_operator_capability(view.capability_path, function(capability, err)
    if not active() then
      return
    end
    if capability == nil or err ~= nil then
      failed("could not authorize stopped Session dismissal")
      return
    end
    local writer, connected
    writer = Client.connect(view.socket_path, function(snapshot)
      if not active() then
        if writer ~= nil then
          writer:dispose()
        end
        return
      end
      if connected then
        return
      end
      local connection = writer
      if connection == nil then
        failed("could not connect to Attention")
        return
      end
      connected = true
      if snapshot.generation ~= generation then
        connection:dispose()
        view.writer = nil
        render(view, snapshot)
        failed("Attention changed; review it and try again")
        return
      end
      local next_key = 1
      local function send_chunk()
        local chunk = {}
        for index = next_key, math.min(next_key + 49, #keys) do
          chunk[#chunk + 1] = keys[index]
        end
        local accepted = connection:clear_stopped(generation, chunk, function(updated, mutation_error)
          if not active() then
            connection:dispose()
            return
          end
          if updated == nil or mutation_error ~= nil then
            connection:dispose()
            view.writer = nil
            failed("Attention changed or a Session stop could not be verified; review it and try again")
            return
          end
          generation = updated.generation
          next_key = next_key + #chunk
          render(view, updated)
          if next_key <= #keys then
            send_chunk()
          else
            connection:dispose()
            view.writer = nil
            view.mutating = false
          end
        end)
        if not accepted then
          connection:dispose()
          view.writer = nil
          failed("could not dismiss stopped Sessions")
        end
      end
      send_chunk()
    end, {
      operator_capability = capability,
      on_error = function()
        failed("could not dismiss stopped Sessions")
      end,
    })
    if writer == nil then
      failed("could not connect to Attention")
      return
    end
    view.writer = writer
  end)
  if not started then
    failed("could not authorize stopped Session dismissal")
  end
end

local function result_status(view, message)
  if view.disposed or view.mode ~= "results" or view.result_lines == nil then
    return
  end
  local lines = nvim.list_extend(nvim.deepcopy(view.result_lines), { "", message })
  write(view, lines)
end

local function result_agent(view, item)
  if item.subject_kind ~= "session" or item.kind ~= "turn_ready" then
    return nil
  end
  -- A known-live Session continues to clear through its existing seen path.
  local identity, identity_error = require("louiselm.session").identity(item.subject_id)
  if identity ~= nil or type(identity_error) ~= "string" or not identity_error:match("^no live Session") then
    return nil
  end
  local found
  for _, name in ipairs(view.agent_names) do
    if Key.legacy_turn(name, item.subject_id, 1) == item.source_operation_id then
      if found ~= nil then
        return nil
      end
      found = name
    end
  end
  return found
end

local function active_results(view, epoch)
  return not view.disposed and view.mode == "results" and view.epoch == epoch
end

local function clear_displayed(view, epoch, generation, records)
  if not active_results(view, epoch) or nvim.api.nvim_get_current_buf() ~= view.buffer then
    return
  end
  local started = RunClient.read_operator_capability(view.capability_path, function(capability, err)
    if not active_results(view, epoch) or nvim.api.nvim_get_current_buf() ~= view.buffer then
      return
    end
    if err ~= nil or capability == nil then
      result_status(view, "Results shown, but Attention could not be cleared.")
      return
    end
    local sent = false
    local writer
    writer = Client.connect(view.socket_path, function(snapshot)
      if not active_results(view, epoch) or nvim.api.nvim_get_current_buf() ~= view.buffer then
        if writer ~= nil then
          writer:dispose()
        end
        return
      end
      if sent then
        return
      end
      local connection = writer
      if connection == nil then
        result_status(view, "Results shown, but Attention could not be cleared.")
        return
      end
      if snapshot.generation ~= generation then
        connection:dispose()
        view.writer = nil
        result_status(view, "Attention changed; return to the inbox and try again.")
        return
      end
      sent = true
      local index, changed, keys = 0, 0, {}
      local function close_writer()
        connection:dispose()
        if view.writer == connection then
          view.writer = nil
        end
      end
      local function verify_next()
        if not active_results(view, epoch) or nvim.api.nvim_get_current_buf() ~= view.buffer then
          close_writer()
          return
        end
        index = index + 1
        local record = records[index]
        if record ~= nil then
          local cancel = History.read_session(view.history_root, record.agent, record.item, function(text, _, digest)
            if not active_results(view, epoch) then
              return
            end
            view.cancel_history = nil
            if text == record.text and digest == record.digest then
              keys[#keys + 1] = record.key
            else
              changed = changed + 1
            end
            verify_next()
          end)
          if cancel == nil then
            changed = changed + 1
            verify_next()
          else
            view.cancel_history = cancel
          end
          return
        end
        if #keys == 0 then
          close_writer()
          result_status(view, "A recorded result changed or became unavailable; its item remains.")
          return
        end
        local accepted = connection:clear_seen(generation, keys, function(updated, mutation_error)
          close_writer()
          if not active_results(view, epoch) then
            return
          end
          if mutation_error ~= nil or updated == nil then
            result_status(view, "Attention changed or could not be cleared; return to the inbox and try again.")
            return
          end
          view.snapshot = updated
          result_status(
            view,
            changed > 0 and "A recorded result changed; its item remains. Other displayed results cleared."
              or "Displayed results cleared from Attention. Press i to return to the inbox."
          )
        end)
        if not accepted then
          close_writer()
          result_status(view, "Results shown, but Attention could not be cleared.")
        end
      end
      verify_next()
    end, {
      operator_capability = capability,
      on_error = function()
        if active_results(view, epoch) then
          result_status(view, "Results shown, but Attention could not be cleared.")
        end
      end,
    })
    if writer == nil then
      result_status(view, "Results shown, but Attention could not be cleared.")
      return
    end
    view.writer = writer
  end)
  if not started then
    result_status(view, "Results shown, but Attention could not be cleared.")
  end
end

local function show_recorded_results(view)
  if view.disposed or view.reading or view.snapshot == nil then
    return
  end
  view.epoch = view.epoch + 1
  view.mutating = false
  local epoch = view.epoch
  if view.writer ~= nil then
    view.writer:dispose()
    view.writer = nil
  end
  local generation = view.snapshot.generation
  local candidates = {}
  for _, item in ipairs(view.snapshot.items) do
    local agent = result_agent(view, item)
    if agent ~= nil then
      candidates[#candidates + 1] = { item = item, agent = agent }
      if #candidates == 50 then
        break
      end
    end
  end
  view.mode, view.reading, view.result_lines = "results", true, nil
  write(view, { "Loading recorded results…" })
  local index, lines, records, unavailable = 0, { "Recorded results", "Press i to return to the inbox.", "" }, {}, 0
  local function next_result()
    if not active_results(view, epoch) then
      return
    end
    index = index + 1
    local entry = candidates[index]
    if entry == nil then
      view.reading, view.cancel_history, view.result_lines = false, nil, lines
      if unavailable > 0 then
        lines[#lines + 1] = string.format("%d recorded result(s) unavailable; their items remain.", unavailable)
      end
      if #records == 0 then
        lines[#lines + 1] = "No matching recorded results are available."
        write(view, lines)
        return
      end
      write(view, lines)
      nvim.cmd.redraw()
      nvim.schedule(function()
        clear_displayed(view, epoch, generation, records)
      end)
      return
    end
    local cancel = History.read_session(view.history_root, entry.agent, entry.item, function(text, _, digest)
      if not active_results(view, epoch) then
        return
      end
      view.cancel_history = nil
      if text == nil or digest == nil then
        unavailable = unavailable + 1
      else
        lines[#lines + 1] = entry.agent .. "/" .. entry.item.subject_id
        nvim.list_extend(lines, nvim.split(text, "\n", { plain = true }))
        lines[#lines + 1] = ""
        records[#records + 1] = {
          item = entry.item,
          agent = entry.agent,
          text = text,
          digest = digest,
          key = {
            subject_kind = entry.item.subject_kind,
            subject_id = entry.item.subject_id,
            kind = entry.item.kind,
            source_operation_id = entry.item.source_operation_id,
          },
        }
      end
      next_result()
    end)
    if cancel == nil then
      unavailable = unavailable + 1
      next_result()
      return
    end
    view.cancel_history = cancel
  end
  next_result()
end

---Open a live scratch view; transport errors appear in the buffer.
---@param socket_path? string Override the configured local state socket for tests.
---@param options? louiselm.ui.AttentionViewOptions Agent names and local paths.
---@return louiselm.ui.AttentionView? view
---@return string? error_message Invalid socket options or failed pipe allocation.
function M.open(socket_path, options)
  options = options or {}
  if
    type(options) ~= "table"
    or (options.agent_names ~= nil and (type(options.agent_names) ~= "table" or not nvim.islist(options.agent_names)))
    or (options.history_root ~= nil and type(options.history_root) ~= "string")
    or (options.capability_path ~= nil and type(options.capability_path) ~= "string")
  then
    return nil, "Attention view options are invalid"
  end
  for _, name in ipairs(options.agent_names or {}) do
    if type(name) ~= "string" or name == "" then
      return nil, "Attention view Agent names are invalid"
    end
  end
  local state_root = nvim.env.XDG_STATE_HOME
  if state_root == nil or state_root == "" then
    state_root = nvim.fs.joinpath(nvim.fn.expand("~"), ".local", "state")
  end
  local capture_root = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  if capture_root == nil or capture_root == "" then
    capture_root = state_root
  end
  if socket_path == nil then
    socket_path = nvim.fs.joinpath(capture_root, "louiselm", "workflow", "attention.sock")
  end
  local view = setmetatable({
    buffer = nvim.api.nvim_create_buf(false, true),
    disposed = false,
    mode = "inbox",
    reading = false,
    epoch = 0,
    socket_path = socket_path,
    capability_path = options.capability_path
      or nvim.fs.joinpath(capture_root, "louiselm", "workflow", "operator-capability"),
    history_root = options.history_root or nvim.fs.joinpath(state_root, "acp-llm-adapter", "proxy", "sessions"),
    agent_names = nvim.deepcopy(options.agent_names or {}),
  }, View)
  nvim.bo[view.buffer].bufhidden = "wipe"
  nvim.bo[view.buffer].swapfile = false
  nvim.bo[view.buffer].filetype = "louiselm-attention"
  write(view, { "Connecting to durable Attention…" })
  local client, err = Client.connect(socket_path, function(snapshot)
    render(view, snapshot)
  end, {
    on_error = function()
      write(view, { "Attention unavailable. Reopen :LouiselmAttention to reconnect." })
    end,
  })
  if client == nil then
    view:dispose()
    return nil, err
  end
  view.client = client
  nvim.api.nvim_create_autocmd("BufWipeout", {
    buffer = view.buffer,
    once = true,
    callback = function()
      view.disposed = true
      view.epoch = view.epoch + 1
      if view.cancel_history ~= nil then
        view.cancel_history()
      end
      if view.writer ~= nil then
        view.writer:dispose()
      end
      client:dispose()
    end,
  })
  nvim.keymap.set("n", "q", function()
    view:dispose()
  end, { buffer = view.buffer, silent = true })
  nvim.keymap.set("n", "R", function()
    show_recorded_results(view)
  end, { buffer = view.buffer, silent = true, desc = "View recorded turn results" })
  nvim.keymap.set("n", "d", function()
    dismiss_stopped(view, false)
  end, { buffer = view.buffer, silent = true, desc = "Dismiss selected stopped turn" })
  nvim.keymap.set("n", "D", function()
    dismiss_stopped(view, true)
  end, { buffer = view.buffer, silent = true, desc = "Dismiss all stopped turns" })
  nvim.keymap.set("n", "i", function()
    view.epoch = view.epoch + 1
    view.mutating = false
    if view.cancel_history ~= nil then
      view.cancel_history()
      view.cancel_history = nil
    end
    if view.writer ~= nil then
      view.writer:dispose()
      view.writer = nil
    end
    view.mode, view.reading = "inbox", false
    if view.snapshot ~= nil then
      render(view, view.snapshot)
    end
  end, { buffer = view.buffer, silent = true, desc = "Return to Attention inbox" })
  nvim.cmd("botright split")
  nvim.api.nvim_win_set_buf(0, view.buffer)
  return view
end

---Close the owned view and subscription; queued callbacks become inert.
---@param self louiselm.ui.AttentionView
---@return boolean disposed
function View:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  self.epoch = self.epoch + 1
  if self.cancel_history ~= nil then
    self.cancel_history()
    self.cancel_history = nil
  end
  if self.writer ~= nil then
    self.writer:dispose()
    self.writer = nil
  end
  if self.client ~= nil then
    self.client:dispose()
  end
  if nvim.api.nvim_buf_is_valid(self.buffer) then
    nvim.api.nvim_buf_delete(self.buffer, { force = true })
  end
  return true
end

return M
