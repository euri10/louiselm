---@diagnostic disable-next-line: undefined-global -- Neovim owns filesystem and process effects.
local nvim = vim
local M = {}

---@class louiselm.session.QueueStore
---@field directory string
---@field path string
---@field lstat_sidecar fun(path: string, callback: fun(err: string?, stat: table?)) Asynchronous non-following sidecar lookup.
---@field owner? { pid: integer, boot?: string, namespace?: string }
---@field identity_waiters? fun(owner: { pid: integer, boot?: string, namespace?: string })[]
---@field save fun(self: louiselm.session.QueueStore, id: string, expected: integer, snapshot: table, callback: fun(error_message?: string))
---@field load fun(self: louiselm.session.QueueStore, agent: string, acp_id: string, cwd: string, callback: fun(records: table[]?, error_message?: string))
---@field owner_dead fun(self: louiselm.session.QueueStore, owner: table?, callback: fun(dead: boolean, live?: boolean), queue_id?: string, claimant?: table)
---@field previous_boot fun(self: louiselm.session.QueueStore, boot: unknown): boolean
---@field next_phone_report fun(self: louiselm.session.QueueStore, after: integer, callback: fun(report: table?, error_message?: string))
---@field ack_phone_report fun(self: louiselm.session.QueueStore, id: integer, callback: fun(error_message?: string))
---@field record_phone_report fun(self: louiselm.session.QueueStore, id: string, revision: integer, report: table, callback: fun(error_message?: string))
---@field next_phone_recovery fun(self: louiselm.session.QueueStore, after: string, callback: fun(snapshot: table?, error_message?: string))

local Store = { lstat_sidecar = nvim.uv.fs_lstat }
Store.__index = Store

-- Queues this editor process holds, by store path. A saved owner that is this
-- very process cannot be proven dead by PID; only by no live holder here.
---@type table<table, string>
local holders = setmetatable({}, { __mode = "k" })

---Record that this process holds a queue in a store, until the queue stops.
---@param queue table A queue with `id`, `stopped` and `session`.
---@param path string Store path the queue persists to.
function M.hold(queue, path)
  holders[queue] = path
end

local function held_here(path, queue_id, claimant)
  for queue, held_path in pairs(holders) do
    if
      held_path == path
      and queue ~= claimant
      and queue.id == queue_id
      and not queue.stopped
      and (not queue.recovered or queue.fencing)
    then
      local status = queue.session ~= nil and queue.session.state ~= nil and queue.session.state.status or nil
      -- An errored or disposed Session can no longer dispatch from its queue.
      if status ~= "error" and status ~= "disposed" then
        return true
      end
    end
  end
  return false
end

local function text(value)
  return "CAST(X'"
    .. value:gsub(".", function(byte)
      return string.format("%02x", byte:byte())
    end)
    .. "' AS TEXT)"
end

local function has_code(err, code)
  return type(err) == "string" and err:match("^" .. code .. ":") ~= nil
end

local function mkdir_private(path, callback)
  nvim.uv.fs_mkdir(path, 448, function(err)
    if err == nil or has_code(err, "EEXIST") then
      callback(true)
    elseif has_code(err, "ENOENT") then
      local parent = nvim.fs.dirname(path)
      if parent == nil or parent == path then
        callback(false)
        return
      end
      mkdir_private(parent, function(ok)
        if not ok then
          callback(false)
          return
        end
        nvim.uv.fs_mkdir(path, 448, function(retry_error)
          callback(retry_error == nil or has_code(retry_error, "EEXIST"))
        end)
      end)
    else
      callback(false)
    end
  end)
end

local function private_store(self, create, callback)
  local journal = false
  local function finish(ok)
    nvim.schedule(function()
      callback(ok, journal)
    end)
  end
  local function private_file(stat, links)
    return stat ~= nil
      and stat.type == "file"
      and stat.uid == nvim.uv.getuid()
      and stat.nlink == links
      and stat.mode % 512 == 384
  end
  local suffixes = { "-journal", "-wal", "-shm" }
  local function sidecars(index, rechecked)
    if index > #suffixes then
      finish(true)
      return
    end
    local suffix = suffixes[index]
    self.lstat_sidecar(self.path .. suffix, function(err, stat)
      -- SQLite DELETE can unlink the journal during lstat. Check the name
      -- once more, never authorize the zero-link inode or retry a write.
      if suffix == "-journal" and not rechecked and err == nil and private_file(stat, 0) then
        sidecars(index, true)
      elseif (err == nil and private_file(stat, 1)) or has_code(err, "ENOENT") then
        if suffix == "-journal" then
          journal = err == nil
        end
        sidecars(index + 1)
      else
        finish(false)
      end
    end)
  end
  local function check_file()
    nvim.uv.fs_lstat(self.path, function(err, stat)
      if err ~= nil or not private_file(stat, 1) then
        finish(false)
        return
      end
      sidecars(1)
    end)
  end
  local function check_directory()
    nvim.uv.fs_lstat(self.directory, function(err, stat)
      if err ~= nil or stat.type ~= "directory" or stat.uid ~= nvim.uv.getuid() or stat.mode % 512 ~= 448 then
        finish(false)
        return
      end
      if not create then
        check_file()
        return
      end
      nvim.uv.fs_open(self.path, "wx", 384, function(open_error, fd)
        if fd ~= nil then
          nvim.uv.fs_close(fd, function(close_error)
            if close_error == nil then
              check_file()
            else
              finish(false)
            end
          end)
        elseif has_code(open_error, "EEXIST") then
          check_file()
        else
          finish(false)
        end
      end)
    end)
  end
  if create then
    mkdir_private(self.directory, function(ok)
      if ok then
        check_directory()
      else
        finish(false)
      end
    end)
  else
    check_directory()
  end
end

---Construct a private queue-payload store; construction performs no I/O.
---@param directory string Absolute private directory.
---@return louiselm.session.QueueStore store
function M.new(directory)
  return setmetatable({ directory = directory, path = nvim.fs.joinpath(directory, "queues.sqlite3") }, Store)
end

-- Missing Linux process-identity evidence disables recovery, never admission.
local function process_identity(self, callback)
  if self.owner ~= nil then
    nvim.schedule(function()
      callback(self.owner)
    end)
    return
  end
  if self.identity_waiters ~= nil then
    self.identity_waiters[#self.identity_waiters + 1] = callback
    return
  end
  self.identity_waiters = { callback }
  local owner = { pid = nvim.uv.os_getpid() }
  local function finish()
    nvim.schedule(function()
      self.owner = owner
      local waiters = self.identity_waiters
      self.identity_waiters = nil
      for _, waiter in ipairs(waiters) do
        waiter(owner)
      end
    end)
  end
  nvim.uv.fs_readlink("/proc/self/ns/pid", function(link_error, namespace)
    if link_error ~= nil or type(namespace) ~= "string" or namespace:match("^pid:%[%d+%]$") == nil then
      finish()
      return
    end
    nvim.uv.fs_open("/proc/sys/kernel/random/boot_id", "r", 0, function(open_error, fd)
      if open_error ~= nil or fd == nil then
        finish()
        return
      end
      nvim.uv.fs_read(fd, 128, 0, function(read_error, bytes)
        nvim.uv.fs_close(fd, function(close_error)
          if read_error == nil and close_error == nil and type(bytes) == "string" then
            local boot = bytes:match("^([%da-f%-]+)%s*$")
            if boot ~= nil and #boot == 36 then
              owner.boot, owner.namespace = boot, namespace
            end
          end
          finish()
        end)
      end)
    end)
  end)
end

---Compare a saved boot ID with the identity acquired by owner_dead.
---Missing or malformed evidence never proves a reboot.
---@param boot unknown
---@return boolean
function Store:previous_boot(boot)
  local current = self.owner and self.owner.boot
  return current ~= nil
    and type(boot) == "string"
    and #boot == 36
    and boot:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
    and boot:lower() ~= current
end

---Prove the exact old editor process is absent. A different well-formed boot id
---proves it: no process survives a reboot. Otherwise require the same boot and PID
---namespace. PID reuse and unavailable evidence are conservatively treated as live.
---When the old owner is this process, it is dead for `queue_id` only if no other
---live queue here holds that id (louiselm-ya8jy).
---@param self louiselm.session.QueueStore
---@param old table?
---@param callback fun(dead: boolean, live?: boolean) Missing evidence proves neither.
---@param queue_id? string Saved queue whose ownership is being proven.
---@param claimant? table The queue asking, excluded from live holders.
function Store:owner_dead(old, callback, queue_id, claimant)
  process_identity(self, function(current)
    if type(old) == "table" and self:previous_boot(old.boot) then
      callback(true)
      return
    end
    if
      type(old) ~= "table"
      or type(old.pid) ~= "number"
      or old.pid < 2
      or old.pid % 1 ~= 0
      or current.boot == nil
      or current.namespace == nil
      or old.boot ~= current.boot
      or old.namespace ~= current.namespace
    then
      callback(false)
      return
    end
    if old.pid == current.pid then
      local held = type(queue_id) == "string" and held_here(self.path, queue_id, claimant)
      callback(type(queue_id) == "string" and not held, held)
      return
    end
    local ok, _, code = nvim.uv.kill(old.pid, 0)
    callback(ok == nil and code == "ESRCH", ok ~= nil)
  end)
end

---Commit a complete queue snapshot under its expected revision.
---A failed acknowledgement has unknown outcome and must never trigger replay.
---@param self louiselm.session.QueueStore
---@param id string Immutable queue identity.
---@param expected integer Previous revision; zero creates a new record.
---@param snapshot table Owned immutable snapshot.
---@param callback fun(error_message?: string) Main-loop acknowledgement, once.
function Store:save(id, expected, snapshot, callback)
  process_identity(self, function(owner)
    snapshot = nvim.deepcopy(snapshot)
    snapshot.owner = owner
    local reports = snapshot.phone_reports or {}
    local decision = snapshot.operator_decision
    snapshot.phone_reports = nil
    snapshot.operator_decision = nil
    if
      decision ~= nil
      and (
        type(decision) ~= "table"
        or type(decision.entry_id) ~= "string"
        or type(decision.turn_id) ~= "string"
        or (decision.choice ~= "drop" and decision.choice ~= "resend")
      )
    then
      callback("invalid queue recovery decision")
      return
    end
    local encoded, value = pcall(nvim.json.encode, snapshot)
    if not encoded then
      callback("queue payload cannot be encoded")
      return
    end
    private_store(self, true, function(private)
      if not private then
        callback("queue storage requires an owned private directory and file")
        return
      end
      local sql = {
        ".timeout 1000",
        "PRAGMA journal_mode=DELETE;",
        "PRAGMA synchronous=EXTRA;",
        "PRAGMA trusted_schema=OFF;",
        "BEGIN IMMEDIATE;",
        "CREATE TEMP TABLE queue_guard(ok INTEGER NOT NULL CHECK(ok=1));",
        "INSERT INTO queue_guard SELECT (CAST(sqlite_version() AS INTEGER)>3 OR"
          .. " (CAST(sqlite_version() AS INTEGER)=3 AND CAST(substr(sqlite_version(),3) AS INTEGER)>=38))"
          .. " AND json_valid('{}')"
          .. " AND (SELECT journal_mode='delete' FROM pragma_journal_mode)"
          .. " AND (SELECT synchronous=3 FROM pragma_synchronous)"
          .. " AND (SELECT user_version IN (0,1) FROM pragma_user_version);",
        "CREATE TABLE IF NOT EXISTS queues (id TEXT PRIMARY KEY, agent TEXT NOT NULL, acp_id TEXT NOT NULL, cwd TEXT NOT NULL, revision INTEGER NOT NULL, payload TEXT NOT NULL) STRICT;",
        "CREATE TABLE IF NOT EXISTS phone_outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL) STRICT;",
        "PRAGMA user_version=1;",
      }
      if expected == 0 then
        sql[#sql + 1] = "INSERT INTO queues VALUES("
          .. text(id)
          .. ","
          .. text(snapshot.agent)
          .. ","
          .. text(snapshot.acp_session_id)
          .. ","
          .. text(snapshot.working_dir)
          .. ",1,"
          .. text(value)
          .. ");"
      else
        sql[#sql + 1] = "UPDATE queues SET revision="
          .. (expected + 1)
          .. ",payload="
          .. text(value)
          .. " WHERE id="
          .. text(id)
          .. " AND revision="
          .. expected
          .. ";"
        sql[#sql + 1] = "INSERT INTO queue_guard SELECT changes();"
      end
      for _, report in ipairs(reports) do
        local ok, payload = pcall(nvim.json.encode, report)
        if not ok then
          callback("queue phone evidence cannot be encoded")
          return
        end
        sql[#sql + 1] = "INSERT INTO phone_outbox(payload) VALUES(" .. text(payload) .. ");"
      end
      if decision ~= nil then
        sql[#sql + 1] =
          "CREATE TABLE IF NOT EXISTS queue_decisions (queue_id TEXT NOT NULL, entry_id TEXT NOT NULL, turn_id TEXT NOT NULL, choice TEXT NOT NULL, recorded_at TEXT NOT NULL, PRIMARY KEY(queue_id,entry_id,turn_id)) STRICT;"
        sql[#sql + 1] = "INSERT INTO queue_decisions VALUES("
          .. text(id)
          .. ","
          .. text(decision.entry_id)
          .. ","
          .. text(decision.turn_id)
          .. ","
          .. text(decision.choice)
          .. ",strftime('%Y-%m-%dT%H:%M:%fZ','now'));"
      end
      if #reports > 0 then
        sql[#sql + 1] = "INSERT INTO queue_guard SELECT count(*)<=4096 FROM phone_outbox;"
      end
      sql[#sql + 1] = "COMMIT;"
      local started, process = pcall(
        nvim.system,
        {
          "sqlite3",
          "-batch",
          "-bail",
          "-nofollow",
          "-init",
          "/dev/null",
          self.path,
        },
        { cwd = self.directory, env = {}, text = true, stdin = table.concat(sql, "\n"), timeout = 5000 },
        function(result)
          nvim.schedule(function()
            if result.code == 0 then
              callback()
            else
              callback("queue storage outcome is uncertain; review before retrying")
            end
          end)
        end
      )
      if not started or process == nil then
        callback("queue storage is unavailable")
      end
    end)
  end)
end

---Read the oldest payload-free phone report committed with a queue transition.
---@param after integer Last observed outbox ID, or zero to start a pass.
---@param callback fun(report: table?, error_message?: string)
function Store:next_phone_report(after, callback)
  if type(after) ~= "number" or after < 0 or after % 1 ~= 0 or after > 9007199254740991 then
    nvim.schedule(function()
      callback(nil, "invalid queue phone evidence cursor")
    end)
    return
  end
  nvim.uv.fs_lstat(self.path, function(stat_error)
    if has_code(stat_error, "ENOENT") then
      nvim.schedule(function()
        callback(nil)
      end)
      return
    end
    if stat_error ~= nil then
      nvim.schedule(function()
        callback(nil, "queue phone evidence is unavailable")
      end)
      return
    end
    private_store(self, false, function(private)
      if not private then
        callback(nil, "queue phone evidence is unavailable")
        return
      end
      local sql = [[
.timeout 1000
PRAGMA trusted_schema=OFF;
SELECT id,payload FROM phone_outbox WHERE id>]] .. after .. [[ ORDER BY id LIMIT 1;
]]
      local started, process = pcall(nvim.system, {
        "sqlite3",
        "-readonly",
        "-batch",
        "-bail",
        "-json",
        "-nofollow",
        "-init",
        "/dev/null",
        self.path,
      }, { cwd = self.directory, env = {}, text = true, stdin = sql, timeout = 5000 }, function(result)
        nvim.schedule(function()
          if result.code ~= 0 then
            if type(result.stderr) == "string" and result.stderr:find("no such table: phone_outbox", 1, true) then
              callback(nil)
            else
              callback(nil, "queue phone evidence could not be read")
            end
            return
          end
          local ok, rows = pcall(nvim.json.decode, result.stdout ~= "" and result.stdout or "[]")
          if not ok or type(rows) ~= "table" or not nvim.islist(rows) or #rows > 1 then
            callback(nil, "queue phone evidence is malformed")
            return
          end
          if #rows == 0 then
            callback(nil)
            return
          end
          local row = rows[1]
          local decoded, report = pcall(nvim.json.decode, row.payload)
          if not decoded or type(report) ~= "table" or type(row.id) ~= "number" or row.id < 1 or row.id % 1 ~= 0 then
            callback(nil, "queue phone evidence is malformed")
            return
          end
          report.outbox_id = row.id
          callback(report)
        end)
      end)
      if not started or process == nil then
        callback(nil, "queue phone evidence is unavailable")
      end
    end)
  end)
end

---Acknowledge one report only after the owner journal confirmed it durable.
---@param id integer
---@param callback fun(error_message?: string)
function Store:ack_phone_report(id, callback)
  if type(id) ~= "number" or id < 1 or id % 1 ~= 0 or id > 9007199254740991 then
    nvim.schedule(function()
      callback("invalid queue phone evidence identity")
    end)
    return
  end
  private_store(self, false, function(private)
    if not private then
      callback("queue phone evidence is unavailable")
      return
    end
    local sql = ".timeout 1000\nPRAGMA trusted_schema=OFF;\nPRAGMA synchronous=EXTRA;\nDELETE FROM phone_outbox WHERE id="
      .. id
      .. ";"
    local started, process = pcall(nvim.system, {
      "sqlite3",
      "-batch",
      "-bail",
      "-nofollow",
      "-init",
      "/dev/null",
      self.path,
    }, { cwd = self.directory, env = {}, text = true, stdin = sql, timeout = 5000 }, function(result)
      nvim.schedule(function()
        callback(result.code ~= 0 and "queue phone evidence acknowledgement is uncertain" or nil)
      end)
    end)
    if not started or process == nil then
      callback("queue phone evidence is unavailable")
    end
  end)
end

---Retain uncertainty about a dead owner's active entry without adopting its queue.
---The revision guard prevents a concurrent recovery from being overwritten.
---@param id string
---@param revision integer
---@param report table
---@param callback fun(error_message?: string)
function Store:record_phone_report(id, revision, report, callback)
  if
    type(id) ~= "string"
    or #id ~= 32
    or id:match("^[0-9a-f]+$") == nil
    or type(revision) ~= "number"
    or revision < 1
    or revision % 1 ~= 0
    or revision > 9007199254740991
  then
    nvim.schedule(function()
      callback("invalid queue recovery evidence")
    end)
    return
  end
  local encoded, payload = pcall(nvim.json.encode, report)
  if not encoded then
    nvim.schedule(function()
      callback("queue phone evidence cannot be encoded")
    end)
    return
  end
  private_store(self, false, function(private)
    if not private then
      callback("queue phone evidence is unavailable")
      return
    end
    local sql = {
      ".timeout 1000",
      "PRAGMA trusted_schema=OFF;",
      "PRAGMA synchronous=EXTRA;",
      "BEGIN IMMEDIATE;",
      "CREATE TEMP TABLE queue_guard(ok INTEGER NOT NULL CHECK(ok=1));",
      "INSERT INTO queue_guard SELECT count(*)=1 FROM queues WHERE id="
        .. text(id)
        .. " AND revision="
        .. revision
        .. ";",
      "INSERT INTO phone_outbox(payload) VALUES(" .. text(payload) .. ");",
      "INSERT INTO queue_guard SELECT count(*)<=4096 FROM phone_outbox;",
      "COMMIT;",
    }
    local started, process = pcall(
      nvim.system,
      {
        "sqlite3",
        "-batch",
        "-bail",
        "-nofollow",
        "-init",
        "/dev/null",
        self.path,
      },
      { cwd = self.directory, env = {}, text = true, stdin = table.concat(sql, "\n"), timeout = 5000 },
      function(result)
        nvim.schedule(function()
          callback(result.code ~= 0 and "queue recovery evidence is unavailable" or nil)
        end)
      end
    )
    if not started or process == nil then
      callback("queue recovery evidence is unavailable")
    end
  end)
end

---Read one saved queue for dead-owner evidence recovery, without opening it.
---@param after string Last queue ID, or empty at the start of a pass.
---@param callback fun(snapshot: table?, error_message?: string)
function Store:next_phone_recovery(after, callback)
  if type(after) ~= "string" or (after ~= "" and (#after ~= 32 or after:match("^[0-9a-f]+$") == nil)) then
    nvim.schedule(function()
      callback(nil, "invalid queue recovery cursor")
    end)
    return
  end
  nvim.uv.fs_lstat(self.path, function(stat_error)
    if has_code(stat_error, "ENOENT") then
      nvim.schedule(function()
        callback(nil)
      end)
      return
    end
    if stat_error ~= nil then
      nvim.schedule(function()
        callback(nil, "queue recovery storage is unavailable")
      end)
      return
    end
    private_store(self, false, function(private)
      if not private then
        callback(nil, "queue recovery storage is unavailable")
        return
      end
      local sql = ".timeout 1000\nPRAGMA trusted_schema=OFF;\nSELECT id,revision,payload FROM queues WHERE id>"
        .. text(after)
        .. " AND CASE WHEN json_valid(payload) THEN"
        .. " ((json_extract(payload,'$.state.active.phone_origin.action_identity.action')=3"
        .. " AND json_extract(payload,'$.state.active_status') IN ('admitting','dispatched','uncertain'))"
        .. " OR (json_extract(payload,'$.state.replacement.dispatch_identity.action')=11"
        .. " AND json_extract(payload,'$.state.replacement.status') IN ('admitting','dispatched','uncertain')))"
        .. " AND coalesce(json_extract(payload,'$.state.disposed'),0)<>1 ELSE 0 END"
        .. " ORDER BY id LIMIT 1;"
      local started, process = pcall(nvim.system, {
        "sqlite3",
        "-readonly",
        "-batch",
        "-bail",
        "-json",
        "-nofollow",
        "-init",
        "/dev/null",
        self.path,
      }, { cwd = self.directory, env = {}, text = true, stdin = sql, timeout = 5000 }, function(result)
        nvim.schedule(function()
          if result.code ~= 0 then
            callback(nil, "queue recovery storage could not be read")
            return
          end
          local ok, rows = pcall(nvim.json.decode, result.stdout ~= "" and result.stdout or "[]")
          if not ok or type(rows) ~= "table" or not nvim.islist(rows) or #rows > 1 then
            callback(nil, "queue recovery storage is malformed")
            return
          end
          if #rows == 0 then
            callback(nil)
            return
          end
          local row = rows[1]
          local decoded, snapshot = pcall(nvim.json.decode, row.payload)
          if
            not decoded
            or type(snapshot) ~= "table"
            or type(row.id) ~= "string"
            or #row.id ~= 32
            or row.id:match("^[0-9a-f]+$") == nil
            or snapshot.queue_id ~= row.id
            or type(row.revision) ~= "number"
            or row.revision < 1
            or row.revision % 1 ~= 0
            or type(snapshot.state) ~= "table"
            or snapshot.state.revision ~= row.revision
          then
            callback(nil, "queue recovery storage is malformed")
            return
          end
          callback(snapshot)
        end)
      end)
      if not started or process == nil then
        callback(nil, "queue recovery storage is unavailable")
      end
    end)
  end)
end

---Read saved queues for the exact Agent, ACP identity and working directory.
---The result is asynchronous and never grants execution authority by itself.
---@param self louiselm.session.QueueStore
---@param agent string
---@param acp_id string
---@param cwd string
---@param callback fun(records: table[]?, error_message?: string)
function Store:load(agent, acp_id, cwd, callback)
  nvim.uv.fs_lstat(self.path, function(stat_error)
    if has_code(stat_error, "ENOENT") then
      nvim.schedule(function()
        callback({})
      end)
      return
    end
    if stat_error ~= nil then
      nvim.schedule(function()
        callback(nil, "saved queue storage is unavailable or not private")
      end)
      return
    end
    local function read_saved(decisions, journal)
      local reviewed = "'[]'"
      if decisions then
        -- A reviewed turn stays resolved even when its queue has since closed.
        reviewed = [[(SELECT json_group_array(turn_id) FROM queue_decisions
          WHERE queue_id=queues.id AND choice IN ('drop','resend'))]]
      end
      local header = [[
.timeout 1000
  PRAGMA trusted_schema=OFF;
  PRAGMA synchronous=EXTRA;
  BEGIN;
  CREATE TEMP TABLE queue_guard(ok INTEGER NOT NULL CHECK(ok=1));
  INSERT INTO queue_guard SELECT
   (CAST(sqlite_version() AS INTEGER)>3 OR
    (CAST(sqlite_version() AS INTEGER)=3 AND CAST(substr(sqlite_version(),3) AS INTEGER)>=38))
   AND json_valid('{}')
   AND (SELECT journal_mode='delete' FROM pragma_journal_mode)
   AND (SELECT synchronous=3 FROM pragma_synchronous)
   AND (SELECT user_version=1 FROM pragma_user_version);
]]
      local subject = "agent=" .. text(agent) .. " AND acp_id=" .. text(acp_id) .. " AND cwd=" .. text(cwd)
      local sql = header
        .. "SELECT id,revision,payload,EXISTS(SELECT 1 FROM sqlite_schema WHERE name='queue_decisions') AS has_decisions,"
        .. reviewed
        .. " AS reviewed FROM queues WHERE "
        .. subject
        .. "; COMMIT;"
      -- SQLite needs write access to roll back a hot journal. Never create
      -- a missing database or interpret path bytes as URI parameters.
      local command = { "sqlite3", "-batch", "-bail", "-json", "-nofollow", "-init", "/dev/null" }
      if journal then
        local path = self.path:gsub("[%%?#]", { ["%"] = "%25", ["?"] = "%3F", ["#"] = "%23" })
        command[#command + 1] = "file:" .. path .. "?mode=rw"
      else
        command[#command + 1] = "-readonly"
        command[#command + 1] = self.path
      end
      local options = { cwd = self.directory, env = {}, text = true, stdin = sql, timeout = 5000 }
      local started, process = pcall(nvim.system, command, options, function(result)
        nvim.schedule(function()
          if result.code ~= 0 then
            callback(nil, "saved queue storage could not be read")
            return
          end
          local ok, rows = pcall(nvim.json.decode, result.stdout ~= "" and result.stdout or "[]")
          if not ok or type(rows) ~= "table" or not nvim.islist(rows) then
            callback(nil, "saved queue storage is malformed")
            return
          end
          -- The decision table is created on the first operator choice.
          -- If present, read both queues and decisions in one snapshot.
          if not decisions and rows[1] and rows[1].has_decisions == 1 then
            read_saved(true, false)
            return
          end
          local records, reviewed_ids = {}, {}
          for _, row in ipairs(rows) do
            local parsed, ids = pcall(nvim.json.decode, row.reviewed)
            if not parsed or type(ids) ~= "table" or not nvim.islist(ids) then
              callback(nil, "saved queue decisions are malformed")
              return
            end
            for _, id in ipairs(ids) do
              if type(id) ~= "string" or #id ~= 32 or not id:match("^%x+$") then
                callback(nil, "saved queue decision has an invalid turn ID")
                return
              end
              reviewed_ids[#reviewed_ids + 1] = id
            end
            local decoded, snapshot = pcall(nvim.json.decode, row.payload)
            if
              not decoded
              or type(snapshot) ~= "table"
              or type(row.id) ~= "string"
              or type(row.revision) ~= "number"
              or row.revision < 1
              or row.revision % 1 ~= 0
              or snapshot.queue_id ~= row.id
              or snapshot.agent ~= agent
              or snapshot.acp_session_id ~= acp_id
              or snapshot.working_dir ~= cwd
              or type(snapshot.state) ~= "table"
              or snapshot.state.revision ~= row.revision
            then
              callback(nil, "saved queue storage is malformed")
              return
            end
            if snapshot.state.disposed ~= true then
              snapshot.reviewed_turns = reviewed_ids
              records[#records + 1] = snapshot
            end
          end
          callback(records)
        end)
      end)
      if not started or process == nil then
        callback(nil, "saved queue storage is unavailable")
      end
    end
    private_store(self, false, function(private, journal)
      if not private then
        callback(nil, "saved queue storage is unavailable or not private")
        return
      end
      read_saved(false, journal)
    end)
  end)
end

return M
