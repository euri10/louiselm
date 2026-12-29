local SchemaVimdoc = require("louiselm.schema.gen_vimdoc")
local Text = require("louiselm.docs.vimdoc_text")

local M = {}

---Tags owned by Neovim's own help files, linkable but never emitted here.
---
---Exported so the suite can hold each one against `$VIMRUNTIME/doc/tags`: an
---allowlist nobody checks is how a dangling link gets waved through.
---@type table<string, true>
M.EXTERNAL_TAGS = {
  [":checkhealth"] = true,
  ["mapleader"] = true,
}

local MODELINE = " vim:tw=78:ts=8:noet:ft=help:norl:"

---@param value string
---@return string
local function arguments_description(value)
  if value == "0" then
    return "none"
  end
  if value == "?" then
    return "optional"
  end
  if value == "1" then
    return "one required"
  end
  if value == "*" then
    return "any number"
  end
  if value == "+" then
    return "one or more"
  end
  return value
end

---@param commands table<string, table>
---@return { name: string, description: string, nargs: string, bang: boolean }[]
local function documented_commands(commands)
  local result = {}
  for name, command in pairs(commands) do
    local description = command.desc
    if type(description) ~= "string" or description == "" then
      description = command.definition
    end
    if
      name:match("^Louiselm")
      and type(description) == "string"
      and type(command.nargs) == "string"
      and type(command.bang) == "boolean"
    then
      result[#result + 1] = {
        name = name,
        description = description,
        nargs = command.nargs,
        bang = command.bang,
      }
    end
  end
  table.sort(result, function(left, right)
    return left.name < right.name
  end)
  return result
end

---@param value unknown
---@return string
local function format_scalar(value)
  if type(value) == "string" then
    return string.format("%q", value)
  end
  if type(value) == "table" then
    local items = {}
    for _, item in ipairs(value) do
      items[#items + 1] = format_scalar(item)
    end
    return "{ " .. table.concat(items, ", ") .. " }"
  end
  return tostring(value)
end

---@param value table
---@return string[]
local function sorted_keys(value)
  local keys = {}
  for key in pairs(value) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

---Render a configuration table as the Lua source a reader would type.
---@param lines string[] Accumulator appended in place.
---@param value table Table to render.
---@param indent string Indentation of the closing brace.
---@param prefix string Text preceding the opening brace on its line.
---@param suffix string Text following the closing brace.
local function append_lua_table(lines, value, indent, prefix, suffix)
  lines[#lines + 1] = indent .. prefix .. "{"
  for _, key in ipairs(sorted_keys(value)) do
    local child = value[key]
    local entry = key .. " = "
    if type(child) == "table" and #child == 0 and next(child) ~= nil then
      append_lua_table(lines, child, indent .. "  ", entry, ",")
    else
      lines[#lines + 1] = indent .. "  " .. entry .. format_scalar(child) .. ","
    end
  end
  lines[#lines + 1] = indent .. "}" .. suffix
end

---Configuration the Overview example documents.
---
---Returned as a table rather than rendered source so the suite can hold the
---documented example to the same schema `setup()` enforces: a help file that
---advertises a configuration `setup()` rejects is worse than no example.
---@return table example Fresh copy of the documented configuration.
function M.setup_example()
  return {
    agents = {
      claude = { command = "claude-agent-acp", provider = "Anthropic" },
      codex = { command = "codex-acp", provider = "OpenAI" },
    },
    context = { instructions_file = "AGENTS.md" },
  }
end

---@param lines string[]
---@param code string[]
local function append_code(lines, code)
  lines[#lines + 1] = ">lua"
  for _, line in ipairs(code) do
    lines[#lines + 1] = line == "" and "" or "  " .. line
  end
  lines[#lines + 1] = "<"
end

---@param lines string[]
---@param text string
---@param context louiselm.docs.Context
local function append_prose(lines, text, context)
  lines[#lines + 1] = ""
  Text.append_wrapped(lines, Text.link_commands(text, context.command_tags), "  ", "  ")
end

---@param lines string[]
---@param context louiselm.docs.Context
local function emit_overview(lines, context)
  append_prose(
    lines,
    "LouiseLM is an ACP-first Neovim client with an interactive chat and a headless Session API.",
    context
  )
  append_prose(
    lines,
    "Sessions remain bound to their Agent. A Handoff creates a new Session with a configured Agent, including the current Agent, and seeds it with your takeover task and a compacted source transcript. The source Session remains attached.",
    context
  )
  lines[#lines + 1] = ""
  Text.append_heading(lines, "Setup ~", "louiselm.setup()")
  append_prose(
    lines,
    "Call setup() once with at least one Agent. Every Agent needs a command and the Provider supplying its access or quota; see |louiselm-configuration| for the complete schema.",
    context
  )
  lines[#lines + 1] = ""
  local code = {}
  append_lua_table(code, M.setup_example(), "", 'require("louiselm").setup(', ")")
  append_code(lines, code)
  append_prose(
    lines,
    "Chat needs sqlite3 >= 3.38 with JSON support. Sign in with the Agent first if it requires an account. Use |:checkhealth| louiselm to check prerequisites and optional capabilities. See |louiselm-api| for headless use.",
    context
  )
  append_prose(
    lines,
    "Run :LouiselmChat and wait for Ready. In Session options, press Esc to keep the defaults. Use :LouiselmSessionOptions to reopen the menu. In Normal mode, Enter moves to >. In Insert mode, Enter sends. If the prompt is empty, Enter shows a hint above the cursor. An early Enter keeps your draft. During Resume, it also shows a retry hint above the draft until loading ends. When you see Your turn, press Enter again to send. Press Esc before :LouiselmSessionNew or :LouiselmSessionSwitch.",
    context
  )
  append_prose(
    lines,
    "Opening :LouiselmChat or creating a Session with :LouiselmSessionNew refreshes Agent version checks asynchronously. With latest configured, LouiseLM shows upgrade instructions only for a newer version, including a new major release. If it cannot compare the versions, it says so. LouiseLM never runs upgrade commands.",
    context
  )
end

---@param lines string[]
---@param context louiselm.docs.Context
local function emit_mappings(lines, context)
  append_prose(
    lines,
    "Installed by |louiselm.setup()| unless |louiselm-config-keymaps| is false. Capture, Beads and skill mappings are installed only when their integration is enabled. Existing user mappings are preserved. Each mapping runs the command it links to; |mapleader| decides what <leader> expands to.",
    context
  )
  lines[#lines + 1] = ""
  for _, mapping in ipairs(context.mappings) do
    local command = mapping.rhs:match("^<[Cc][Mm][Dd]>(%a+)")
    local left = string.format("  %-2s  %-13s  %s", mapping.mode, mapping.lhs, mapping.desc)
    if command ~= nil and context.command_tags[":" .. command] then
      lines[#lines + 1] = Text.align_columns(left, "|:" .. command .. "|")
    else
      lines[#lines + 1] = left
    end
  end
end

---@param lines string[]
---@param context louiselm.docs.Context
local function emit_commands(lines, context)
  append_prose(lines, "Commands are registered by |louiselm.setup()|.", context)

  for _, command in ipairs(documented_commands(context.commands)) do
    lines[#lines + 1] = ""
    local invocation = ":" .. command.name .. (command.bang and "[!]" or "")
    Text.append_heading(lines, invocation, ":" .. command.name)
    Text.append_wrapped(lines, Text.link_commands(command.description, context.command_tags), "    ", "    ")
    lines[#lines + 1] = "    Arguments: " .. arguments_description(command.nargs)
  end
end

---@param lines string[]
---@param context louiselm.docs.Context
local function emit_configuration(lines, context)
  append_prose(
    lines,
    "MCP: define named servers in mcp.servers and choose mcp.default_servers. Agent mcp_servers lists replace the defaults; omission inherits and an empty list disables supplied servers. Stdio uses an absolute executable path; HTTP requires the Agent's advertised support. env and headers are string maps. New and loaded Sessions use the selected catalog; live Sessions keep their configuration. :LouiselmMcp shows names, transports and forwarding status only, never connection health or credentials. LouiseLM supplies no MCP servers for selected-content readers or transcript replay. Agent-native configuration remains owned by the Agent.",
    context
  )
  SchemaVimdoc.append_configuration_fields(lines, context.schema, function(text)
    return Text.link_commands(text, context.command_tags)
  end)
end

---@param lines string[]
---@param context louiselm.docs.Context
local function emit_api(lines, context)
  append_prose(
    lines,
    "Use api:create_session(agent, { temporary = true }) for one conversation without Codex history. Check session:inspect().temporary. Only an advertised ACP sessionCapabilities._meta.ephemeral object permits this request. Unsupported Agents fail before session/new. Never set _meta.codex.ephemeral=true in Agent defaults. A load cannot change a saved Session to temporary.",
    context
  )
  append_prose(
    lines,
    "Pass the shared MCP catalog with Session.new(agents, nil, { mcp = mcp_config }). Session creation/loading accepts disable_mcp=true to suppress supplied servers for replay-only consumers. session:inspect().mcp contains server names/transports and configured/sent/rejected/disabled status, without connection settings. sent confirms ACP forwarding, not successful server connection. MCP startup errors retain safe context and numeric protocol codes; raw Agent errors and process stderr are withheld because they may contain credentials.",
    context
  )
  append_prose(
    lines,
    "A load refused because saved permissions cannot be preserved may expose session:inspect().resume_permission_modes. An explicit operator choice can retry api:load_session with options.resume_mode set to an advertised id. This replaces the saved policy, never preserves it implicitly. The Agent must acknowledge the selected mode; absence or mismatch fails the load. No prompt is sent. New Sessions and Agent-default metadata cannot supply resume_mode.",
    context
  )
  append_prose(
    lines,
    "api:read_selected_content(job, callback) answers one explicit question about selected line snapshots in a separate tool-less Session. A current approved reader comparison and the maintained adapter's selectedContent/1 contract are required. Unsupported Agents fail before receiving content. Input, output, one request and the local/parent deadline are bounded; cancellation does not imply zero billing. References establish source membership, not semantic truth. Main Session options and history are untouched. See docs/selected-content-reader.md for the job and result contract.",
    context
  )
  append_prose(
    lines,
    "The headless Session API drives Agents without the chat UI. It takes the same Agent definitions as |louiselm-config-agents|, returns the definitions it rejected instead of raising, and hands back Sessions the caller owns and disposes.",
    context
  )
  lines[#lines + 1] = ""
  append_code(lines, {
    'local Session = require("louiselm.session")',
    "local api, errors = Session.new({",
    '  codex = { command = "codex-acp", provider = "OpenAI" },',
    "})",
    "if not api then",
    "  return vim.notify(vim.inspect(errors), vim.log.levels.ERROR)",
    "end",
    "",
    'api:create_session("codex", { cwd = vim.uv.cwd() }, function(session, err)',
    "  if not session then",
    "    return vim.notify(err, vim.log.levels.ERROR)",
    "  end",
    '  session:prompt("Summarise AGENTS.md", function(_, prompt_error)',
    "    if prompt_error then",
    "      vim.notify(prompt_error, vim.log.levels.ERROR)",
    "    end",
    "    session:dispose()",
    "  end)",
    "end)",
  })
  append_prose(
    lines,
    "Prompt completion, permission requests, and Agent output arrive as typed events on the Session. doc/api.md in the repository is the complete typed surface, generated from the same annotations.",
    context
  )
  append_prose(
    lines,
    "On permission_requested, call event.respond or save that function during the callback for a later decision. If a listener fails, the others still run. The Session reports listener_failed without the error text or request contents. If nobody answered or saved the function successfully, the Session cancels that request once. A failed listener cannot approve it later.",
    context
  )
  append_prose(
    lines,
    "Session and Account limits observers also keep receiving updates when another observer fails. The source Session emits listener_failed once per affected update. Its data.event_type is session_observer or agent_limits.",
    context
  )
  append_prose(
    lines,
    "session:read_history({ before = 0, limit = 50, revision = 0 }, callback) reads a bounded conversation page. Continue with its subject, revision and next_before as before; changes or Disposal return stale_subject and require a fresh first page. The page reports replay and archive availability, redaction, missing content and truncation. The returned function cancels the callback. Remote delivery requires independent authorization for the exact Session.",
    context
  )
  append_prose(
    lines,
    "Grok questions and plan reviews emit interaction_requested. Respond during delivery. For a later answer, call event.claim() during delivery and retain event.respond only if the claim succeeds. Only the first headless claim succeeds. With no owner or answer, both requests return cancelled. Headless Sessions never approve plans automatically. Drop callbacks for the request IDs in interaction_retired after an answer, including one from another view. interaction_cancelled retires pending requests on completion, failure, cancellation, disposal or process exit. Late replies cannot send twice. See docs/grok-interactions.md for wire outcomes and offline replay.",
    context
  )
  append_prose(
    lines,
    "Permission decisions and Grok interactions appear only in their requesting Session. Background requests stay pending. Switching away hides the owned decision window without answering; returning restores choices, previews and unfinished notes or feedback. Other Sessions can handle their own requests independently. Questions support multiple selections, freeform notes and read-only previews; plan mode also offers Chat about this and Skip interview. Plan review offers Approve, Request changes and Abandon. :LouiselmCancel cancels the Session owning the visible decision, including while plan feedback input is open. Cancellation and disposal retire its UI and invalidate late callbacks. Decision visibility does not change Agent permission policy or auto-approval settings.",
    context
  )
end

---@class louiselm.docs.Section
---@field title string Heading shown in the body and the table of contents.
---@field tag string Help tag naming the section.
---@field emit fun(lines: string[], context: louiselm.docs.Context) Body writer.

---@class louiselm.docs.Context
---@field schema louiselm.schema.Schema Normalized configuration schema.
---@field commands table<string, table> Registered user commands.
---@field mappings louiselm.ui.KeymapDefault[] Default mappings installed by setup.
---@field command_tags table<string, true> Command tags this document emits.

---@type louiselm.docs.Section[]
local SECTIONS = {
  { title = "Overview", tag = "louiselm", emit = emit_overview },
  {
    title = "Usage history",
    tag = "louiselm-usage",
    emit = function(lines, context)
      append_prose(
        lines,
        'Set monthly_usage = "codex" in setup (replace codex with a configured Agent) to opt in. Starting 1 February 2027, one interactive editor offers the previous UTC month once. Run :LouiselmReport to choose No or Yes. During the same month you can reopen an unanswered offer with the same Agent, even after a restart. Running the command first replaces the reminder line. No skips the month in all editors. Yes refreshes louiselm-usage index --all in the background (ten minutes maximum), then starts an ordinary background Session in your home directory. Normal Agent costs and permissions apply. Use :LouiselmSessionSwitch to read Usage YYYY-MM or answer requests.',
        context
      )
      append_prose(
        lines,
        "The Agent needs louiselm-usage on PATH and the louiselm-usage and louiselm-usage-reflect skills. It reports refresh failures and gaps. Editors share private reports/monthly.sqlite3 under the LouiseLM state directory. It records offers, pending starts, the Agent name and up to three suggestions for next month. Interrupted starts retry with the same configured Agent. Once a child is ready, its work is never replayed automatically.",
        context
      )
      append_prose(
        lines,
        "Open :LouiselmUsage from Chat to see the latest Agent-reported Session token total and Model split above recorded history when available. Press r to refresh. A ? means unknown. This total can include background calls and Subagents. It never adds tokens or estimated prices to turns.",
        context
      )
      append_prose(
        lines,
        ":LouiselmUsage explores recorded usage without a live Session. Press f for joint filters (JSON object), g for grouping (JSON array), t for an inclusive/exclusive UTC range, and b to cycle UTC hour/day buckets. Dimensions are agent, provider, model, session and option:<recorded ID>; d browses recorded values and Enter applies one. Boolean false and string false remain distinct; JSON null matches an absent value.",
        context
      )
      append_prose(
        lines,
        "Enter drills from a summary into turns, then recorded observations and option transitions. Backspace returns; s shows a turn's Session timeline, including between-turn changes. v cycles summary/turns/events, m cycles mixed-turn inclusion, n/p page, r refreshes and q closes. Turn ranges use recorded start timestamps; event ranges use observation timestamps. Pages contain at most 25 rows and query committed facts asynchronously.",
        context
      )
      append_prose(
        lines,
        "Overall totals include mixed turns. Provider/Model/option summaries exclude changed-during-turn records and report the count; inspect those turns in the turn view. Each token field and currency displays its own reported total, mean and coverage. Missing data stays absent, currencies are never combined, and no prices are estimated. See docs/turn-recording.md for the headless store:usage_query API and exact attribution rules.",
        context
      )
    end,
  },
  {
    title = "Sessions",
    tag = "louiselm-sessions",
    emit = function(lines, context)
      append_prose(
        lines,
        ":LouiselmRecall searches private Session transcripts with louiselm-recall on PATH. Type to see keyword hits first. Hybrid results replace them when ready. Up/Down or Ctrl-P/Ctrl-N selects a preview and stops reranking. Esc closes the picker. Enter always reads the transcript at the hit. Ctrl-R switches to the live Session or tries recovery across workspaces. If unavailable, it explains why and opens the transcript. The status shows coverage of the indexed snapshot. Search never refreshes histories or installs a model.",
        context
      )
      append_prose(
        lines,
        "A Session is bound to one Agent for its lifetime. Use :LouiselmSessionNew to start another Session without stopping the current one, and :LouiselmSessionSwitch to focus an attached Session.",
        context
      )
      append_prose(
        lines,
        "If the Chat buffer name is taken, the new view gets a free /view-N suffix. Other buffers keep their names and contents. If Chat cannot open, LouiseLM stops only the Session it just created. You can try attaching an existing Session again.",
        context
      )
      append_prose(
        lines,
        "For a one-off question use :LouiselmSessionNew temporary and select a Codex Agent. Follow-ups share context until Close. Codex saves no transcript. Resume, fork, rewind and persistent titles are unavailable. Close warns before losing the conversation and Staged context. Choose Keep to continue. An unsupported Agent stops without starting a saved Session. Omit temporary for ordinary history.",
        context
      )
      append_prose(
        lines,
        "Temporary only controls Codex history. Proxy logs, Recall, Provider records, Usage and files changed by tools may remain. Permissions stay the same. The phone list marks a visible temporary Session as Temporary (no Resume).",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmReviewAssignments [operation] to review pending initial instructions in this editor. A approves every listed initial assignment once, R rejects the whole list and q leaves it pending. Check the coordinator and each worker’s issue, scope and exact inputs. The desktop and declared Session ID are trusted. Scope changes no permissions. See docs/session-delegation.md.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmReviewFollowup {proposal} after the appointed Session submits an idle worker’s next instruction with session-control followup. Check the previous turn, scope, exact text, context and Agent settings. A sends once now, R rejects and q leaves it pending. The helper and Chat cannot approve. Do not retry an uncertain send.",
        context
      )
      append_prose(
        lines,
        "For either review, the coordinator can run session-control watch {id} in the same turn as submission. Watch the pending receipt ID, using the proposal ID for a follow-up. No Chat relay is needed. A watch timeout leaves the review and worker unchanged. Inspect the same ID before continuing.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmCoordinate {launch} with appoint {ACP-ID} {issue} {scope}, transfer {ACP-ID}, rescope {issue} {scope}, revoke or handback. Use the original worker launch ID and the coordinator’s raw ACP ID. A human instruction requires explicit handback. Revocation does not cancel a sent turn.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmSessionClose with no arguments to close the current Session, confirming for temporary Sessions, active work or a queued prompt. Supply local IDs, for example :LouiselmSessionClose session-3 session-4, to confirm the whole group once. Tab completes attached IDs. The confirmation lists names and flags active work or queued prompts; Keep is the default. Unknown IDs refuse the whole group; duplicate IDs close once. Closing discards the chat buffers and drafts. A dedicated Agent that supports session/close gets two seconds to reply before shutdown. On Unix, LouiseLM also asks children in its own Agent process group to stop. A shared Agent keeps running until its last Session closes. LouiseLM reports a failed request or unconfirmed process exit. If the saved queue cannot be fenced, the local view can still close after local shutdown; a warning says queue disposal is unconfirmed. The fallback does not modify or retry the saved queue.",
        context
      )
      append_prose(
        lines,
        "Each Chat Session has an ordered queue of up to 20 waiting instructions. Send freezes the visible text and selected context. An unsent draft stays in the composer. Use :LouiselmQueue to inspect, cancel, replace or reorder waiting entries and to Continue after Stop or failure. A usage limit reset never sends waiting instructions. If the queue is paused, open :LouiselmQueue and choose Continue queue after review. After a confirmed Stop, an empty queue resumes on its own. If you reject an edit and the Agent cancels the turn, you can send a new question once the queue is empty and the outcome is known. Instructions submitted before cancellation finishes still need Continue. If Send reports missing sqlite3 before it can save, Chat keeps the draft and context. Restore sqlite3 on PATH, then send the draft again. An unconfirmed write still blocks Send and Continue. If recording fails before dispatch, fix the reported problem and choose Continue queue. The held instruction goes first with its original context. Another recording failure leaves it paused. Continue never repeats dispatched or uncertain work. Replace creates a new text-only instruction. The computer stores the full queued instruction and its selected context privately. A paired phone with Read content access to the Session can see the queue order, status and submitted text while the phone is unlocked. No Act period is needed. Long entries appear shortened. After an Agent crash, editor exit or reboot, Resume can show Send blocked · Outcome unknown. Resuming in the same editor keeps your draft. Check what the Agent did, then select the interrupted instruction in :LouiselmQueue. Settled, drop it lets you continue without repeating it. Resend once may repeat work the Agent already did. LouiseLM records your choice and never resends automatically. Later instructions stay paused until Continue queue. A new authorized phone Send can proceed while the decision is pending. Missing owner or outcome evidence keeps other work unavailable. Headless session:prompt stays immediate and refuses a busy Session. Use session:enqueue to request queued admission explicitly.",
        context
      )
      append_prose(
        lines,
        ":LouiselmStopAndSend freezes the current draft and context in a separate replacement place and requests cancellation of the active turn. The replacement is sent only after that exact turn acknowledges cancellation. :LouiselmCancel before dispatch stops the replacement. When the replacement finishes normally, an empty queue with no uncertainty resumes. Waiting instructions still need Continue. Normal completion, a lost response or restart never authorizes a replay. Inspect unsent or uncertain replacements with :LouiselmQueue. Headless callers may use session:stop(turn_id) and session:stop_and_send(turn_id, prompt, callback).",
        context
      )
      lines[#lines + 1] = ""
      lines[#lines + 1] = "  Edit an earlier prompt                                 *:LouiselmEditResend*"
      append_prose(
        lines,
        "In an idle chat with an empty queue, use :LouiselmEditResend to choose an earlier prompt. Edit the separate draft and press <C-s> in Normal mode to review. Cancel returns to the edit. Press q or <Esc> to discard it. Your chat draft and Staged context stay in place.",
        context
      )
      append_prose(
        lines,
        "Rewind and resend removes that prompt and all later history from the same Session. Even earlier background work may stop. File changes, logs and historical Usage remain. Only the edited text is sent. If sending fails, copy the draft with ggyG before closing it. Check history before submitting the text as a normal prompt. Resume first if the rewind result is uncertain.",
        context
      )
      append_prose(
        lines,
        "The command is local to chats with eligible ACP v1 rewind positions or an open edit draft. Fork alone does not qualify. Codex ACP 2.18.0 and Claude ACP 0.120.1 require ACP v2 for standard rewind.",
        context
      )
      append_prose(
        lines,
        "The Session picker uses vim.ui.select with kind louiselm_session and plain id/label items. Chunk-aware pickers such as Snacks color the status cell with the same group as the Session's window-bar entry, so an unseen response shows as a warning. With Snacks, the cursor starts on the current Session. You can use select.kinds to bind Ctrl-d to close marked Sessions, falling back to the cursor row only when nothing is marked. Enter still switches. See Optional Snacks picker in docs/reference.md for the recipe. Plain Neovim supports the same bulk-close command without a picker plugin.",
        context
      )
      append_prose(
        lines,
        "Hover the Agent name (for example, codex) in a chat window's winbar to display its full Agent-scoped Session ID without changing keyboard focus. The tooltip identifies the hovered window's Session and disappears when the pointer leaves the name or you type. Use :LouiselmSessionId to copy the focused Session's ID.",
        context
      )
      append_prose(
        lines,
        "Hover requires a terminal/GUI that reports mouse movement and enabled 'mouse'. Opening the interactive chat enables 'mousemoveevent'; disposing or reconfiguring the UI restores its previous value unless you changed it afterward. Set 'nomousemoveevent' to disable hover. No mouse mappings are replaced. Headless Session APIs do not change these options.",
        context
      )
      append_prose(
        lines,
        "If the Agent asks for authentication, sign in with it in a terminal outside Neovim. Start a fresh Session with :LouiselmSessionNew. At capacity, try later or choose another Model. For other ACP errors, run |:checkhealth| louiselm. Chat, the bar and the Session picker show the next step. Raw ACP error messages and data stay hidden, including when :LouiselmResume lists saved Sessions or :LouiselmLimits reads Account limits.",
        context
      )
      append_prose(
        lines,
        "Chat and the transcript mark non-text replies with labels such as [image], [resource link] and [audio], including on Resume. LouiseLM leaves the content and addresses hidden. Nothing opens or downloads automatically. When the Agent sends a plan, the Chat header shows the completed count and a short current or next step. Updates replace that summary.",
        context
      )
      append_prose(
        lines,
        "Prompt silence has no time limit. Use :LouiselmCancel to request Stop. After five seconds of silence, Chat shows No reply. Run :LouiselmCancel again to see which Sessions share the process. Keep waiting leaves them open. Close this Session keeps your draft and discards queued prompts. Other Sessions stay open. Once closed, Chat hides the waiting count and :LouiselmQueue offers no actions. The interrupted turn has an uncertain outcome. Check the work before sending again. A reply clears the offer. LouiseLM never resubmits an interrupted prompt automatically.",
        context
      )
      append_prose(
        lines,
        "Delegated Sessions have a separate operation deadline. Expiry shows Timed out after the configured duration. In a stopped ordinary Session with a saved conversation, click Resume this Session in the winbar or run :LouiselmResume. Loading replaces the stopped view only after success and keeps its latest draft and staged context. If loading fails, you can retry. No prompt or queued follow-up is sent automatically.",
        context
      )
      append_prose(
        lines,
        "Before opening a Chat or from an active Session, :LouiselmResume opens history for this workspace. :LouiselmResume! always opens history for all workspaces. Both pickers show the newest conversations from each Agent first. If an Agent has more pages, choose Search full history on the second line to see older conversations. In Snacks, press Ctrl-L to keep your search even if nothing matches yet. Press Esc to cancel while history loads. Once the chosen conversation loads, its messages and editable prompt appear without another keypress.",
        context
      )
      append_prose(
        lines,
        "Both Resume pickers switch to the existing chat when that conversation is already open here. If Codex says a Session is still in use, match the reported Agent/ID in :LouiselmSessionSwitch in the other Neovim. Focus that chat, save any draft and run :LouiselmSessionClose without arguments. If you already closed a shared worker, allow about a minute for Codex to release it. Retry with :LouiselmResume from the stopped view.",
        context
      )
      append_prose(
        lines,
        "Except in temporary Sessions, custom Session names set with :LouiselmSessionRename or supplied at creation are saved locally, shown first in the Resume picker, and restored on Resume after an editor restart. Generated Session handles are not saved as names. Names lost before persistence was available must be set again.",
        context
      )
      append_prose(
        lines,
        "When an Agent reports that it cannot safely preserve saved permissions and offers replacement modes, Resume offers Cancel or an explicit choice. Choosing a mode replaces the saved permissions and retries loading only; it does not submit the draft. Cancel leaves the stopped conversation intact. Current mandatory restrictions still apply, and Full access remains a supported operator choice. An explicit replacement fails unless the Agent acknowledges it. Other Agents retain their own Resume behavior.",
        context
      )
      append_prose(
        lines,
        "Agents supporting the Session activity extension can run again after a prompt completes, for example when Claude wakes for a scheduled check. LouiseLM shows Model responding and queues input until the Agent reports idle. Each client prompt still completes once. Cancellation requests a stop; the Session remains active until the Agent acknowledges it. Agents without this extension retain their ordinary prompt lifecycle.",
        context
      )
      append_prose(
        lines,
        "In the opening ## Handoff list, replace the placeholder on the - takeover task: line with the action the target Agent should take. Keep exactly one such line. A missing, blank, duplicate or unfilled task leaves the review open. Tasks in Context or Source do not count.",
        context
      )
      append_prose(
        lines,
        "Erase an attachment label from the target prompt to leave it out of the Handoff. If two labels match and you erase one, choose which attachment to remove, then submit the review again.",
        context
      )
      append_prose(
        lines,
        "Press <C-s> in Insert or Normal mode to submit. If the task is invalid, you stay in the review in Normal mode with a warning and all your edits. To cancel, press q or <Esc> in Normal mode. The review stays locked during admission and closes on dispatch. If the prompt was never sent, edit the same review and press <C-s> to retry. LouiseLM never retries automatically. If delivery is uncertain, the review remains available to copy but cannot be submitted again. Check the target Session before sending another prompt.",
        context
      )
      append_prose(
        lines,
        "Review the context before sending. LouiseLM uses the latest usable completed ACP compaction summary plus recent conversation when available, including conservative overlap for the current instruction and open tools. Otherwise it uses the filtered full transcript. This context can omit details. The source Session and full transcript remain intact without another source turn.",
        context
      )
      append_prose(
        lines,
        "Experimental ACP compaction updates appear as separate timeline rows. Use :LouiselmInspectTool on a compaction row to inspect its retained summary and status. Agents may omit summaries. LouiseLM consumes the shared protocol without adapter-specific hooks or transcript parsing; compaction does not replace usage telemetry or erase the source transcript.",
        context
      )
      append_prose(
        lines,
        "The winbar shows compact ×N beside context utilization, or on its own when usage is unavailable, after at least one completed ACP compaction is reported. It counts distinct completed records including replayed history; progress, failures, cancellations and repeated patches do not increase it. The neutral indicator disappears with context telemetry in narrow windows. Reporting varies by Agent: this is an observed count, not a guaranteed lifetime total or a measure of Model quality.",
        context
      )
    end,
  },
  {
    title = "Workflow",
    tag = "louiselm-workflow",
    emit = function(lines, context)
      append_prose(
        lines,
        "Configure an Agent, start or resume a Session, queue optional context, then submit a prompt. Respond deliberately to permission requests and cancel a current turn when the intent changes.",
        context
      )
      append_prose(
        lines,
        "Inspect an explicitly selected comparison report JSON file, then use :LouiselmApproveComparison {report-file} or :LouiselmRejectComparison {report-file} to record an operator decision. The report identifies exact baseline and candidate Agent/Provider/Model/option tuples, one main or reader workload, selected fixture provenance, acceptance checks, and required human assessment. Only fully accepted reports can be approved; phase recommendations, completed turns and Good feedback never qualify a route. Each saved decision adds one private revision. A lock conflict leaves the decision unsaved. Review the latest decisions before retrying. The headless qualification API accepts optional estimated or measured economics and a separate explicit API-for-quota allowance; these never alter factual usage. Approval records alone do not enable Auto or Provider disclosure. See docs/routing-qualification.md for the report and lookup contract.",
        context
      )
      append_prose(
        lines,
        "An Agent's auto.rules maps exact workload keys to candidate Model/effort pairs and comparison policy revisions. Auto resolves explicit workload metadata, a selected Skill with a matching rule, then an explicitly declared phase. Optional auto.classifier authorizes one tool-less request to a separately named Agent and Provider for unresolved work with an eligible alternative. This approval is independent of Reader. It shares prompt text, workload names, supplied Skill and explicit phase, and up to 1–4 recent exchanges within the encoded byte cap. Omit it for rules only. A main pin bypasses classification. After two seconds or uncertainty Auto uses baseline. :LouiselmSessionOptions shows the grant, main request, helper dispatch and observed overhead. Count helper costs in whole-task savings. Missing usage or cost is unknown and cancellation may still incur charges. Inspect selection.classifier on admission_decided for outcome, timing, disclosure and helper turn ID. See session:inspect().routing_decision and refresh session:inspect().classifier on classifier_changed. Only a matching approved main-workload comparison with supported options, required Agent capabilities and comparable approved economics can select the candidate. Unknown evidence keeps the configured baseline; a manual pin wins. Approval or configuration changes during preparation prevent stale dispatch. Admission records retain payload-free selection provenance. After an economical failure, the next authorized Auto continuation confirms baseline; a later manual pin wins. Recovery survives supported resume until a continuation completes. Failure pauses queued follow-ups; after review, Continue can release them on a safe idle Session. Failed prompts and tools are never replayed automatically. Unavailable baseline or a dead Session retains input for operator action. Failures and completed turns never rewrite qualification approvals. See docs/routing-qualification.md for configuration, headless metadata and allowance semantics.",
        context
      )
      append_prose(
        lines,
        "Set agents.<name>.reader to allow a single qualified route for selected local reads on the maintained ACP v1 adapter with bulkRead/4. Omission disables the feature. Enabling grants standing permission to send the real path, current contents and main Agent's question (possibly private text) to the worker Provider without another prompt. Each submission must explicitly match reader.workload or select the single Skill named by reader.skill. If both are supplied, both must match. Unmarked follow-ups stay direct. Exclude instructions and required references. Only read_file with whole_file=true, a question and no range may send a complete file beyond the ordinary window. The encoded input must fit. Incomplete fallback returns at most 200 lines and suggests targeted reads. Toggle Reader in :LouiselmSessionOptions independently of Auto or Pinned, or call session:set_reader(enabled). While busy you can turn Reader off. This cancels the job immediately and lets the active parent use the ordinary permitted read. Cancellation cannot retract sent data or reverse charges. Enabling applies to future eligible submissions. See session:inspect().reader, the reader_changed event and docs/selected-content-reader.md.",
        context
      )
      append_prose(
        lines,
        "Session buffers always install these buffer-local Normal-mode motions, independently of the global keymaps option:",
        context
      )
      lines[#lines + 1] = ""
      for _, mapping in ipairs({
        "]u / [u    Next / previous submitted prompt",
        "]r / [r    Next / previous assistant reply",
        "]e / [e    Next / previous [usage] row",
        "]E / [E    Next / previous Error: or Warning: row",
        "]x / [x    Next / previous tool run or thinking header",
        "<CR>       Return to the editable prompt in Insert mode",
      }) do
        lines[#lines + 1] = "  " .. mapping
      end
      append_prose(
        lines,
        "Motions accept counts (for example 2]e), land at the first non-blank column, preserve folds and stay in Normal mode. If the requested target does not exist, the cursor stays put silently; motions never wrap. Usage and diagnostic targets exclude submitted prompts, context and thinking content. Activity motions visit the first row of each contiguous tool run, including single-line tools, and thinking headers even while reasoning is streaming. Use za to toggle a completed fold.",
        context
      )
      append_prose(
        lines,
        "Each turn has at most one reply stop. ]r and [r skip progress messages. If the Agent marks a final answer, you can jump to its first non-blank line as it streams. Without a label, the last message becomes reachable when the turn finishes. During Resume, the next prompt or the end of the load completes a turn.",
        context
      )
      append_prose(
        lines,
        "Submitted messages keep their > prefix. The Agent name appears above replies when space permits. With an empty 'foldtext', closed thinking blocks and runs of 2 to 100 completed tools show compact summaries. Selection and highlighted searches reveal the native folds.",
        context
      )
      append_prose(
        lines,
        "Tool cards show the Agent’s tool name when supplied, then the title. ✓ means Completed, ⊘ Denied, ✗ Failed and ■ Cancelled. Plain successes hide the word Completed on screen. For screen readers or missing glyphs, use :setlocal conceallevel=0 in the chat. Yanks and transcript exports keep the outcome. A nonzero exit stays visible even on a completed call.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmSessionOverview to see successful edits reported by the Agent for this Session. The list includes restored history. Replacing one line shows +1 -1, with or without a final newline. Unchanged lines in the preview do not count toward the totals. If a patch has no changed lines, Chat skips the file and gives no warning. A successful edit reported with just a path still appears. Check the file on disk to confirm its current contents. After a live edit, Chat checks the affected open file. With 'autoread' enabled, Neovim refreshes a clean buffer. Chat warns you about unsaved changes and leaves them alone. Restoring history skips these checks.",
        context
      )
      append_prose(
        lines,
        "With Markdown highlighting enabled, tool rows start with four spaces so Markdown treats commands as literal code. Yanking a whole row includes those spaces. Tool rows show the first 100 characters of a long caption followed by an ellipsis. Chat and transcript captions display embedded NUL bytes as ␀. Put the cursor on a tool row in the current Chat and run :LouiselmInspectTool to see the full payload. For a single folded tool, za also reveals the full title. Transcript exports retain full titles.",
        context
      )
      append_prose(
        lines,
        "Markdown highlighting is enabled by default. The chat buffer keeps the louiselm-session filetype. Use :InspectTree to see the Markdown syntax tree.",
        context
      )
    end,
  },
  {
    title = "Permissions",
    tag = "louiselm-permissions",
    emit = function(lines, context)
      append_prose(
        lines,
        "Sessions ask a human to answer ACP permission requests by default. LouiseLM remembers lifetime choices for command/file operations, scoped to the configured Agent, exact adapter command and arguments, and Session workspace. Choices without a command or file scope, including sparse MCP approvals, are forwarded to the Agent without creating a local rule; the Agent owns their lifetime and persistence.",
        context
      )
      append_prose(
        lines,
        'A shell command sent as one string must match the whole text. A saved rule for that string covers only the same shell text. For an argument list, saved rules and auto-approve-scoped use an exact prefix of whole arguments. For example, ["git", "status"] also matches ["git", "status", "--short"]. A one-item argument list covers all arguments for that program. These rules apply to both allow and deny choices.',
        context
      )
      append_prose(
        lines,
        "A command for another directory or with extra settings, such as a separate argument field or sandbox override, has no local command scope. The default policy asks for a decision. The scoped policy denies requests outside its scopes.",
        context
      )
      append_prose(
        lines,
        "Review long commands in a scrollable window before choosing. With Snacks, every command uses that window. LouiseLM also shows the Agent's reason and reported mode when available. Press q or Esc to see the choices without answering. View request details opens the review again. Bypass Permissions mode may still require an upstream safety check.",
        context
      )
      append_prose(
        lines,
        "File rules compare resolved paths, including the existing parent folders of new files. Review one file edit at a time. If a request includes multiple edits, the review says it cannot preview them. Reject once or cancel and ask the Agent for separate edits.",
        context
      )
      append_prose(
        lines,
        "The diff compares the Agent's proposal with the file on disk. It warns about unsaved changes in an open buffer or a proposal that mixes LF and CRLF line endings. If you edit the buffer during review, check the warning before approving again. Approval sends your decision to the Agent, which writes the file.",
        context
      )
      append_prose(lines, "Use :LouiselmPermissions to inspect and revoke locally remembered decisions.", context)
    end,
  },
  {
    title = "Context and skills",
    tag = "louiselm-context",
    emit = function(lines, context)
      append_prose(
        lines,
        "To share personal rules, put profile_file = vim.env.HOME .. '/.config/louiselm/profile.md' in setup(). First create and review a nonempty Markdown file you own (mode 600) outside repositories, skill directories and exports. Keep project instructions in the project. Agents may send rules to their Providers and retain them in native histories. Leave out secrets.",
        context
      )
      append_prose(
        lines,
        "Setup creates only symbolic links in existing Agent directories. Default paths are ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md, ~/.config/opencode/AGENTS.md, ~/.copilot/copilot-instructions.md and ~/.grok/AGENTS.md. These also apply outside LouiseLM. Review existing files yourself before retrying setup. A Codex AGENTS.override.md can take priority.",
        context
      )
      append_prose(
        lines,
        "Run :checkhealth louiselm to inspect each Agent. Delivered means the link resolves to the private file. Changed by hand means another entry occupies that path. Unknown launches and missing targets show as not delivered. Edit the one file and try a fresh Session to verify uptake. To disable, omit profile_file, check each remaining link with readlink and use unlink on the verified link path only. LouiseLM never removes links.",
        context
      )
      append_prose(
        lines,
        "Type / at the start of the Chat prompt to see this Session's commands in Neovim's completion menu. Keep typing or use Ctrl-n to choose and Ctrl-y to accept. A slash command leaves staged context for the next ordinary prompt.",
        context
      )
      append_prose(
        lines,
        "Context commands stage items until you submit a prompt. :LouiselmMentionBuffer queues the current buffer path and :LouiselmDiagnostics queues its errors and warnings.",
        context
      )
      append_prose(
        lines,
        ":LouiselmPickFile [directory] searches in the background using ripgrep or Git ignore rules when available. Repeat the command or switch Sessions to cancel a running search. Once the picker opens, a choice queues only the path as text in the Session that opened it. Picking an image sends no image data.",
        context
      )
      append_prose(
        lines,
        "Each selection or group of diagnostics stays in one Markdown code block, even if it contains its own code fences. :LouiselmDiagnostics includes up to 50 errors and warnings. Each message ends on a complete UTF-8 character within 500 bytes.",
        context
      )
      append_prose(
        lines,
        "In Visual mode, <leader>ls queues the selected text for Chat. <leader>le captures the selection before asking for an Inline instruction. Both :LouiselmSendSelection and :LouiselmInline accept the Visual range that Neovim supplies when you type a colon. For Inline, select text with v or whole lines with V. Inline refuses a block selection (CTRL-V) and changes nothing.",
        context
      )
      append_prose(
        lines,
        "Inline replaces the selection only when the Agent finishes its reply. Press u once to undo the whole replacement. A cancelled, failed or incomplete reply leaves the selection alone. Adding or removing lines above the selection moves the target. If the selection changes or disappears, Inline warns you and skips the replacement. Select the text again to retry.",
        context
      )
      append_prose(
        lines,
        "In Normal mode, :LouiselmSendSelection uses the last selection in the current buffer. Inside Chat, these Normal mode commands for buffer paths, diagnostics and selections use the original source buffer. If it is no longer loaded, run the command from the desired file. :LouiselmInline uses the last selection in the current buffer. With no selection, it streams text at the cursor. :LouiselmCancel keeps the text already inserted there.",
        context
      )
      append_prose(
        lines,
        "Submitted context is folded above the user prompt. With the inject skills policy, open that fold with zo to see the skill-index resource type and URI. Its catalog body stays in a separate [body: skill-index] fold; use zo there to inspect it and zc to close it.",
        context
      )
      append_prose(
        lines,
        "Erase a [context: ...] label to remove a selection, file, buffer, diagnostics or skill from the next prompt. Before sending or adding another item, LouiseLM keeps only intact labels at the start. Edited fragments and labels quoted in your text stay ordinary text.",
        context
      )
      append_prose(
        lines,
        "If you erase one of two identical labels, LouiseLM sends nothing and lists the attachments. Choose which item to remove, check the prompt and send again. Editing the draft leaves the hidden skill catalog and already queued prompts intact.",
        context
      )
      append_prose(
        lines,
        "|louiselm-config-skills| decides where skills are discovered and who executes them.",
        context
      )
    end,
  },
  { title = "Default mappings", tag = "louiselm-mappings", emit = emit_mappings },
  { title = "Commands", tag = "louiselm-commands", emit = emit_commands },
  { title = "Configuration", tag = "louiselm-configuration", emit = emit_configuration },
  {
    title = "Optional capabilities",
    tag = "louiselm-optional-capabilities",
    emit = function(lines, context)
      append_prose(
        lines,
        "Attention, Beads, desktop capture and phone Session actions default to disabled. skills.policy defaults to off. Explicit native/inject choices and per-Agent overrides remain available. Installed tools, skill paths, tracker directories and credentials never enable integrations. Agent permission and YOLO choices are independent.",
        context
      )
      append_code(lines, {
        "-- Explicit opt-ins for an operator who wants every delivered integration:",
        "attention = { enabled = true },",
        "beads = { enabled = true },",
        "capture = { enabled = true },",
        "phone_control = { enabled = true },",
        'skills = { policy = "native", paths = {} },',
      })
      append_prose(
        lines,
        "These fields belong inside setup({...}). Run |:checkhealth| louiselm for setup guidance and readiness. It never installs dependencies, starts services, initializes Beads or pairs devices. Disabled commands explain the required setting. Close live Sessions and finish recording/ingestion before reconfiguring; retained data is never deleted by a toggle.",
        context
      )
      append_prose(
        lines,
        "Service choices belong in ~/.config/louiselm/capture.env: LOUISELM_ATTENTION_ENABLED, LOUISELM_RECEIVER_ENABLED, LOUISELM_TRANSCRIPTION_ENABLED and LOUISELM_PUSH_ENABLED each require true. Omission means false. Attention-only startup needs no microphone, receiver or cloud credentials.",
        context
      )
      append_prose(
        lines,
        "Manual installation and service setup are documented in capture-service/README.md in the plugin checkout. Desktop capture retains audio locally; transcription explicitly sends audio to the configured OpenAI API, and push uses separately configured Google credentials. The client cannot reconfigure a daemon shared by another editor.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmPhone to pair a phone and approve Read content for selected folders and Agents. Sessions are read-only by default. Voice notes, Captures and Attention work independently. To allow actions, enable |louiselm-config-phone-control-enabled| as shown above, approve Operate Sessions and authenticate on the phone.",
        context
      )
      append_prose(
        lines,
        "When phone actions are enabled, :checkhealth louiselm checks the configured capture.service command with phone-control verify-process --help, independently of desktop capture. The notification reports whether the help command succeeded. Send readiness is checked separately. See capture-service/README.md for manual helper updates.",
        context
      )
    end,
  },
  { title = "Session API", tag = "louiselm-api", emit = emit_api },
  {
    title = "Troubleshooting",
    tag = "louiselm-troubleshooting",
    emit = function(lines, context)
      append_prose(
        lines,
        "Run |:checkhealth| louiselm to validate configuration and local tool availability. Keep Session IDs, paths, chats, raw logs and private Forensics records out of public reports.",
        context
      )
      append_prose(
        lines,
        "Use :LouiselmBugReport to write the steps, expected result and actual result. Chat shows one hint below the latest error. A failed send can add the action Send message while the same chat stays focused and unchanged. No error text is added. The command also works without a chat. In review, Enter copies the displayed Markdown and opens the empty GitHub bug form. Press y to copy only or Esc to edit. After correcting a flagged line, review again. Pasting shares the text with GitHub. Create publishes the title and report.",
        context
      )
      append_prose(
        lines,
        "LouiseLM checks up to 64 KiB locally before copying. It looks for private key headers, token, password, secret and API key assignments, bearer credentials and the evidence_sources field of raw Forensics records. It also flags bare tokens starting with ghp_, github_pat_, glpat-, sk- or AKIA followed by at least 16 letters, digits, underscores or hyphens. It can miss private text. Check the report yourself. Manual copies, the public title and edits on GitHub bypass these checks.",
        context
      )
    end,
  },
}

---@param lines string[]
local function emit_contents(lines)
  lines[#lines + 1] = ""
  lines[#lines + 1] = Text.SECTION_RULE
  Text.append_heading(lines, "Contents", "louiselm-contents")
  lines[#lines + 1] = ""
  for index, section in ipairs(SECTIONS) do
    local left = string.format("  %d. %s ", index, section.title)
    lines[#lines + 1] = Text.align_columns(left, " |" .. section.tag .. "|", ".")
  end
end

---@param commands table<string, table>
---@return table<string, true>
local function command_tags(commands)
  local tags = {}
  for _, command in ipairs(documented_commands(commands)) do
    tags[":" .. command.name] = true
  end
  return tags
end

---Generate LouiseLM's human Vimdoc reference.
---
---Every `|link|` the document emits is checked against the tags it emits, so a
---cross-reference that would fail with `E149` is a generation error rather than
---something a reader discovers.
---@param schema louiselm.schema.Schema Normalized configuration schema.
---@param commands table<string, table> Registered user commands from `nvim_get_commands`.
---@param mappings louiselm.ui.KeymapDefault[] Default mappings from `louiselm.ui.keymaps`.
---@return string vimdoc Deterministic content for `doc/louiselm.txt`.
function M.generate(schema, commands, mappings)
  ---@type louiselm.docs.Context
  local context = {
    schema = schema,
    commands = commands,
    mappings = mappings,
    command_tags = command_tags(commands),
  }

  local lines = { "*louiselm.txt*  LouiseLM human reference", "" }
  emit_contents(lines)
  for _, section in ipairs(SECTIONS) do
    lines[#lines + 1] = ""
    lines[#lines + 1] = Text.SECTION_RULE
    Text.append_heading(lines, section.title, section.tag)
    section.emit(lines, context)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = MODELINE

  local document = table.concat(lines, "\n") .. "\n"
  local tags = {}
  for tag in document:gmatch("%*(%S-)%*") do
    tags[tag] = true
  end
  local dangling = Text.dangling_links(document, tags, M.EXTERNAL_TAGS)
  if #dangling > 0 then
    error("vimdoc links resolve to no tag: |" .. table.concat(dangling, "|, |") .. "|")
  end
  return document
end

return M
