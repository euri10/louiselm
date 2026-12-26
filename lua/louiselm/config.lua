local Schema = require("louiselm.schema")
local Provider = require("louiselm.agent.provider")
local Routing = require("louiselm.routing.routing")
local MCP = require("louiselm.mcp")

local M = {}

local function valid_recorder(value)
  if #value == 0 or value[1] == "" then
    return false, "must start with a recorder executable"
  end
  local placeholders = 0
  for _, argument in ipairs(value) do
    if argument == "{output}" then
      placeholders = placeholders + 1
    end
  end
  return placeholders == 1, "must contain {output} exactly once"
end

local function valid_service(value)
  return #value > 0 and value[1] ~= "", "must start with the louiselm-capture executable"
end

local function valid_upgrade(value)
  return #value > 0 and value[1] ~= "", "must start with an upgrade executable"
end

local function valid_skill_policy(value)
  local valid = value == "native" or value == "inject" or value == "off"
  return valid, "must be one of: native, inject, off"
end

local function valid_capability(value)
  return value ~= "", "must be a non-empty string"
end

M.schema = assert(Schema.define({
  agents = {
    type = "map-of",
    default = {},
    description = "Named ACP agent processes.",
    items = {
      type = "table",
      fields = {
        command = { type = "string", description = "Executable to start." },
        provider = Provider.schema.fields.provider,
        mcp_servers = MCP.selection_schema.fields.mcp_servers,
        terminal_output = {
          type = "boolean",
          optional = true,
          description = "Request Codex ACP v1 shell output in :LouiselmInspectTool and transcript exports. Off by default. Review proxy logging first. Unredacted logs can retain complete output before the 64 KiB per command and 4 MiB per Session limits apply.",
        },
        share_delegated_process = {
          type = "boolean",
          optional = true,
          description = "Allow compatible ordinary delegated workers to share this Agent's process. Enable only for Agents that support concurrent ACP Sessions and advertise session/close. Off by default.",
        },
        comparison_prices = require("louiselm.agent.delegation").schema.fields.comparison_prices,
        delegation_defaults = require("louiselm.agent.delegation").schema.fields.delegation_defaults,
        reader = require("louiselm.agent.reader").schema.fields.reader,
        auto = {
          type = "table",
          optional = true,
          description = "Opt in to submission-time Auto routing for this Agent with an explicit baseline pair. Omit to keep existing submission behavior.",
          fields = {
            default = {
              type = "boolean",
              optional = true,
              description = "New Sessions start in Auto unless false; false pins the current pair. Resumed Sessions retain their saved authority.",
            },
            classifier = require("louiselm.agent.helper").schema.fields.classifier,
            rules = Routing.rules_schema.fields.rules,
            model = {
              type = "string",
              description = "Advertised baseline Model value; checked against the live Session before each Auto submission.",
            },
            effort = {
              type = "string",
              optional = true,
              description = "Optional advertised thought-level value. Omit only when the Agent has no effort option.",
            },
          },
        },
        args = {
          type = "array-of",
          items = "string",
          default = {},
          description = "Arguments passed after the executable.",
        },
        env = {
          type = "map-of",
          items = "string",
          default = {},
          description = "Environment variables passed to the process. LouiseLM reserves LOUISELM_AGENT_NAME and LOUISELM_SESSION_HANDLE for ACP launches.",
        },
        capabilities = {
          type = "array-of",
          items = { type = "string", validator = valid_capability },
          default = {},
          description = 'Capability tags this agent declares support for (e.g. "image-generation"), matched against `needs-capability:*` beads labels by the agent selecting work; louiselm does not read beads or route work itself.',
        },
        transcript_layout = {
          type = "string",
          default = "",
          description = "Optional Provenance layout override for this Agent's historical transcripts: claude, codex, openai-compatible, or copilot; live chat transcripts need no configuration; omission searches all supported layouts.",
        },
        skills = {
          type = "table",
          default = {},
          description = "Agent-specific Agent Skills policy override; paths remain global and the effective value is fixed when a session is created.",
          fields = {
            policy = {
              type = "string",
              validator = valid_skill_policy,
              description = "Override the global Agent Skills policy: native delegates to the adapter, inject uses LouiseLM discovery, and off disables automation; omission inherits the global policy.",
            },
          },
        },
        upgrade = {
          type = "one-of",
          default = {},
          options = {
            { type = "array-of", items = "string", validator = valid_upgrade },
            {
              type = "string",
              validator = function(value)
                return value:match("%S") ~= nil, "manual upgrade instructions must not be blank"
              end,
            },
          },
          description = "Optional upgrade executable and arguments (e.g. { 'npm', 'install', '-g', 'my-agent@latest' }), or a nonblank string explaining a manual update (e.g. 'Update and rebuild /path/to/checkout; global npm upgrades do not affect this copy.'). Displayed in outdated-Agent warnings, never executed. Only argv commands are shell-escaped and joined with && when every outdated Agent has one; manual instructions are never included in that command.",
        },
        latest = {
          type = "table",
          default = {},
          description = "Optional command that resolves the agent's latest available version, e.g. `npm view <pkg> version`; omission disables the staleness check.",
          fields = {
            command = {
              type = "string",
              description = "Executable that prints the latest available version.",
            },
            args = {
              type = "array-of",
              items = "string",
              default = {},
              description = "Arguments passed after the executable.",
            },
            env = {
              type = "map-of",
              items = "string",
              default = {},
              description = "Environment variables passed to the process.",
            },
          },
        },
        version = {
          type = "table",
          default = {},
          description = "Optional override for querying the installed version, verbatim (nothing is auto-appended). Use when `command args... --version` is not the right invocation, e.g. a subcommand-based CLI wrapped by a debug script.",
          fields = {
            command = {
              type = "string",
              description = "Executable that prints the installed version.",
            },
            args = {
              type = "array-of",
              items = "string",
              default = {},
              description = "Arguments passed after the executable.",
            },
            env = {
              type = "map-of",
              items = "string",
              default = {},
              description = "Environment variables passed to the process.",
            },
          },
        },
      },
    },
  },
  mcp = MCP.schema.fields.mcp,
  profile_file = {
    type = "string",
    optional = true,
    description = "Absolute path to one private Markdown file of personal rules. Setup links it at supported Agents' native instruction paths. Omit to disable link creation. Existing links remain in effect.",
    validator = function(value)
      return value:match("^/.") ~= nil and not value:find("%c"), "use an absolute file path without control characters"
    end,
  },
  skills = {
    type = "table",
    default = {},
    description = "Agent Skill discovery and injection settings.",
    fields = {
      paths = {
        type = "array-of",
        items = "string",
        default = {},
        description = "Skill directories. Relative paths resolve in each Session workspace. Absolute paths are shared across workspaces.",
      },
      policy = {
        type = "string",
        default = "off",
        validator = valid_skill_policy,
        description = "Default Agent Skills policy: native delegates to the adapter, inject uses LouiseLM discovery, and off disables automation.",
      },
    },
  },
  context = {
    type = "table",
    default = {},
    description = "Project-context injection settings.",
    fields = {
      instructions_file = {
        type = "string",
        default = "",
        description = "Attach an existing file as a resource_link on the first model prompt in a new chat. Relative paths use the Session workspace. Absolute paths apply across workspaces. Empty disables the link.",
      },
    },
  },
  monthly_usage = {
    type = "string",
    optional = true,
    validator = function(value)
      return #value > 0 and #value <= 128 and not value:find("%c"), "use an Agent name of 1 to 128 bytes on one line"
    end,
    description = "Configured Agent for an optional monthly usage report. Omit to disable. See :help louiselm-usage.",
  },
  keymaps = {
    type = "boolean",
    default = true,
    description = "Install LouiseLM's global default keymaps; false disables them.",
  },
  beads = {
    type = "table",
    default = {},
    description = "Beads issue-inspector settings.",
    fields = {
      enabled = {
        type = "boolean",
        default = false,
        description = "Enable Beads inspection of existing workspaces; never initialize a tracker.",
      },
      sibling_roots = {
        type = "array-of",
        items = "string",
        default = {},
        description = "Directories globbed one level for a sibling `.beads/beads.db`, tried in order when the cursor is on a full issue ID belonging to a different workspace's prefix; empty disables cross-workspace lookup.",
      },
    },
  },
  capture = {
    type = "table",
    default = {},
    description = "Durable speech-capture command settings.",
    fields = {
      enabled = {
        type = "boolean",
        default = false,
        description = "Enable desktop capture commands. Receiver, transcription and push require separate service opt-ins.",
      },
      recorder = {
        type = "array-of",
        items = "string",
        default = { "pw-record", "{output}" },
        validator = valid_recorder,
        description = "Recorder argv with one {output} placeholder.",
      },
      service = {
        type = "array-of",
        items = "string",
        default = { "louiselm-capture" },
        validator = valid_service,
        description = "Capture-service argv prefix.",
      },
    },
  },
  attention = {
    type = "table",
    default = {},
    description = "Durable Attention integration; local Session status remains available independently.",
    fields = {
      enabled = {
        type = "boolean",
        default = false,
        description = "Connect to the explicitly configured local Attention service; does not enable capture or delivery.",
      },
    },
  },
  phone_control = {
    type = "table",
    default = {},
    description = "Phone Session actions. Reading requires separate Read content approval.",
    fields = {
      enabled = {
        type = "boolean",
        optional = true,
        description = "Allow phone actions by default. Set false to keep approved Session reads without allowing actions. Acting also requires Operate Sessions and authentication.",
      },
    },
  },
}))

---Read one explicit optional integration choice from validated configuration.
---@param config? table Validated user configuration; never mutated.
---@param name "attention"|"beads"|"capture"|"phone_control"
---@return boolean enabled Phone actions are enabled by default; other integrations require explicit enablement.
function M.enabled(config, name)
  if name == "phone_control" then
    return config ~= nil and (type(config.phone_control) ~= "table" or config.phone_control.enabled ~= false)
  end
  return config ~= nil and type(config[name]) == "table" and config[name].enabled == true
end

---Whether any configured Agent explicitly enables LouiseLM skill invocation.
---@param config? table Validated user configuration; never mutated.
---@return boolean enabled Includes per-Agent overrides of the global off default.
function M.skills_enabled(config)
  config = config or {}
  local policy = config.skills and config.skills.policy or "off"
  local agents = config.agents or {}
  if next(agents) == nil then
    return policy ~= "off"
  end
  for _, agent in pairs(agents) do
    if (agent.skills and agent.skills.policy or policy) ~= "off" then
      return true
    end
  end
  return false
end

return M
