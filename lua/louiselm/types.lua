---@class louiselm.Config
---@field agents? table<string, louiselm.ConfigAgentsValue> Named ACP agent processes.
---@field attention? louiselm.ConfigAttention Durable Attention integration; local Session status remains available independently.
---@field beads? louiselm.ConfigBeads Beads issue-inspector settings.
---@field capture? louiselm.ConfigCapture Durable speech-capture command settings.
---@field context? louiselm.ConfigContext Project-context injection settings.
---@field keymaps? boolean Install LouiseLM's global default keymaps; false disables them.
---@field mcp? louiselm.ConfigMcp MCP servers supplied to ACP Agents; the Agent owns server connections and tools.
---@field monthly_usage? string Configured Agent for an optional monthly usage report. Omit to disable. See :help louiselm-usage.
---@field phone_control? louiselm.ConfigPhoneControl Phone Session actions. Reading requires separate Read content approval.
---@field profile_file? string Absolute path to one private Markdown file of personal rules. Setup links it at supported Agents' native instruction paths. Omit to disable link creation. Existing links remain in effect.
---@field skills? louiselm.ConfigSkills Agent Skill discovery and injection settings.

---@class louiselm.ConfigAgentsValue
---@field args? string[] Arguments passed after the executable.
---@field auto? louiselm.ConfigAgentsValueAuto Opt in to submission-time Auto routing for this Agent with an explicit baseline pair. Omit to keep existing submission behavior.
---@field capabilities? string[] Capability tags this agent declares support for (e.g. "image-generation"), matched against `needs-capability:*` beads labels by the agent selecting work; louiselm does not read beads or route work itself.
---@field command string Executable to start.
---@field comparison_prices? table<string, louiselm.ConfigAgentsValueComparisonPricesValue> Estimate missing coding comparison costs by exact Model at report time. Invented example for one Model: { small = { currency = 'USD', unit = 1000000, uncached_input = 2, cached_input = 0.5, output = 6, source = 'invented' } }. Does not enable enrollment.
---@field delegation_defaults? louiselm.ConfigAgentsValueDelegationDefaults Child launch choices by declared task_phase. Explicit options win. Omitted choices inherit Agent settings.
---@field env? table<string, string> Environment variables passed to the process. LouiseLM reserves LOUISELM_AGENT_NAME and LOUISELM_SESSION_HANDLE for ACP launches.
---@field latest? louiselm.ConfigAgentsValueLatest Optional command that resolves the agent's latest available version, e.g. `npm view <pkg> version`; omission disables the staleness check.
---@field mcp_servers? string[] Ordered MCP server names replacing global defaults; omission inherits and an empty list disables LouiseLM-supplied MCP servers.
---@field provider string|louiselm.ConfigAgentsValueProviderOption2Item[]|louiselm.ConfigAgentsValueProviderOption3 Required access/quota service: a fixed name, exact typed option routes, or { option, prefixes } mapping literal prefixes of an advertised string option to services. Exactly one route or prefix must match before each prompt; display names never determine Provider.
---@field reader? louiselm.ConfigAgentsValueReader Standing permission for selected reads on the maintained ACP v1 adapter, including explicit whole-file analysis within the encoded input cap. Independent of Auto. Requires an approved comparison and eligible economics.
---@field share_delegated_process? boolean Allow compatible ordinary delegated workers to share this Agent's process. Enable only for Agents that support concurrent ACP Sessions and advertise session/close. Off by default.
---@field skills? louiselm.ConfigAgentsValueSkills Agent-specific Agent Skills policy override; paths remain global and the effective value is fixed when a session is created.
---@field terminal_output? boolean Request Codex ACP v1 shell output in :LouiselmInspectTool and transcript exports. Off by default. Review proxy logging first. Unredacted logs can retain complete output before the 64 KiB per command and 4 MiB per Session limits apply.
---@field transcript_layout? string Optional Provenance layout override for this Agent's historical transcripts: claude, codex, openai-compatible, or copilot; live chat transcripts need no configuration; omission searches all supported layouts.
---@field upgrade? string[]|string Optional upgrade executable and arguments (e.g. { 'npm', 'install', '-g', 'my-agent@latest' }), or a nonblank string explaining a manual update (e.g. 'Update and rebuild /path/to/checkout; global npm upgrades do not affect this copy.'). Displayed in outdated-Agent warnings, never executed. Only argv commands are shell-escaped and joined with && when every outdated Agent has one; manual instructions are never included in that command.
---@field version? louiselm.ConfigAgentsValueVersion Optional override for querying the installed version, verbatim (nothing is auto-appended). Use when `command args... --version` is not the right invocation, e.g. a subcommand-based CLI wrapped by a debug script.

---@class louiselm.ConfigAgentsValueAuto
---@field classifier? louiselm.ConfigAgentsValueAutoClassifier Separate from Reader. Approve one tool-less request within two seconds for unresolved Auto work with an eligible alternative. A main pin bypasses it. Omit for rules only.
---@field default? boolean New Sessions start in Auto unless false; false pins the current pair. Resumed Sessions retain their saved authority.
---@field effort? string Optional advertised thought-level value. Omit only when the Agent has no effort option.
---@field model string Advertised baseline Model value; checked against the live Session before each Auto submission.
---@field rules? table<string, louiselm.ConfigAgentsValueAutoRulesValue> Exact workload keys mapped to candidate pairs. Selection requires a matching approved comparison and comparable economics; explicit workload, selected Skill, then explicit phase resolve the key.

---@class louiselm.ConfigAgentsValueAutoClassifier
---@field disclosure string Set prompt_and_recent_messages to share prompt text, eligible workload names, supplied Skill and explicit phase, and bounded recent exchanges with the classifier Provider.
---@field limits louiselm.ConfigAgentsValueAutoClassifierLimits One classifier attempt per eligible submission. Cancellation can still incur charges.
---@field recent_turns number Maximum complete recent exchanges held in memory and disclosed (1 to 4).
---@field route louiselm.ConfigAgentsValueAutoClassifierRoute The single allowed worker route.

---@class louiselm.ConfigAgentsValueAutoClassifierLimits
---@field input_bytes number Maximum encoded worker prompt bytes (1 to 131072).
---@field max_tokens number Maximum upstream output tokens (1 to 8192).
---@field output_bytes number Maximum answer and thought bytes (1 to 65536).

---@class louiselm.ConfigAgentsValueAutoClassifierRoute
---@field agent string Configured worker Agent.
---@field model string Approved worker Model.
---@field model_option_id string Advertised Model option ID.
---@field options table<string, string|boolean> Complete advertised option values, including Model and effort when present.
---@field provider string Approved access Provider.

---@class louiselm.ConfigAgentsValueAutoRulesValue
---@field effort? string Candidate advertised thought level; omission requires no effort option.
---@field model string Candidate advertised Model value.
---@field policy_revision string Exact approved comparison policy revision.
---@field require_traits? string[] Configured Agent capabilities required for this rule; they never establish Model quality.

---@class louiselm.ConfigAgentsValueComparisonPricesValue
---@field cached_input number Price per unit of cache reads.
---@field currency string Three uppercase currency letters, as for reported costs.
---@field output number Price per unit of output.
---@field source string Price source shown with the estimate. Use public text only.
---@field uncached_input number Price per unit of fresh input, including cache writes.
---@field unit number Number of tokens per quoted price, for example 1000000.

---@class louiselm.ConfigAgentsValueDelegationDefaults
---@field design? louiselm.ConfigAgentsValueDelegationDefaultsDesign Defaults for delegated design tasks.
---@field implementation? louiselm.ConfigAgentsValueDelegationDefaultsImplementation Defaults for delegated implementation tasks.
---@field mechanical? louiselm.ConfigAgentsValueDelegationDefaultsMechanical Defaults for delegated mechanical tasks.
---@field planning? louiselm.ConfigAgentsValueDelegationDefaultsPlanning Defaults for delegated planning tasks.
---@field qa? louiselm.ConfigAgentsValueDelegationDefaultsQa Defaults for delegated qa tasks.
---@field review? louiselm.ConfigAgentsValueDelegationDefaultsReview Defaults for delegated review tasks.

---@class louiselm.ConfigAgentsValueDelegationDefaultsDesign
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.

---@class louiselm.ConfigAgentsValueDelegationDefaultsImplementation
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.
---@field trial_model? string Opt in to the bounded live coding comparison with this cheaper Model. Requires a distinct implementation Model. Omit to disable.

---@class louiselm.ConfigAgentsValueDelegationDefaultsMechanical
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.

---@class louiselm.ConfigAgentsValueDelegationDefaultsPlanning
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.

---@class louiselm.ConfigAgentsValueDelegationDefaultsQa
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.

---@class louiselm.ConfigAgentsValueDelegationDefaultsReview
---@field effort? string Advertised thought level for this Model.
---@field mode? string Advertised Agent access mode. LouiseLM permission policy is unchanged.
---@field model? string Advertised Model value, applied first.

---@class louiselm.ConfigAgentsValueLatest
---@field args? string[] Arguments passed after the executable.
---@field command string Executable that prints the latest available version.
---@field env? table<string, string> Environment variables passed to the process.

---@class louiselm.ConfigAgentsValueProviderOption2Item
---@field options table<string, string|boolean>
---@field provider string

---@class louiselm.ConfigAgentsValueProviderOption3
---@field option string Advertised string-valued option ID to match, not its display name.
---@field prefixes table<string, string> Nonempty literal, case-sensitive prefixes mapped to access/quota services. No regex or longest-match precedence; multiple matches are ambiguous even for the same service.

---@class louiselm.ConfigAgentsValueReader
---@field candidate louiselm.ConfigAgentsValueReaderCandidate The single allowed worker route.
---@field directories? string[] Absolute directory trees including future descendants. Omit trailing slashes.
---@field enabled? boolean Enable for new Sessions. Switching Reader off cancels the active job immediately.
---@field exclude? string[] Up to 64 absolute files or trees that always stay direct. Include sensitive files and all required references.
---@field limits louiselm.ConfigAgentsValueReaderLimits One attempt per read. Cancellation can still incur charges.
---@field min_bytes number Minimum complete read size in bytes.
---@field paths? string[] Exact absolute files, including later edits. Select 1 to 64 files and directories in total.
---@field policy_revision string Exact approved comparison policy revision.
---@field requests number Maximum jobs per main turn, including failures (1 to 64).
---@field skill? string Exact Skill name bound to this workload. Only a single selected Skill can match.
---@field workload string Approved reader workload ID. Each submission must explicitly match this ID or its bound Skill.

---@class louiselm.ConfigAgentsValueReaderCandidate
---@field agent string Configured worker Agent.
---@field model string Approved worker Model.
---@field model_option_id string Advertised Model option ID.
---@field options table<string, string|boolean> Complete advertised option values, including Model and effort when present.
---@field provider string Approved access Provider.

---@class louiselm.ConfigAgentsValueReaderLimits
---@field input_bytes number Maximum encoded worker prompt bytes (1 to 131072).
---@field max_tokens number Maximum upstream output tokens (1 to 8192).
---@field output_bytes number Maximum answer and thought bytes (1 to 65536).
---@field timeout_ms? number Total job deadline in milliseconds (1 to 30000).
---@field version? number Selected content contract version.

---@class louiselm.ConfigAgentsValueSkills
---@field policy string Override the global Agent Skills policy: native delegates to the adapter, inject uses LouiseLM discovery, and off disables automation; omission inherits the global policy.

---@class louiselm.ConfigAgentsValueVersion
---@field args? string[] Arguments passed after the executable.
---@field command string Executable that prints the installed version.
---@field env? table<string, string> Environment variables passed to the process.

---@class louiselm.ConfigAttention
---@field enabled? boolean Connect to the explicitly configured local Attention service; does not enable capture or delivery.

---@class louiselm.ConfigBeads
---@field enabled? boolean Enable Beads inspection of existing workspaces; never initialize a tracker.
---@field sibling_roots? string[] Directories globbed one level for a sibling `.beads/beads.db`, tried in order when the cursor is on a full issue ID belonging to a different workspace's prefix; empty disables cross-workspace lookup.

---@class louiselm.ConfigCapture
---@field enabled? boolean Enable desktop capture commands. Receiver, transcription and push require separate service opt-ins.
---@field recorder? string[] Recorder argv with one {output} placeholder.
---@field service? string[] Capture-service argv prefix.

---@class louiselm.ConfigContext
---@field instructions_file? string Attach an existing file as a resource_link on the first model prompt in a new chat. Relative paths use the Session workspace. Absolute paths apply across workspaces. Empty disables the link.

---@class louiselm.ConfigMcp
---@field default_servers? string[] Ordered server names inherited by ordinary Sessions unless their Agent overrides the selection; empty by default.
---@field servers? table<string, louiselm.ConfigMcpServersValue> Shared named server catalog; registering a server does not enable it.

---@class louiselm.ConfigMcpServersValue
---@field args? string[] Stdio arguments; omission uses an empty list.
---@field command? string Required for stdio: absolute executable path, as required by ACP v1.
---@field env? table<string, string> Stdio environment variables; omission uses an empty map. Values are never displayed in MCP inspection.
---@field headers? table<string, string> HTTP headers; omission uses an empty map. Values are never displayed in MCP inspection.
---@field type string Required transport: stdio or http (Streamable HTTP).
---@field url? string Required for http: absolute HTTP(S) Streamable HTTP endpoint.

---@class louiselm.ConfigPhoneControl
---@field enabled? boolean Allow phone actions by default. Set false to keep approved Session reads without allowing actions. Acting also requires Operate Sessions and authentication.

---@class louiselm.ConfigSkills
---@field paths? string[] Skill directories. Relative paths resolve in each Session workspace. Absolute paths are shared across workspaces.
---@field policy? string Default Agent Skills policy: native delegates to the adapter, inject uses LouiseLM discovery, and off disables automation.
