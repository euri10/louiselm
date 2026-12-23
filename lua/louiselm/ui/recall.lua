local Cli = require("louiselm.ui.recall_cli")
local M = {}
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local api = nvim.api

local function buffer(name)
  local buf = api.nvim_create_buf(false, true)
  nvim.bo[buf].bufhidden = "wipe"
  nvim.bo[buf].filetype = "louiselm_recall_" .. name
  nvim.bo[buf].undolevels = -1
  return buf
end

local function write(buf, lines)
  api.nvim_buf_clear_namespace(buf, api.nvim_create_namespace("louiselm.recall"), 0, -1)
  nvim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  nvim.bo[buf].modifiable = false
end

local function display(win, hit, events, err, reason)
  local buf = api.nvim_win_get_buf(win)
  local lines = reason and { reason, "" } or {}
  local first, last
  for _, event in ipairs(events or {}) do
    local start = #lines + 1
    local body = nvim.split(event.text, "\n", { plain = true })
    body[1] = event.kind .. "  " .. body[1]
    nvim.list_extend(lines, body)
    if event.event_id == hit.event_id then
      first, last = start, #lines
    end
  end
  if not first then
    lines[#lines + 1] = err or "Event unavailable. Search again to refresh Recall."
  end
  write(buf, lines)
  if first then
    local ns = api.nvim_create_namespace("louiselm.recall")
    api.nvim_buf_set_extmark(buf, ns, first - 1, 0, {
      end_row = last,
      hl_group = "Visual",
      hl_eol = true,
    })
    api.nvim_win_set_cursor(win, { first, 0 })
  end
end

local function layout()
  local width, height = math.max(1, nvim.o.columns - 6), math.max(5, nvim.o.lines - 10)
  local wide = width >= 114
  local left = wide and math.floor(width / 2) - 1 or width
  local top = wide and height or math.max(1, math.floor(height / 2) - 1)
  local function box(row, col, w, h, title)
    return {
      relative = "editor",
      row = row,
      col = col,
      width = w,
      height = h,
      style = "minimal",
      border = "rounded",
      title = title,
    }
  end
  return {
    search = box(0, 2, width, 1, " Recall "),
    results = box(3, 2, left, top, " Results "),
    preview = wide and box(3, left + 4, width - left - 2, height, " Preview ")
      or box(5 + top, 2, width, height - top - 2, " Preview "),
    status = box(5 + height, 2, width, 2, " ↑↓ select   Enter read   Ctrl-R resume   Esc close "),
  }
end

local function summary(page)
  local count, state = #page.rows, page.coverage.state
  local parts = {
    tostring(count) .. (page.next_cursor and "+" or "") .. (count == 1 and not page.next_cursor and " hit" or " hits"),
    page.mode == "keyword" and "Keywords only" or page.mode,
  }
  local fallback = page.fallback
  if fallback then
    local code = type(fallback) == "string" and fallback or fallback.reason
    if type(fallback) == "table" and fallback.percent then
      parts[#parts + 1] = "Embeddings " .. fallback.percent .. "% current"
    else
      parts[#parts + 1] = code:gsub("_", " "):gsub("^%l", string.upper)
    end
  end
  local empty
  if state == "not_indexed" then
    parts[#parts + 1] = "Not indexed"
    empty = "No Recall index. Run louiselm-recall index --source FORMAT=PATH."
  elseif page.coverage.stale or state ~= "indexed" then
    parts[#parts + 1] = state == "partial" and "Index stale (partial)" or "Index stale"
    empty = "Recent Sessions may be missing. Check louiselm-recall sources."
    parts[#parts + 1] = "Recent Sessions may be missing"
  else
    parts[#parts + 1] = "Indexed · generation " .. page.generation
    empty = "No matches"
  end
  return table.concat(parts, " · "), empty
end

local function label(hit)
  local time = hit.time_ms and os.date("!%Y-%m-%d %H:%M", math.floor(hit.time_ms / 1000)) or "Unknown time"
  local project = hit.project or "Unknown project"
  return table.concat({ hit.agent or "Unknown Agent", project, time, hit.snippet }, "  "):gsub("%c", " ")
end

---Open the native Recall picker. Report CLI errors in the affected pane.
---@param recover fun(hit:louiselm.ui.RecallHit, fallback:fun(reason:string)) Switch or recover on Ctrl-R.
---@return fun() dispose Close owned windows and cancel pending reads.
function M.open(recover)
  local boxes, wins, bufs = layout(), {}, {}
  for _, name in ipairs({ "results", "preview", "status", "search" }) do
    local buf = buffer(name)
    local box = boxes[name]
    box.focusable = name == "search"
    local win = api.nvim_open_win(buf, box.focusable, box)
    wins[name], bufs[name] = win, buf
    nvim.wo[win].wrap = name ~= "search"
    nvim.wo[win].cursorline = name == "results"
  end
  local hits, selected = {}, 1
  local closed, disposed = false, false
  local cancel, cancel_hybrid, timer, transcript
  local group = api.nvim_create_augroup("louiselm_recall_" .. bufs.search, {})
  local function stop()
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
      timer = nil
    end
    if cancel_hybrid then
      cancel_hybrid()
      cancel_hybrid = nil
    end
    if cancel then
      cancel()
      cancel = nil
    end
  end
  local function close()
    if closed then
      return
    end
    closed = true
    stop()
    api.nvim_del_augroup_by_id(group)
    nvim.cmd.stopinsert()
    for _, win in pairs(wins) do
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
    end
  end
  local function dispose()
    disposed = true
    close()
    stop()
    if transcript and api.nvim_buf_is_valid(transcript) then
      api.nvim_buf_delete(transcript, { force = true })
    end
  end
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      for name, box in pairs(layout()) do
        api.nvim_win_set_config(wins[name], box)
      end
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(event)
      if nvim.tbl_contains(wins, tonumber(event.match)) then
        stop()
        nvim.schedule(close)
      end
    end,
  })

  local function move(index)
    local hit = hits[index]
    if not hit then
      return
    end
    stop()
    selected = index
    api.nvim_win_set_cursor(wins.results, { selected, 0 })
    write(bufs.preview, { "Loading…" })
    cancel = Cli.show(hit, true, function(events, err)
      display(wins.preview, hit, events, err)
    end)
  end

  local function choose(resume)
    local hit = hits[selected]
    if not hit then
      return
    end
    close()
    local function read(reason)
      if disposed then
        return
      end
      transcript = buffer("transcript")
      local win = api.nvim_open_win(transcript, true, { split = "below" })
      write(transcript, { reason or "Reading Recall…" })
      api.nvim_create_autocmd("BufWipeout", { buffer = transcript, once = true, callback = stop })
      cancel = Cli.show(hit, false, function(events, err)
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == transcript then
          display(win, hit, events, err, reason)
          nvim.bo[transcript].readonly = true
          if reason then
            nvim.notify("Recall: " .. reason, nvim.log.levels.WARN)
          end
        end
      end)
    end
    if resume then
      recover(hit, read)
    else
      read()
    end
  end

  ---@param page louiselm.ui.RecallPage
  local function results(page)
    local status, empty = summary(page)
    write(bufs.status, { status })
    local previous = hits[selected]
    hits = page.rows
    local lines = {}
    for i, hit in ipairs(hits) do
      lines[i] = label(hit)
    end
    write(bufs.results, #hits == 0 and { empty } or lines)
    if not hits[1] then
      stop()
      write(bufs.preview, {})
    elseif not previous or previous.event_id ~= hits[1].event_id then
      move(1)
    end
  end

  local function changed()
    if closed then
      return
    end
    stop()
    hits = {}
    local query = nvim.trim(table.concat(api.nvim_buf_get_lines(bufs.search, 0, -1, false), " "))
    write(bufs.preview, {})
    write(bufs.results, {})
    write(bufs.status, { query == "" and "Type to search Recall" or "Searching…" })
    if query == "" then
      return
    end
    local pending
    pending = nvim.defer_fn(function()
      if closed or timer ~= pending then
        return
      end
      timer = nil
      cancel = Cli.search(query, "keyword", function(page, err)
        if not page then
          write(bufs.results, { err or "Recall unavailable" })
          write(bufs.status, { "Search unavailable" })
          return
        end
        results(page)
        if page.coverage.state == "not_indexed" then
          return
        end
        -- Keep the keyword preview usable until a new ranking arrives.
        cancel_hybrid = Cli.search(query, "hybrid", function(refined, failure)
          cancel_hybrid = nil
          if refined then
            results(refined)
          else
            write(bufs.status, { summary(page), "Hybrid unavailable. " .. (failure or "Retry search.") })
          end
        end)
      end)
    end, 150)
    timer = pending
  end
  api.nvim_buf_attach(bufs.search, false, {
    on_lines = function()
      -- Invalidate before the next key, even while the buffer is textlocked.
      hits = {}
      stop()
      nvim.schedule(changed)
    end,
  })
  local function map(keys, fn)
    for _, key in ipairs(keys) do
      nvim.keymap.set({ "n", "i" }, key, fn, { buffer = bufs.search })
    end
  end
  map({ "<Esc>", "<C-c>" }, close)
  map({ "<Down>", "<C-n>" }, function()
    move(selected + 1)
  end)
  map({ "<Up>", "<C-p>" }, function()
    move(selected - 1)
  end)
  map({ "<CR>" }, function()
    choose(false)
  end)
  map({ "<C-r>" }, function()
    choose(true)
  end)
  changed()
  nvim.cmd.startinsert()
  return dispose
end

return M
