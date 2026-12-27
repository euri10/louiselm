---Structured session transcript recording and markdown rendering.
---
---A transcript records typed Session events in order.
---  - "user": visible prompt text or replayed user chunks. Markdown also
---    includes the context blocks sent with a live prompt.
---  - "plan": proposed plan text presented for review.
---  - "assistant": agent response text, accumulated across consecutive `chunk`
---    events.
---  - "reasoning": agent reasoning text (`agent_thought_chunk` events), kept
---    separate from the answer it precedes.
---  - "tool_call": one ACP tool call, with every field the agent ever sent across
---    its `tool_call`/`tool_call_update` notifications merged together (a later
---    value for the same field wins). Negotiated shell output arrives once
---    as bounded text on exit. Stream metadata and stdin are excluded.
---Consecutive events of the same kind merge into one block; a different kind (or a
---tool call with a different id) always starts a new block, so tool calls
---interleaved with assistant text render as separate, ordered blocks.
---
---`M.render` turns a snapshot of these blocks into markdown: one `## User`,
---`## Proposed plan`, `## Assistant`, or `## Reasoning` section per text block, or one
---`## Tool` section per tool call holding a `<sub>` line with its title/status and a
---`<details>` block (collapsed by default) with a `vim.inspect` dump of its full raw
---payload, in arrival order. This format is a dependency of later blog tooling
---(louiselm-mia); keep it a plain, deterministic mapping from entries to text
---rather than a templating system.
---
---`M.render_compact` renders the same snapshot for Handoff context (louiselm-93wl):
---visible prompt and assistant text survive, proposals and attached context are
---omitted, tool calls reduce to their caption line
---with no payload, reasoning blocks are dropped entirely, and `[resource]` blocks
---injected into replayed user entries are stripped. It is the same deterministic
---mapping constraint: never fold compaction into `M.render`.
---`M.render_handoff` prefers a completed ACP summary and recent conversation,
---retaining overlap for the current user instruction and open tools. Unusable
---or ambiguous summaries fall back to `M.render_compact`.

---@alias louiselm.session.TranscriptEntryKind "user"|"assistant"|"reasoning"|"tool_call"|"compaction"|"plan"

---@class louiselm.session.TranscriptEntry
---@field kind louiselm.session.TranscriptEntryKind
---@field text? string Visible text for a user, assistant, reasoning or plan entry.
---@field markdown_text? string Dispatched prompt including context when it differs from the visible text.
---@field handoff_source_session_id? string Source Session identity for a Handoff user entry.
---@field id? string ACP tool call id for a "tool_call" entry.
---@field tool_result? louiselm.session.ToolResult Observed outcome, separate from the raw ACP payload.
---@field raw? table Every field seen across this tool call's ACP notifications.
---@field compaction? louiselm.session.Compaction Complete compaction snapshot at its first-seen position.
---@field retain_from? integer Earliest entry retained alongside this summary; fixed on first sight.

---@alias louiselm.session.TranscriptIdentity { id: string, agent: string, acp_session_id: string|nil }

---@class louiselm.session.Transcript
---@field entries louiselm.session.TranscriptEntry[] Recorded blocks, in arrival order.
---@field finished_tool_calls table<string, louiselm.session.TranscriptEntry> Completed calls that can still receive partial updates.
---@field open_tool_calls table<string, louiselm.session.TranscriptEntry> Tool calls awaiting a terminal status, by ACP tool call id.
---@field dispatched table<string|number, louiselm.session.TranscriptEntry> Dispatched prompts indexed for Handoff provenance.
---@field break_text boolean A structured interaction or answer boundary separates adjacent text blocks.
---@field record fun(self: louiselm.session.Transcript, event: louiselm.session.Event): integer? Ingest an event and return the entry index for new assistant text.
---@field record_user fun(self: louiselm.session.Transcript, text: string) Record a live, client-submitted prompt.
---@field record_handoff fun(self: louiselm.session.Transcript, text: string, source_session_id: string) Record a Handoff prompt and its source Session.
---@field mark_handoff fun(self: louiselm.session.Transcript, turn_id: string|number, source_session_id: string) Attach Handoff provenance to an already-dispatched prompt.
---@field snapshot fun(self: louiselm.session.Transcript): louiselm.session.TranscriptEntry[] Copy of recorded entries in order.

local M = {}
local Compaction = require("louiselm.session.compaction")
local Transcript = {}
Transcript.__index = Transcript

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@param value unknown
---@return string? text
local function chunk_text(value)
  if type(value) ~= "table" then
    return nil
  end
  if type(value.text) == "string" then
    return value.text
  end
  if type(value.content) == "table" and type(value.content.text) == "string" then
    return value.content.text
  end
  return nil
end

---@param value unknown
---@return string? id
local function tool_call_id(value)
  if type(value) ~= "table" then
    return nil
  end
  if type(value.toolCallId) == "string" and value.toolCallId ~= "" then
    return value.toolCallId
  end
  if type(value.tool_call_id) == "string" and value.tool_call_id ~= "" then
    return value.tool_call_id
  end
  return nil
end

---@param self louiselm.session.Transcript
---@param kind "user"|"assistant"|"reasoning"
---@param text string
local function append_text(self, kind, text)
  local last = self.entries[#self.entries]
  if not self.break_text and last ~= nil and last.kind == kind then
    last.text = last.text .. text
    return
  end
  self.break_text = false
  self.entries[#self.entries + 1] = { kind = kind, text = text }
end

---Merge one ACP `tool_call`/`tool_call_update` payload into its block, creating the
---block on first sight and keeping its position where the call started.
---@param self louiselm.session.Transcript
---@param data unknown Raw ACP payload.
local function merge_tool_call(self, data)
  local id = tool_call_id(data)
  if id == nil then
    return
  end
  local entry = self.open_tool_calls[id]
  -- A late title or output must not reopen a terminal tool for cancellation.
  if not entry and type(data) == "table" and data.sessionUpdate == "tool_call_update" and data.status == nil then
    entry = self.finished_tool_calls[id]
  end
  if entry == nil then
    entry = { kind = "tool_call", id = id, raw = {} }
    self.entries[#self.entries + 1] = entry
    self.open_tool_calls[id] = entry
  end
  local fields = data --[[@as table<string, unknown>]]
  for key, value in pairs(fields) do
    if key ~= "sessionUpdate" then
      entry.raw[key] = nvim.deepcopy(value)
    end
  end
end

---@param prompt table[]
---@return string
local function prompt_text(prompt)
  local parts = {}
  for _, block in ipairs(prompt) do
    if type(block) == "table" then
      if block.type == "text" and type(block.text) == "string" then
        parts[#parts + 1] = block.text
      elseif block.type == "resource" and type(block.resource) == "table" and type(block.resource.text) == "string" then
        parts[#parts + 1] = block.resource.text
      elseif block.type == "resource_link" and type(block.uri) == "string" then
        parts[#parts + 1] = "[resource: " .. block.uri .. "]"
      elseif type(block.type) == "string" then
        parts[#parts + 1] = "[" .. block.type .. "]"
      end
    end
  end
  return table.concat(parts, "\n")
end

---Record transcript content without retaining interaction responses.
---@param self louiselm.session.Transcript
---@param event louiselm.session.Event
---@return integer? assistant_index Entry extended by nonempty assistant text, otherwise nil.
function Transcript:record(event)
  if event.type == "prompt_dispatched" then
    local sent = prompt_text(event.data.prompt)
    local entry = { kind = "user", text = event.data.display_text or sent }
    if entry.text ~= sent then
      entry.markdown_text = sent
    end
    self.entries[#self.entries + 1] = entry
    self.dispatched[event.data.turn_id] = entry
    self.break_text = false
  elseif event.type == "interaction_requested" then
    self.break_text = true
    if event.data.kind == "plan_review" and event.data.plan_content ~= nil then
      self.entries[#self.entries + 1] = { kind = "plan", text = event.data.plan_content }
    end
  elseif event.type == "compaction_updated" then
    for _, entry in ipairs(self.entries) do
      if entry.kind == "compaction" and entry.id == event.data.id then
        entry.compaction = nvim.deepcopy(event.data)
        return
      end
    end
    -- A marker is not a coverage manifest. Preserve the current instruction
    -- and tools whose final results may arrive after this boundary.
    local retain_from = math.max(1, #self.entries)
    -- Without a prompt, retain the last block that existed before plan export.
    while retain_from > 1 and self.entries[retain_from].kind == "plan" do
      retain_from = retain_from - 1
    end
    for index = #self.entries, 1, -1 do
      if self.entries[index].kind == "user" then
        retain_from = index
        break
      end
    end
    for index, entry in ipairs(self.entries) do
      if entry.kind == "tool_call" and entry.id ~= nil and self.open_tool_calls[entry.id] == entry then
        retain_from = math.min(retain_from, index)
      end
    end
    self.entries[#self.entries + 1] = {
      kind = "compaction",
      id = event.data.id,
      compaction = nvim.deepcopy(event.data),
      retain_from = retain_from,
    }
  elseif event.type == "chunk" then
    local text = chunk_text(event.data)
    if text ~= nil then
      append_text(self, "assistant", text)
      if text ~= "" then
        return #self.entries
      end
    end
  elseif event.type == "user_chunk" then
    local text = chunk_text(event.data)
    if text ~= nil then
      append_text(self, "user", text)
    end
  elseif event.type == "thought_chunk" then
    local text = chunk_text(event.data)
    if text ~= nil then
      append_text(self, "reasoning", text)
    end
  elseif event.type == "tool_call_started" or event.type == "tool_call_finished" then
    merge_tool_call(self, event.data)
    if event.type == "tool_call_finished" then
      local id = tool_call_id(event.data)
      if id ~= nil then
        local entry = self.open_tool_calls[id]
        if entry then
          entry.tool_result = nvim.deepcopy(event.tool_result)
        end
        self.finished_tool_calls[id] = self.open_tool_calls[id]
        self.open_tool_calls[id] = nil
      end
    end
  end
end

---Attach provenance to the exact submitted prompt after the UI settles it.
---@param self louiselm.session.Transcript
---@param turn_id string|number Dispatched turn identity.
---@param source_session_id string Source Session identity.
function Transcript:mark_handoff(turn_id, source_session_id)
  local entry = self.dispatched[turn_id]
  if entry ~= nil then
    entry.handoff_source_session_id = source_session_id
  end
end

---Record a prompt the local client just submitted. Live-turn user prompts never
---arrive as ACP events -- the local client is what sends them -- so this is the only
---capture point for them; resumed-session history arrives as `user_chunk` events
---through `record` instead.
---@param self louiselm.session.Transcript
---@param text string Prompt text as authored, without injected context markers.
function Transcript:record_user(text)
  if type(text) ~= "string" or text == "" then
    return
  end
  append_text(self, "user", text)
end

---Record a Handoff prompt submitted by the local client. Handoff entries remain
---separate from ordinary user prompts so their source Session provenance stays
---attached to the exact reviewed text.
---@param self louiselm.session.Transcript
---@param text string Reviewed prompt text as sent to the target Session.
---@param source_session_id string Source Session identity.
function Transcript:record_handoff(text, source_session_id)
  if type(text) ~= "string" or text == "" or type(source_session_id) ~= "string" or source_session_id == "" then
    return
  end
  self.entries[#self.entries + 1] = {
    kind = "user",
    text = text,
    handoff_source_session_id = source_session_id,
  }
  self.break_text = false
end

---Return a deep copy of the recorded entries, in arrival order.
---@param self louiselm.session.Transcript
---@return louiselm.session.TranscriptEntry[] entries
function Transcript:snapshot()
  return nvim.deepcopy(self.entries)
end

---Create an empty transcript recorder.
---@return louiselm.session.Transcript transcript
function M.new()
  return setmetatable(
    { entries = {}, open_tool_calls = {}, finished_tool_calls = {}, dispatched = {}, break_text = false },
    Transcript
  )
end

---Collapse a value onto one line so it can be interpolated into a single-line
---construct. Shell tools carry their whole command as the title, so a real
---payload's title is routinely multi-line; leaving those newlines in place
---splits the `<sub>` caption across the document, leaves the element unclosed,
---and renders the command body as markdown -- a `##` line inside it fabricates
---a section indistinguishable from this format's own (louiselm-cmr).
---@param value string
---@return string collapsed
local function single_line(value)
  -- Keep captions safe for Vimscript character counting without changing the payload.
  local collapsed = value:gsub("%s*[\r\n]+%s*", " "):gsub("%z", "␀")
  local without_leading = (collapsed:gsub("^%s+", ""))
  return (without_leading:gsub("%s+$", ""))
end

---Longest tool title kept in the `<sub>` caption, in characters. A caption is a
---label, not the payload: shell tools carry their whole command as the title and
---routinely run to thousands of characters, which a fixed-width renderer cannot
---show without horizontal overflow. Nothing is lost by cutting it here -- the
---untruncated title is always a few lines below inside `<details>`.
local CAPTION_TITLE_LIMIT = 120

---Shorten a caption to `CAPTION_TITLE_LIMIT`, counting characters rather than
---bytes so a multi-byte character is never split in half.
---@param value string
---@return string shortened
local function truncate(value)
  if nvim.fn.strchars(value) <= CAPTION_TITLE_LIMIT then
    return value
  end
  return nvim.fn.strcharpart(value, 0, CAPTION_TITLE_LIMIT) .. "…"
end

local function tool_caption(entry)
  local raw = entry.raw or {}
  local title = type(raw.title) == "string" and truncate(single_line(raw.title)) or entry.id
  local status = entry.tool_result and entry.tool_result.outcome or raw.status
  return "<sub>**"
    .. tostring(title)
    .. "** — "
    .. (type(status) == "string" and single_line(status) or "unknown")
    .. "</sub>"
end

---@param entry louiselm.session.TranscriptEntry
---@return string[] lines
local function render_entry(entry)
  local entity = entry.compaction
  if entry.kind == "compaction" and entity ~= nil then
    return {
      "## Compaction",
      "",
      single_line(entity.status),
      "",
      Compaction.text(entity) or nvim.inspect(entity.summary or {}),
      entity.error or "",
      "",
    }
  end
  if entry.kind == "user" then
    local lines = { "## User", "" }
    if entry.handoff_source_session_id ~= nil then
      lines[#lines + 1] = "<sub>Handoff from Session: `" .. entry.handoff_source_session_id .. "`</sub>"
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = entry.markdown_text or entry.text or ""
    lines[#lines + 1] = ""
    return lines
  end
  if entry.kind == "plan" then
    return { "## Proposed plan", "", entry.text or "", "" }
  end
  if entry.kind == "assistant" then
    return { "## Assistant", "", entry.text or "", "" }
  end
  if entry.kind == "reasoning" then
    return { "## Reasoning", "", entry.text or "", "" }
  end
  local raw = entry.raw or {}
  return {
    "## Tool",
    "",
    tool_caption(entry),
    "",
    "<details>",
    "<summary>payload</summary>",
    "",
    "```",
    nvim.inspect(raw),
    "```",
    "",
    "</details>",
    "",
  }
end

---Strip `[resource]` blocks from replayed user text. Only resumed sessions carry
---them: ACP adapters flatten injected context into the prompt as `[resource]`
---marker lines, so a replayed `user_chunk` entry embeds them verbatim next to the
---text the operator actually typed. Two marker shapes exist in louiselm's own
---pipeline:
---  - embedded: `[resource] <uri>` on its own line, its body following on the next
---    line -- stripped along with the body when a later `[resource]` marker bounds
---    it. Without a later marker the boundary between body and typed prompt is not
---    representable in the flattened string, so the body is kept: preserving typed
---    text beats deleting content.
---  - link: `[resource] <name> <uri>` with no body -- stripped alone, keeping
---    whatever follows it, even when the adapter glued it directly to the typed
---    text with no newline between.
---@param text string? Replayed user entry text.
---@return string text_without_resource_blocks
local function strip_resource_blocks(text)
  if type(text) ~= "string" or text == "" then
    return text or ""
  end
  local result = text
  while true do
    -- Embedded form first: a link marker never starts with `[resource] <`, so the
    -- two patterns cannot match the same span.
    local embedded_start, embedded_end = result:find("^%s*%[resource%] <[^>]+>")
    if embedded_start ~= nil then
      local after = result:sub(embedded_end + 1)
      if after:sub(1, 1) == "\n" then
        local next_marker = after:find("[resource] ", 2, true)
        if next_marker ~= nil then
          result = after:sub(next_marker)
        else
          result = after
        end
      else
        result = after
      end
    else
      local link_start, link_end = result:find("^%s*%[resource%] [^<>\n]- <[^>]+>")
      if link_start ~= nil then
        result = result:sub(link_end + 1)
      else
        break
      end
    end
  end
  return result
end

---Render one entry in compact Handoff form. Returns nil for reasoning blocks,
---which carry scratchpad, not durable knowledge.
---@param entry louiselm.session.TranscriptEntry
---@return string[]? lines
local function render_compact_entry(entry)
  if entry.kind == "compaction" then
    local entity = entry.compaction
    return { "## Compaction", "", entity and single_line(entity.status) or "unknown", "" }
  end
  if entry.kind == "user" then
    local lines = { "## User", "" }
    if entry.handoff_source_session_id ~= nil then
      lines[#lines + 1] = "<sub>Handoff from Session: `" .. entry.handoff_source_session_id .. "`</sub>"
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = strip_resource_blocks(entry.text)
    lines[#lines + 1] = ""
    return lines
  end
  if entry.kind == "assistant" then
    return { "## Assistant", "", entry.text or "", "" }
  end
  if entry.kind == "reasoning" or entry.kind == "plan" then
    return nil
  end
  return {
    "## Tool",
    "",
    tool_caption(entry),
    "",
  }
end

---Render a transcript snapshot as markdown. Pure and deterministic: the same
---entries and session state always produce the same text. See the module doc
---comment above for the exact format.
---@param entries louiselm.session.TranscriptEntry[] Transcript snapshot, in order.
---@param state louiselm.session.TranscriptIdentity Session identity to label the export with; a full `louiselm.session.State` satisfies this.
---@return string markdown
function M.render(entries, state)
  local lines = {
    "# louiselm session transcript",
    "",
    "- session: " .. state.id,
    "- agent: " .. state.agent,
    "- acp session: " .. (state.acp_session_id or "none"),
    "",
  }
  for _, entry in ipairs(entries) do
    nvim.list_extend(lines, render_entry(entry))
  end
  return table.concat(lines, "\n")
end

---Render a transcript snapshot as compact Handoff context (louiselm-93wl).
---Pure and deterministic, like `M.render`: the same entries and session state
---always produce the same text. Differs from `M.render` only by the compaction
---rules documented on `render_compact_entry` and `strip_resource_blocks`.
---@param entries louiselm.session.TranscriptEntry[] Transcript snapshot, in order.
---@param state louiselm.session.TranscriptIdentity Session identity to label the export with; a full `louiselm.session.State` satisfies this.
---@return string markdown
function M.render_compact(entries, state)
  local lines = {
    "# louiselm session transcript",
    "",
    "- session: " .. state.id,
    "- agent: " .. state.agent,
    "- acp session: " .. (state.acp_session_id or "none"),
    "",
  }
  for _, entry in ipairs(entries) do
    local rendered = render_compact_entry(entry)
    if rendered ~= nil then
      nvim.list_extend(lines, rendered)
    end
  end
  return table.concat(lines, "\n")
end

---Render reviewed Handoff context from the latest usable completed summary.
---Retain conservative boundary overlap and all later conversation; fall back to
---the filtered full transcript when no summary has a known, usable boundary.
---Never alters the source snapshot or invokes the source Agent.
---@param entries louiselm.session.TranscriptEntry[] Source transcript snapshot.
---@param state louiselm.session.TranscriptIdentity Source identity.
---@return string markdown Lossy context for operator review.
function M.render_handoff(entries, state)
  for index = #entries, 1, -1 do
    local entry = entries[index]
    local entity = entry.compaction
    local summary = entity and entity.status == "completed" and Compaction.text(entity) or nil
    if entry.kind == "compaction" and summary ~= nil then
      local start = entry.retain_from
      if start == nil or start < 1 or start > index or start % 1 ~= 0 then
        break
      end
      local lines = {
        "# Retained compaction summary",
        "",
        summary,
        "",
        "# Recent conversation (including boundary overlap)",
        "",
      }
      local recent = {}
      for position = start, #entries do
        if position ~= index then
          recent[#recent + 1] = entries[position]
        end
      end
      lines[#lines + 1] = M.render_compact(recent, state)
      return table.concat(lines, "\n")
    end
  end
  return M.render_compact(entries, state)
end

return M
