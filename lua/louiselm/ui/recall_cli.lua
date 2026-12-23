local M = {}
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim

---@class louiselm.ui.RecallHit
---@field event_id string
---@field session_id string
---@field agent? string
---@field project? string
---@field time_ms? integer
---@field snippet string

---@class louiselm.ui.RecallEvent
---@field event_id string
---@field session_id string
---@field kind string
---@field text string

---@class louiselm.ui.RecallPage
---@field rows louiselm.ui.RecallHit[]
---@field generation integer
---@field next_cursor? string
---@field coverage {state:string, stale?:boolean}
---@field mode string
---@field fallback? string|{reason:string,percent?:number}

local function identifier(value)
  return type(value) == "string" and value ~= "" and not value:find("%c")
end

local function valid(page, session)
  if
    type(page) ~= "table"
    or page.schema_version ~= 1
    or type(page.generation) ~= "number"
    or type(page.coverage) ~= "table"
    or not identifier(page.coverage.state)
    or not identifier(page.mode)
    or type(page.rows) ~= "table"
    or not nvim.islist(page.rows)
    or (page.next_cursor ~= nil and (not identifier(page.next_cursor) or #page.rows == 0))
  then
    return false
  end
  local fallback = page.fallback
  if fallback ~= nil and not identifier(fallback) then
    if
      type(fallback) ~= "table"
      or not identifier(fallback.reason)
      or (fallback.percent ~= nil and type(fallback.percent) ~= "number")
    then
      return false
    end
  end
  for _, row in ipairs(page.rows) do
    if
      type(row) ~= "table"
      or not identifier(row.session_id)
      or not row.session_id:match("^%w+:.+")
      or not identifier(row.event_id)
      or not nvim.startswith(row.event_id, row.session_id .. ":")
    then
      return false
    end
    if session then
      if row.session_id ~= session or not identifier(row.kind) or type(row.text) ~= "string" then
        return false
      end
    elseif
      type(row.snippet) ~= "string"
      or (row.agent ~= nil and not identifier(row.agent))
      or (row.project ~= nil and type(row.project) ~= "string")
      or (row.time_ms ~= nil and type(row.time_ms) ~= "number")
    then
      return false
    end
  end
  return true
end

local function request(args, session, done)
  local process, cancelled
  local events, seen = {}, {}
  local function fetch(cursor)
    local command = { "louiselm-recall" }
    nvim.list_extend(command, args)
    if cursor then
      seen[cursor] = true
      nvim.list_extend(command, { "--cursor", cursor })
    end
    local ok, child = pcall(
      nvim.system,
      command,
      {
        cwd = nvim.fn.getcwd(),
        env = { PATH = nvim.env.PATH, HOME = nvim.env.HOME, XDG_STATE_HOME = nvim.env.XDG_STATE_HOME },
        clear_env = true,
        text = true,
      },
      nvim.schedule_wrap(function(result)
        if cancelled then
          return
        end
        process = nil
        if result.code ~= 0 then
          local message = result.code == 2 and "Recall rejected the request. Check the query or refresh the results."
            or "Cannot read Recall. Check index permissions and run louiselm-recall sources."
          done(nil, message)
          return
        end
        local decoded, page = pcall(nvim.json.decode, result.stdout, { luanil = { object = true } })
        if not decoded or not valid(page, session) or seen[page.next_cursor] then
          done(nil, "Invalid Recall response. Check the louiselm-recall version.")
          return
        end
        if not session then
          done(page)
          return
        end
        -- A page can end inside an event. Join fragments before splitting lines.
        for _, row in ipairs(page.rows) do
          local last = events[#events]
          if last and last.event_id == row.event_id then
            last.text = last.text .. row.text
          else
            events[#events + 1] = row
          end
        end
        if page.next_cursor then
          fetch(page.next_cursor)
        else
          done(events)
        end
      end)
    )
    if ok then
      process = child
    else
      done(nil, "Cannot start louiselm-recall. Install it on PATH and retry.")
    end
  end
  fetch()
  return function()
    cancelled = true
    if process and not process:is_closing() then
      process:kill(15)
    end
  end
end

---Search one ranked page. Report sanitized failures on the editor loop.
---@param query string Literal terms
---@param mode "keyword"|"hybrid" Retrieval mode
---@param done fun(page?:louiselm.ui.RecallPage, err?:string)
---@return fun() cancel Suppress pending delivery and stop the process.
function M.search(query, mode, done)
  return request(
    { "search", "--mode", mode, "--fields", "event_id,session_id,agent,project,time_ms,snippet", "--", query },
    nil,
    done
  )
end

---Read the selected context or Session, following generation-bound cursors.
---@param hit louiselm.ui.RecallHit
---@param preview boolean Limit to two events either side.
---@param done fun(events?:louiselm.ui.RecallEvent[], err?:string) Sanitized failure or ordered events.
---@return fun() cancel Stop reading and suppress pending delivery.
function M.show(hit, preview, done)
  local args = preview and { "show", hit.event_id, "--around", "2" } or { "show", "session", hit.session_id }
  nvim.list_extend(args, { "--fields", "event_id,session_id,kind,text" })
  return request(args, hit.session_id, done)
end

return M
