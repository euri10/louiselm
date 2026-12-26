---@diagnostic disable-next-line: undefined-global -- Neovim filesystem and processes.
local nvim = vim
local Private = require("louiselm.private_file")
local M = {}

local function literal(text)
  return "'" .. text:gsub("'", "''") .. "'"
end

-- One row per offer month. The unique insert spends the offer even when ignored.
-- Yes commits independently of the subsequent launch transaction. Losing the
-- editor closes stdin and rolls that transaction back to pending.
local SCHEMA = [[
.timeout 1500
PRAGMA synchronous=EXTRA;
CREATE TABLE IF NOT EXISTS reports(month TEXT PRIMARY KEY, agent TEXT, state TEXT, actions TEXT);
]]

---Open the reminder ledger without performing I/O.
---@param directory string Private state directory.
---@param agent string Configured Agent name.
---@return table ledger Asynchronous operations report errors on the main loop.
function M.new(directory, agent)
  local file =
    { directory = directory, path = nvim.fs.joinpath(directory, "monthly.sqlite3"), lstat_sidecar = nvim.uv.fs_lstat }
  local ledger = {}
  local name = literal(agent)
  local function query(sql, done, locked)
    Private.prepare_sqlite(file, true, function(ok)
      if not ok then
        done(nil, "Usage report needs private state (0700 directory, 0600 file)")
        return
      end
      local process, line, released = nil, "", false
      local function release(commit)
        if released then
          return
        end
        released = true
        if process and not process:is_closing() then
          process:write(commit and "COMMIT;\n" or "ROLLBACK;\n")
          process:write(nil)
        end
      end
      local function stdout(_, data)
        if not data then
          return
        end
        line = line .. data
        if line:find("\n") then
          nvim.schedule(function()
            if released then
              return
            end
            if line == "1\n" then
              locked(release)
            else
              release(false)
            end
          end)
        end
      end
      local started, child = pcall(
        nvim.system,
        { "sqlite3", "-batch", "-bail", "-init", "/dev/null", "-nofollow", file.path },
        {
          cwd = directory,
          stdin = locked and true or sql,
          stdout = locked and stdout or nil,
          timeout = locked and 900000 or 5000,
        },
        nvim.schedule_wrap(function(result)
          released = true
          if result.code ~= 0 or result.signal ~= 0 then
            local busy = result.stderr and result.stderr:find("database is locked", 1, true)
            done(nil, busy and "busy" or "Could not update monthly usage state")
          else
            done(result.stdout or line)
          end
        end)
      )
      if not started then
        done(nil, "Monthly reports require sqlite3 on PATH")
        return
      end
      process = child
      if locked then
        process:write(sql)
      end
    end)
  end

  function ledger.check(month, choice, done)
    local write
    if choice then
      write = ("UPDATE reports SET state='%s' WHERE month=%s AND state='offered' AND agent=%s"):format(
        choice == "Yes" and "pending" or "declined",
        literal(month),
        name
      )
    else
      write = ([[
INSERT OR IGNORE INTO reports(month,agent,state)
SELECT %s, %s, 'offered' WHERE NOT EXISTS (SELECT 1 FROM reports WHERE state='pending' AND agent=%s)]]):format(
        literal(month),
        name,
        name
      )
    end
    local sql = SCHEMA
      .. ([[
BEGIN IMMEDIATE;
%s;
WITH next AS (SELECT min(month) AS due FROM reports WHERE state='pending' AND agent=%s)
SELECT json_object('changed',changes(),'pending',due,'actions',
  (SELECT substr(actions,1,600) FROM reports WHERE month=substr(date(due||'-01','-1 month'),1,7)),
  'state',(SELECT CASE WHEN agent=%s THEN state ELSE 'other' END FROM reports WHERE month=%s)) FROM next;
COMMIT;
]]):format(write, name, name, literal(month))
    query(sql, function(output, err)
      if not output then
        done(nil, err)
        return
      end
      local ok, row = pcall(nvim.json.decode, output, { luanil = { object = true } })
      if
        not ok
        or type(row) ~= "table"
        or (row.actions ~= nil and type(row.actions) ~= "string")
        or (
          row.pending ~= nil
          and (
            type(row.pending) ~= "string"
            or not row.pending:match("^%d%d%d%d%-%d%d$")
            or row.pending < "2027-02"
            or row.pending > month
            or tonumber(row.pending:sub(6)) < 1
            or tonumber(row.pending:sub(6)) > 12
          )
        )
      then
        done(nil, "Invalid monthly usage state")
        return
      end
      done(row)
    end)
  end

  function ledger.claim(month, locked, done)
    local sql = ([[
.timeout 1500
PRAGMA synchronous=EXTRA;
BEGIN IMMEDIATE;
UPDATE reports SET state='started' WHERE month=%s AND agent=%s AND state='pending';
SELECT changes();
]]):format(literal(month), name)
    query(sql, done, locked)
  end

  function ledger.finish(month, actions, done)
    local assignment = actions and "actions=" .. literal(actions) or "state='failed'"
    query(
      (".timeout 1500\nUPDATE reports SET %s WHERE month=%s AND agent=%s AND state='started';\n"):format(
        assignment,
        literal(month),
        name
      ),
      done
    )
  end
  return ledger
end
return M
