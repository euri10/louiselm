---Emit unseen Session turn completions to the durable typed Attention store.

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local AttentionClient = require("louiselm.workflow.attention_client")
local AttentionKey = require("louiselm.workflow.attention_key")
local RunClient = require("louiselm.workflow.run_client")
local PrivateFile = require("louiselm.private_file")

---@class louiselm.ui.AttentionOptions
---@field socket_path? string Local Attention socket path.
---@field capability_path? string Operator capability path.
---@field state_root? string State directory shared with Capture.
---@field schedule? fun(delay_ms: integer, callback: fun()) Testable scheduling boundary.
---@field now_ms? fun(): integer Testable epoch clock.
---@field on_error? fun(message: string) Operator-visible transport failure.
---@field paste_dispatcher louiselm.ui.AttentionPaste Required shared owner for paste activity.

---@class louiselm.ui.Attention
---@field socket_path string
---@field capability_path string
---@field state_root string
---@field exiting boolean
---@field schedule fun(delay_ms: integer, callback: fun())
---@field now_ms fun(): integer
---@field on_error fun(message: string)
---@field last_error? string Last reported failure since successful communication.
---@field client louiselm.workflow.AttentionClient?
---@field connecting boolean
---@field queue table[] Pending socket operations.
---@field entries table<string, table> Unresolved Attention entries by typed key.
---@field autocmd_group integer
---@field key_namespace integer Input listener owned by this controller.
---@field paste_dispatcher louiselm.ui.AttentionPaste Shared paste dispatcher.
---@field disposed boolean
---@field turn_done fun(self: louiselm.ui.Attention, state: table, seen: boolean, phone_control?: table)
---@field seen fun(self: louiselm.ui.Attention, session_id: string)
---@field prompt_started fun(self: louiselm.ui.Attention, session_id: string)
---@field permission_required fun(self: louiselm.ui.Attention, state: table, data: table, phone_control?: table)
---@field permission_resolved fun(self: louiselm.ui.Attention, session_id: string, request_id: string|number)
---@field permission_cancelled fun(self: louiselm.ui.Attention, session_id: string, request_ids: table)
---@field session_failed fun(self: louiselm.ui.Attention, state: table, linked_run_id?: string, phone_control?: table)
---@field session_resumed fun(self: louiselm.ui.Attention, session_id: string)
---@field run_parked fun(self: louiselm.ui.Attention, run_id: string)
---@field run_resumed fun(self: louiselm.ui.Attention, run_id: string)
---@field session_disposed fun(self: louiselm.ui.Attention, session_id: string)
---@field begin_exit fun(self: louiselm.ui.Attention)
---@field end_exit fun(self: louiselm.ui.Attention, sessions: table[], stopped: boolean): boolean, string?
---@field activity fun(self: louiselm.ui.Attention)
---@field dispose fun(self: louiselm.ui.Attention): boolean

local M = {}
local Attention = {}
Attention.__index = Attention

local IDLE_DELAY_MS = 30 * 1000
local enqueue

local function session_name(state)
  local name = type(state.name) == "string" and state.name or state.id
  if type(name) ~= "string" then
    return nil
  end
  local parts, bytes = {}, 0
  local has_text = false
  for _, code in ipairs(nvim.fn.str2list(name)) do
    -- Display metadata is single-line, bounded UTF-8, never part of the key.
    local whitespace = code <= 32
      or (code >= 127 and code <= 160)
      or code == 5760
      or (code >= 8192 and code <= 8202)
      or code == 8232
      or code == 8233
      or code == 8239
      or code == 8287
      or code == 12288
    local char = whitespace and " " or nvim.fn.nr2char(code)
    if bytes + #char > 256 then
      while bytes > 253 do
        bytes = bytes - #table.remove(parts)
      end
      parts[#parts + 1] = "…"
      break
    end
    parts[#parts + 1] = char
    bytes = bytes + #char
    has_text = has_text or char ~= " "
  end
  local label = nvim.trim(table.concat(parts))
  return has_text and label or state.id
end

local function valid_uuid(value)
  local compact = type(value) == "string" and value:gsub("-", "") or ""
  return type(value) == "string"
    and #value == 36
    and #compact == 32
    and value:sub(9, 9) == "-"
    and value:sub(14, 14) == "-"
    and value:sub(19, 19) == "-"
    and value:sub(24, 24) == "-"
    and compact:match("^[0-9a-fA-F]+$") ~= nil
end

local function entry_id(key)
  return table.concat({ key.subject_kind, key.subject_id, key.kind, key.source_operation_id }, "\0")
end

local function capture_state_root()
  local root = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  if root == nil or root == "" then
    root = nvim.env.XDG_STATE_HOME
  end
  if root == nil or root == "" then
    root = nvim.fs.joinpath(nvim.fn.expand("~"), ".local", "state")
  end
  return root
end

local uuid_from_seed = AttentionKey.uuid_from_seed

local function operation_id(state)
  return uuid_from_seed("turn:" .. state.turn_id)
end

local function key_for(state)
  return {
    subject_kind = "session",
    subject_id = state.acp_session_id,
    kind = "turn_ready",
    source_operation_id = operation_id(state),
  }
end

local function notify(self, message)
  if not self.disposed and self.last_error ~= message then
    self.last_error = message
    self.on_error(message)
  end
end

local function schedule_eligibility(self, entry)
  if entry.eligibility_queued then
    return
  end
  local generation = (entry.timer_generation or 0) + 1
  entry.timer_generation = generation
  self.schedule(IDLE_DELAY_MS, function()
    if self.disposed or self.entries[entry_id(entry.key)] ~= entry or entry.timer_generation ~= generation then
      return
    end
    entry.eligibility_queued = true
    enqueue(self, {
      send = function(client, callback)
        return client:set_eligible(entry.key, true, callback)
      end,
    })
  end)
end

local function flush(self)
  if self.disposed or self.client == nil or not self.client.ready then
    return
  end
  while #self.queue > 0 do
    local action = table.remove(self.queue, 1)
    local sent, send_error = action.send(self.client, function(_, error_message)
      if self.disposed then
        return
      end
      if error_message ~= nil then
        table.insert(self.queue, 1, action)
        self.client = nil
        self.connecting = false
        notify(self, error_message)
        return
      end
      if action.after ~= nil then
        action.after()
      end
    end)
    if not sent then
      table.insert(self.queue, 1, action)
      self.client = nil
      self.connecting = false
      notify(self, send_error or "Attention socket is not connected")
      return
    end
  end
end

local function ensure_connection(self)
  if self.disposed or self.connecting or (self.client ~= nil and not self.client.disposed) then
    flush(self)
    return
  end
  self.connecting = true
  local started, read_error = RunClient.read_operator_capability(
    self.capability_path,
    function(capability, error_message)
      if self.disposed then
        return
      end
      if error_message ~= nil or capability == nil then
        self.connecting = false
        notify(self, error_message or "could not read operator capability")
        return
      end
      local client, connect_error = AttentionClient.connect(self.socket_path, function()
        self.last_error = nil
        flush(self)
      end, {
        operator_capability = capability,
        on_error = function(message)
          if self.disposed then
            return
          end
          self.client = nil
          self.connecting = false
          notify(self, message)
        end,
      })
      if client == nil then
        self.connecting = false
        notify(self, connect_error or "could not connect to Attention socket")
        return
      end
      self.client = client
    end
  )
  if not started then
    self.connecting = false
    notify(self, read_error or "could not read operator capability")
  end
end

enqueue = function(self, action)
  if self.disposed then
    return
  end
  self.queue[#self.queue + 1] = action
  ensure_connection(self)
end

local function forget_entry(self, entry)
  local id = entry_id(entry.key)
  if self.entries[id] ~= entry then
    return false
  end
  self.entries[id] = nil
  return true
end

local function clear_entry(self, entry)
  if not forget_entry(self, entry) then
    return
  end
  enqueue(self, {
    send = function(client, callback)
      return client:clear(entry.key, callback)
    end,
  })
end

local function enqueue_entry(self, entry)
  local id = entry_id(entry.key)
  if self.entries[id] ~= nil then
    return
  end
  self.entries[id] = entry
  enqueue(self, {
    send = function(client, callback)
      return client:upsert(entry.draft, callback, entry.origin)
    end,
    after = function()
      if self.entries[id] == entry then
        schedule_eligibility(self, entry)
      end
    end,
  })
end

local function clear_entries(self, predicate)
  local entries = {}
  for _, entry in pairs(self.entries) do
    if predicate(entry) then
      entries[#entries + 1] = entry
    end
  end
  for _, entry in ipairs(entries) do
    clear_entry(self, entry)
  end
end

---Create a controller and observe input/focus activity across Neovim.
---@param options? louiselm.ui.AttentionOptions Must include the shared paste dispatcher.
---@return louiselm.ui.Attention? attention
---@return string? error_message Why the required dispatcher could not be registered.
function M.new(options)
  if options ~= nil and type(options) ~= "table" then
    return nil, "Attention options must be a table"
  end
  options = options or {}
  local paste_dispatcher = options.paste_dispatcher
  if
    type(paste_dispatcher) ~= "table"
    or type(paste_dispatcher.subscribe) ~= "function"
    or type(paste_dispatcher.unsubscribe) ~= "function"
  then
    return nil, "Attention requires a shared paste dispatcher"
  end
  local root = options.state_root or capture_state_root()
  local workflow = nvim.fs.joinpath(root, "louiselm", "workflow")
  local attention = setmetatable({
    socket_path = options.socket_path or nvim.fs.joinpath(workflow, "attention.sock"),
    capability_path = options.capability_path or nvim.fs.joinpath(workflow, "operator-capability"),
    state_root = root,
    exiting = false,
    schedule = options.schedule or function(delay_ms, callback)
      nvim.defer_fn(callback, delay_ms)
    end,
    now_ms = options.now_ms or function()
      return os.time() * 1000
    end,
    on_error = options.on_error or function(message)
      nvim.notify("louiselm: " .. message, nvim.log.levels.ERROR)
    end,
    client = nil,
    connecting = false,
    queue = {},
    entries = {},
    paste_dispatcher = paste_dispatcher,
    autocmd_group = 0,
    key_namespace = 0,
    disposed = false,
  }, Attention)
  attention.autocmd_group =
    nvim.api.nvim_create_augroup("louiselm.attention." .. tostring(nvim.uv.hrtime()), { clear = true })
  -- Buffer/cursor changes also come from Agent rendering. Typed/paste input and
  -- focus changes restart the inactivity delay.
  attention.key_namespace = nvim.on_key(function(_, typed)
    if typed ~= "" then
      nvim.schedule(function()
        attention:activity()
      end)
    end
  end)
  nvim.api.nvim_create_autocmd("FocusGained", {
    group = attention.autocmd_group,
    callback = function()
      attention:activity()
    end,
    desc = "Track Neovim activity for LouiseLM Attention",
  })
  local observed, observe_error = paste_dispatcher:subscribe(attention)
  if not observed then
    attention:dispose()
    return nil, observe_error
  end
  return attention
end

-- Only an ordinary editor-owned process shares this kernel's lifetime.
-- A missing boot ID must never prevent the normal Attention upsert.
local function local_origin(state)
  if
    state.broker_session_id ~= nil
    or type(state.agent) ~= "string"
    or type(state.working_dir) ~= "string"
    or state.working_dir:sub(1, 1) ~= "/"
  then
    return nil
  end
  local fd = nvim.uv.fs_open("/proc/sys/kernel/random/boot_id", "r", 0)
  if not fd then
    return nil
  end
  local bytes = nvim.uv.fs_read(fd, 38, 0)
  if not nvim.uv.fs_close(fd) or not bytes or #bytes ~= 37 then
    return nil
  end
  return { agent = state.agent, working_dir = state.working_dir, boot = bytes:sub(1, 36) }
end

---Record a completed, currently unseen ready turn.
---@param self louiselm.ui.Attention
---@param state table Session state.
---@param seen boolean Whether the source Session buffer is currently viewed.
---@param phone_control? table Exact controller and Session incarnation at this event.
function Attention:turn_done(state, seen, phone_control)
  if
    self.disposed
    or state.status ~= "ready"
    or type(state.acp_session_id) ~= "string"
    or state.acp_session_id == ""
  then
    return
  end
  if seen then
    self:seen(state.acp_session_id)
    return
  end
  if type(state.turn_id) ~= "string" or #state.turn_id ~= 32 or not state.turn_id:match("^[0-9a-f]+$") then
    notify(self, "Could not record turn-ready Attention: turn identity is unavailable")
    return
  end
  self:prompt_started(state.acp_session_id)
  local entry = {
    session_id = state.acp_session_id,
    broker_session_id = state.broker_session_id,
    turn_id = state.turn_id,
    origin = local_origin(state),
    key = key_for(state),
    kind = "turn_ready",
    draft = {
      subject_kind = "session",
      subject_id = state.acp_session_id,
      session_name = session_name(state),
      phone_control = phone_control,
      kind = "turn_ready",
      source_operation_id = operation_id(state),
      created_at_ms = self.now_ms(),
      linked_run_id = nil,
      stage = nil,
    },
  }
  enqueue_entry(self, entry)
end

local function clear_session_condition(self, session_id, kind)
  if self.disposed then
    return
  end
  local entries = {}
  for _, entry in pairs(self.entries) do
    if entry.session_id == session_id and entry.kind == kind then
      entries[#entries + 1] = entry
    end
  end
  for _, entry in ipairs(entries) do
    forget_entry(self, entry)
  end
  enqueue(self, {
    send = function(client, callback)
      return client:clear_session_kind(session_id, kind, callback)
    end,
  })
end

---Mark a Session condition seen and clear it durably.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
function Attention:seen(session_id)
  clear_session_condition(self, session_id, "turn_ready")
end

---Clear ready and failure conditions when a new prompt starts.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
function Attention:prompt_started(session_id)
  self:seen(session_id)
  self:session_resumed(session_id)
end

---Clear a terminal failure when a Session is successfully resumed.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
function Attention:session_resumed(session_id)
  clear_session_condition(self, session_id, "session_failed")
end

---Record an explicit ACP permission request.
---@param self louiselm.ui.Attention
---@param state table Session state.
---@param data table Normalized permission request data.
---@param phone_control? table Exact controller and Session incarnation at this event.
function Attention:permission_required(state, data, phone_control)
  if
    self.disposed
    or type(state.acp_session_id) ~= "string"
    or state.acp_session_id == ""
    or type(data.request_id) ~= "string" and type(data.request_id) ~= "number"
  then
    return
  end
  local request_id = tostring(data.request_id)
  local key = {
    subject_kind = "session",
    subject_id = state.acp_session_id,
    kind = "permission_required",
    source_operation_id = uuid_from_seed(
      table.concat({ "permission_required", state.acp_session_id, tostring(state.current_turn), request_id }, ":")
    ),
  }
  enqueue_entry(self, {
    session_id = state.acp_session_id,
    request_id = data.request_id,
    key = key,
    kind = key.kind,
    draft = {
      subject_kind = key.subject_kind,
      subject_id = key.subject_id,
      session_name = session_name(state),
      phone_control = phone_control,
      kind = key.kind,
      source_operation_id = key.source_operation_id,
      created_at_ms = self.now_ms(),
      linked_run_id = nil,
      stage = nil,
    },
  })
end

---Clear one resolved ACP permission request.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
---@param request_id string|number ACP request identifier.
function Attention:permission_resolved(session_id, request_id)
  if self.disposed then
    return
  end
  clear_entries(self, function(entry)
    return entry.kind == "permission_required"
      and entry.session_id == session_id
      and tostring(entry.request_id) == tostring(request_id)
  end)
end

---Clear ACP permission requests cancelled by the Session lifecycle.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
---@param request_ids table ACP request identifiers.
function Attention:permission_cancelled(session_id, request_ids)
  if self.disposed or type(request_ids) ~= "table" then
    return
  end
  local cancelled = {}
  for _, request_id in ipairs(request_ids) do
    cancelled[tostring(request_id)] = true
  end
  clear_entries(self, function(entry)
    return entry.kind == "permission_required"
      and entry.session_id == session_id
      and cancelled[tostring(entry.request_id)] == true
  end)
end

---Record a terminal Session failure with an optional linked workflow Run.
---@param self louiselm.ui.Attention
---@param state table Session state.
---@param linked_run_id? string Durable workflow Run UUID.
---@param phone_control? table Exact controller and Session incarnation at this event.
function Attention:session_failed(state, linked_run_id, phone_control)
  if self.disposed or type(state.acp_session_id) ~= "string" or state.acp_session_id == "" then
    return
  end
  local key = {
    subject_kind = "session",
    subject_id = state.acp_session_id,
    kind = "session_failed",
    source_operation_id = uuid_from_seed(
      table.concat({ "session_failed", state.acp_session_id, tostring(state.current_turn) }, ":")
    ),
  }
  enqueue_entry(self, {
    session_id = state.acp_session_id,
    key = key,
    kind = key.kind,
    draft = {
      subject_kind = key.subject_kind,
      subject_id = key.subject_id,
      kind = key.kind,
      source_operation_id = key.source_operation_id,
      created_at_ms = self.now_ms(),
      linked_run_id = valid_uuid(linked_run_id) and linked_run_id or nil,
      stage = nil,
      session_name = session_name(state),
      phone_control = phone_control,
    },
  })
end

---Record an authoritative durable workflow Run Park.
---@param self louiselm.ui.Attention
---@param run_id string Durable Run UUID.
function Attention:run_parked(run_id)
  if self.disposed or not valid_uuid(run_id) then
    return
  end
  local key = {
    subject_kind = "run",
    subject_id = run_id,
    kind = "run_parked",
    source_operation_id = uuid_from_seed("run_parked:" .. run_id),
  }
  enqueue_entry(self, {
    key = key,
    kind = key.kind,
    draft = {
      subject_kind = key.subject_kind,
      subject_id = key.subject_id,
      kind = key.kind,
      source_operation_id = key.source_operation_id,
      created_at_ms = self.now_ms(),
      linked_run_id = nil,
      stage = nil,
    },
  })
end

---Clear an authoritative durable workflow Run Park.
---@param self louiselm.ui.Attention
---@param run_id string Durable Run UUID.
function Attention:run_resumed(run_id)
  if self.disposed then
    return
  end
  clear_entries(self, function(entry)
    return entry.kind == "run_parked" and entry.key.subject_id == run_id
  end)
end

---Clear turn-ready, failure and permission conditions when a Session ends.
---@param self louiselm.ui.Attention
---@param session_id string Agent-side Session identifier.
function Attention:session_disposed(session_id)
  if self.disposed then
    return
  end
  if not self.exiting then
    self:seen(session_id)
  end
  clear_entries(self, function(entry)
    return entry.session_id == session_id and (entry.kind == "session_failed" or entry.kind == "permission_required")
  end)
end

---Retain unread turns while the editor abandons its Sessions.
---@param self louiselm.ui.Attention
function Attention:begin_exit()
  self.exiting = true
end

local function sync_directory(path)
  local fd, open_error = nvim.uv.fs_open(path, "r", 0)
  if fd == nil then
    return false, "could not open Session stop directory: " .. tostring(open_error)
  end
  local synced, sync_error = nvim.uv.fs_fsync(fd)
  local closed, close_error = nvim.uv.fs_close(fd)
  if not synced or not closed then
    return false, "could not sync Session stop directory: " .. tostring(sync_error or close_error)
  end
  return true
end

---Queue verified exits even when Capture is offline. Only Capture acknowledges
---a handoff by removing it after syncing its permanent copy.
---@param self louiselm.ui.Attention
---@param sessions table[] Exit verdicts captured before abandonment.
---@param stopped boolean Whether abandonment completed without an immediate error.
---@return boolean written
---@return string? error_message
function Attention:end_exit(sessions, stopped)
  if not stopped then
    return false, "Session abandonment did not complete successfully"
  end
  local pending = {}
  for _, verdict in ipairs(sessions) do
    local state = verdict.session:inspect()
    if
      type(state.acp_session_id) == "string"
      and type(state.turn_id) == "string"
      and #state.turn_id == 32
      and state.turn_id:match("^[0-9a-f]+$")
    then
      local key = key_for(state)
      local entry = self.entries[entry_id(key)]
      if
        entry ~= nil
        and entry.kind == "turn_ready"
        and entry.turn_id == state.turn_id
        and entry.broker_session_id == state.broker_session_id
      then
        if state.status ~= "disposed" then
          return false, "Session stop has not completed"
        end
        pending[#pending + 1] = { session = verdict.session, state = state, key = key, entry = entry }
      end
    end
  end
  if #pending == 0 then
    return true
  end
  -- Share one deadline, but a delayed supervisor cannot suppress a peer's
  -- confirmed exit. Recheck ownership after processing callbacks in wait.
  nvim.wait(1000, function()
    for _, item in ipairs(pending) do
      if not item.session:attention_stop_verified() then
        return false
      end
    end
    return true
  end, 10)
  local verified = {}
  for _, item in ipairs(pending) do
    local confirmed, subject = item.session:attention_stop_verified()
    if confirmed and self.entries[entry_id(item.key)] == item.entry then
      item.supervised = subject
      verified[#verified + 1] = item
    end
  end
  if #verified == 0 then
    return false, "Session process exit was not confirmed"
  end
  local plugin = nvim.fs.joinpath(self.state_root, "louiselm")
  local workflow = nvim.fs.joinpath(plugin, "workflow")
  local root = nvim.fs.joinpath(workflow, "attention")
  local created, create_error = pcall(nvim.fn.mkdir, root, "p", 448)
  if not created then
    return false, "could not create Session stop directory: " .. tostring(create_error)
  end
  local directory = nvim.uv.fs_lstat(root)
  if
    not directory
    or directory.type ~= "directory"
    or directory.uid ~= nvim.uv.getuid()
    or directory.mode % 64 ~= 0
  then
    return false, "Session stop directory is not private"
  end
  -- Offline exit may be the first writer of the whole workflow tree.
  for _, parent in ipairs({ workflow, plugin, self.state_root }) do
    local synced, sync_error = sync_directory(parent)
    if not synced then
      return false, sync_error
    end
  end
  for _, item in ipairs(verified) do
    local state, key = item.state, item.key
    -- Disposal seals the installed workspace against operator traversal.
    -- Keep only that exact fixed path. Never substitute the editor's cwd.
    local cwd
    if item.supervised and state.working_dir == "/var/lib/louiselm/sessions/" .. item.supervised .. "/workspace" then
      cwd = state.working_dir
    elseif type(state.working_dir) == "string" then
      cwd = nvim.uv.fs_realpath(state.working_dir)
    end
    if cwd == nil or type(state.agent) ~= "string" or state.agent == "" or #state.agent > 256 then
      return false, "Session stop has no valid project or Agent identity"
    end
    local path = nvim.fs.joinpath(root, key.source_operation_id .. ".pending")
    local record = nvim.json.encode({ version = 1, key = key, agent = state.agent, working_dir = cwd })
    local written, err = PrivateFile.write(nvim.uv, path, record, "Session stop handoff", "create")
    if not written then
      return false, err
    end
    local synced, sync_error = sync_directory(root)
    if not synced then
      return false, sync_error
    end
  end
  if #verified ~= #pending then
    return false, "Session process exit was not confirmed"
  end
  return true
end

---Record operator input/focus and delay unresolved items not yet queued for delivery.
---@param self louiselm.ui.Attention
function Attention:activity()
  if self.disposed then
    return
  end
  ensure_connection(self)
  for _, entry in pairs(self.entries) do
    schedule_eligibility(self, entry)
  end
end

---Dispose timers, the activity observer, transport, and queued operations.
---@param self louiselm.ui.Attention
---@return boolean disposed
function Attention:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  nvim.api.nvim_del_augroup_by_id(self.autocmd_group)
  nvim.on_key(nil, self.key_namespace)
  self.paste_dispatcher:unsubscribe(self)
  self.queue = {}
  self.entries = {}
  if self.client ~= nil then
    self.client:dispose()
  end
  self.client = nil
  return true
end

return M
