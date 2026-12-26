local Reader = require("louiselm.agent.reader")
local Policy = require("louiselm.skills.policy")
local Provider = require("louiselm.agent.provider")
local Routing = require("louiselm.routing.routing")
local Schema = require("louiselm.schema")
local MCP = require("louiselm.mcp")

---@class louiselm.session.ReaderPolicy
---@field enabled boolean
---@field paths string[]
---@field directories string[]
---@field exclude string[]
---@field min_bytes integer
---@field requests integer
---@field workload string Approved reader workload ID.
---@field skill? string Explicit Skill binding for this workload.
---@field policy_revision string
---@field candidate louiselm.routing.ComparisonRoute
---@field limits louiselm.session.SelectedContentLimits

---@class louiselm.routing.ClassifierPolicy
---@field disclosure "prompt_and_recent_messages"
---@field recent_turns integer
---@field route louiselm.routing.ComparisonRoute
---@field limits {input_bytes: integer, output_bytes: integer, max_tokens: integer}

---@class louiselm.routing.SelectionRule
---@field model string Candidate advertised Model.
---@field effort? string Candidate advertised thought level.
---@field policy_revision string Exact comparison policy version.
---@field require_traits? string[] Required configured Agent capabilities, never quality evidence.

---@class louiselm.agent.SkillConfig
---@field policy? louiselm.skills.Policy Agent-specific policy override.

---@class louiselm.agent.CommandCheck
---@field command string Executable that prints a version.
---@field args string[] Arguments passed after the command, verbatim (nothing is auto-appended).
---@field env? table<string, string> Environment variables for the process.

---@class louiselm.agent.Definition
---@field command string Executable to start.
---@field args string[] Arguments passed after the command.
---@field provider louiselm.agent.Provider Explicit access/quota service, exact option routes, or literal option prefixes; required before prompting.
---@field comparison_prices? table<string, louiselm.ConfigAgentsValueComparisonPricesValue> Report-only estimates by Model.
---@field delegation_defaults? table<string, louiselm.agent.DelegationDefaults> Configured child launch choices by task phase.
---@field reader? louiselm.session.ReaderPolicy
---@field auto? { model: string, effort?: string, default?: boolean, classifier?: louiselm.routing.ClassifierPolicy, rules?: table<string, louiselm.routing.SelectionRule> } Baseline pair and qualified rules; new Sessions default to Auto unless default=false. Resumed choices are retained.
---@field env? table<string, string> Environment variables for the process. ACP launches reserve LOUISELM_AGENT_NAME and LOUISELM_SESSION_HANDLE.
---@field options? table<string, unknown> Agent-specific options. `options._meta`, when present, is threaded
---verbatim into the ACP `session/new`/`session/load` request params (e.g. Claude's
---`{ claudeCode = { options = { thinking = { type = "adaptive" } } } }`).
---@field capabilities? string[] Declared Agent traits, matched against `needs-capability:*` beads labels by the Agent selecting work and explicit Auto rule constraints by LouiseLM. Never Model-quality evidence; LouiseLM does not read Beads or choose work.
---@field transcript_layout? string Optional Provenance integration for locating this Agent's historical transcripts on disk; live chat transcripts need no configuration.
---Setting this to `"claude"` also defaults the ACP session to request summarized thinking display
---(`_meta.claudeCode.options.thinking = { type = "adaptive", display = "summarized" }`) unless
---`options._meta.claudeCode.options.thinking` is already set: recent Claude models default to
---`display = "omitted"`, which streams signature-only reasoning with no visible `[thinking]` text.
---Summarized display trades a small amount of extra streaming latency for a visible reasoning trace.
---@field skills? louiselm.agent.SkillConfig Effective Agent Skills policy after normalization.
---@field mcp_servers? string[] Ordered MCP catalog names; omission inherits global defaults and an empty list disables LouiseLM-supplied servers.
---@field terminal_output? boolean Request bounded Codex ACP v1 shell output for the tool inspector and transcript. Off by default.
---@field share_delegated_process? boolean Allow compatible ordinary delegated workers to share a process when this Agent supports concurrent ACP Sessions and advertises session/close. Off by default.
---@field version? louiselm.agent.CommandCheck Optional override for querying the installed version, when `command args... --version` is not the right invocation (e.g. a subcommand-based CLI).
---@field latest? louiselm.agent.CommandCheck Optional command that resolves the latest available version.
---@field upgrade? string[]|string Upgrade executable and arguments, or nonblank manual update instructions. Displayed only, never executed by LouiseLM; only argv can join the combined upgrade command.

---@alias louiselm.agent.ConfigErrorType "unknown_key"|"wrong_type"|"missing_required"|"invalid_value"

---@class louiselm.agent.ConfigError
---@field path string Configuration path containing the error.
---@field type louiselm.agent.ConfigErrorType
---@field expected? string Expected type or shape.
---@field got? string Received Lua type.
---@field message string Human-readable failure.

---@alias louiselm.agent.Definitions table<string, louiselm.agent.Definition>

local M = {}

local allowed_keys = {
  args = true,
  auto = true,
  comparison_prices = true,
  delegation_defaults = true,
  reader = true,
  capabilities = true,
  command = true,
  env = true,
  latest = true,
  mcp_servers = true,
  options = true,
  provider = true,
  terminal_output = true,
  share_delegated_process = true,
  skills = true,
  transcript_layout = true,
  upgrade = true,
  version = true,
}

local command_check_allowed_keys = {
  args = true,
  command = true,
  env = true,
}

---@type table<"unknown_key"|"wrong_type"|"missing_required"|"validation_failed", louiselm.agent.ConfigErrorType>
local provider_error_types = {
  unknown_key = "unknown_key",
  wrong_type = "wrong_type",
  missing_required = "missing_required",
  validation_failed = "invalid_value",
}

---@param value unknown
---@return string
local function value_type(value)
  return type(value)
end

---@param path string
---@param key string
---@return string
local function child_path(path, key)
  return path .. "." .. key
end

---@param path string
---@param index integer
---@return string
local function item_path(path, index)
  return path .. "[" .. index .. "]"
end

---@param value table
---@return unknown[] keys
local function sorted_keys(value)
  local keys = {}
  for key in pairs(value) do
    keys[#keys + 1] = key
  end
  table.sort(keys, function(left, right)
    return tostring(left) < tostring(right)
  end)
  return keys
end

---@param value table
---@param path string
---@return integer length
---@return boolean dense
local function sequence_length(value, path)
  local length = 0
  while value[length + 1] ~= nil do
    length = length + 1
  end

  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 or key > length then
      return 0, false
    end
  end
  return length, true
end

---@param errors louiselm.agent.ConfigError[]
---@param path string
---@param error_type louiselm.agent.ConfigErrorType
---@param message string
---@param expected? string
---@param got? string
local function add_error(errors, path, error_type, message, expected, got)
  errors[#errors + 1] = {
    path = path,
    type = error_type,
    message = message,
    expected = expected,
    got = got,
  }
end

---@param value table
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@return string[]? args
local function copy_args(value, path, errors)
  local length, dense = sequence_length(value, path)
  if not dense then
    add_error(errors, path, "invalid_value", "must be a dense array of strings", "string[]", "table")
    return nil
  end

  local args = {}
  for index = 1, length do
    local argument = value[index]
    if type(argument) ~= "string" then
      add_error(
        errors,
        item_path(path, index),
        "wrong_type",
        string.format("expected string, got %s", value_type(argument)),
        "string",
        value_type(argument)
      )
    else
      args[index] = argument
    end
  end
  return args
end

---@param value table
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@return string[]? capabilities
local function copy_capabilities(value, path, errors)
  local length, dense = sequence_length(value, path)
  if not dense then
    add_error(errors, path, "invalid_value", "must be a dense array of non-empty strings", "string[]", "table")
    return nil
  end

  local capabilities = {}
  for index = 1, length do
    local capability = value[index]
    if type(capability) ~= "string" or capability == "" then
      add_error(
        errors,
        item_path(path, index),
        "invalid_value",
        string.format("expected non-empty string, got %s", value_type(capability)),
        "string",
        value_type(capability)
      )
    else
      capabilities[index] = capability
    end
  end
  return capabilities
end

---@param value table
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@return table<string, string>? env
local function copy_env(value, path, errors)
  local env = {}
  for _, key in ipairs(sorted_keys(value)) do
    local variable = value[key]
    if type(key) ~= "string" or key == "" then
      add_error(errors, path, "invalid_value", "environment keys must be non-empty strings")
    elseif type(variable) ~= "string" then
      add_error(
        errors,
        child_path(path, key),
        "wrong_type",
        string.format("expected string, got %s", value_type(variable)),
        "string",
        value_type(variable)
      )
    else
      env[key] = variable
    end
  end
  return env
end

---@param value table
---@return table<string, unknown>
local function copy_options(value)
  local options = {}
  for key, option in pairs(value) do
    options[key] = option
  end
  return options
end

---@param value table
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@return louiselm.agent.CommandCheck fields
local function parse_process_fields(value, path, errors)
  local command = value.command
  if command == nil then
    add_error(errors, child_path(path, "command"), "missing_required", "required command is missing", "string", "nil")
  elseif type(command) ~= "string" then
    add_error(
      errors,
      child_path(path, "command"),
      "wrong_type",
      "expected string, got " .. value_type(command),
      "string",
      value_type(command)
    )
  elseif command == "" then
    add_error(errors, child_path(path, "command"), "invalid_value", "command must be a non-empty string")
  end

  local args = {}
  if value.args ~= nil then
    if type(value.args) ~= "table" then
      add_error(
        errors,
        child_path(path, "args"),
        "wrong_type",
        "expected table, got " .. value_type(value.args),
        "string[]",
        value_type(value.args)
      )
    else
      args = copy_args(value.args, child_path(path, "args"), errors) or {}
    end
  end

  local env
  if value.env ~= nil then
    if type(value.env) ~= "table" then
      add_error(
        errors,
        child_path(path, "env"),
        "wrong_type",
        "expected table, got " .. value_type(value.env),
        "table<string, string>",
        value_type(value.env)
      )
    else
      env = copy_env(value.env, child_path(path, "env"), errors)
    end
  end

  return { command = command, args = args, env = env }
end

---@param value unknown
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@return louiselm.agent.CommandCheck? check
local function parse_command_check(value, path, errors)
  if type(value) ~= "table" then
    add_error(errors, path, "wrong_type", "expected table, got " .. value_type(value), "table", value_type(value))
    return nil
  end

  for _, key in ipairs(sorted_keys(value)) do
    if type(key) ~= "string" or not command_check_allowed_keys[key] then
      add_error(errors, child_path(path, tostring(key)), "unknown_key", "unknown version-check configuration key")
    end
  end
  return parse_process_fields(value, path, errors)
end

---@param value unknown
---@param path string
---@param errors louiselm.agent.ConfigError[]
---@param default_policy louiselm.skills.Policy
---@return louiselm.skills.Policy policy
local function skill_policy(value, path, errors, default_policy)
  if value == nil then
    return default_policy
  end
  if type(value) ~= "table" then
    add_error(errors, path, "wrong_type", "expected table, got " .. value_type(value), "table", value_type(value))
    return default_policy
  end

  for _, key in ipairs(sorted_keys(value)) do
    if key ~= "policy" then
      add_error(errors, child_path(path, tostring(key)), "unknown_key", "unknown agent skills configuration key")
    end
  end
  if value.policy == nil then
    add_error(errors, child_path(path, "policy"), "missing_required", "agent skills policy override is missing")
    return default_policy
  end
  local normalized, policy_error = Policy.normalize(value.policy)
  if normalized == nil then
    add_error(errors, child_path(path, "policy"), "invalid_value", policy_error or "invalid skills policy")
    return default_policy
  end
  return normalized
end

---@param definitions unknown
---@param default_skills_policy? unknown Global Agent Skills policy inherited by agents without an override.
---@return louiselm.agent.Definitions? normalized
---@return louiselm.agent.ConfigError[] errors
function M.normalize(definitions, default_skills_policy)
  local errors = {}
  local default_policy, policy_error = Policy.normalize(default_skills_policy)
  if default_policy == nil then
    add_error(errors, "skills.policy", "invalid_value", policy_error or "invalid skills policy")
    default_policy = "off"
  end
  if type(definitions) ~= "table" then
    add_error(
      errors,
      "agents",
      "wrong_type",
      "expected table, got " .. value_type(definitions),
      "table",
      value_type(definitions)
    )
    return nil, errors
  end

  local normalized = {}
  for _, name in ipairs(sorted_keys(definitions)) do
    local definition = definitions[name]
    local path = "agents." .. tostring(name)
    if type(name) ~= "string" or name == "" then
      add_error(errors, path, "invalid_value", "agent names must be non-empty strings")
    elseif type(definition) ~= "table" then
      add_error(
        errors,
        path,
        "wrong_type",
        "expected table, got " .. value_type(definition),
        "table",
        value_type(definition)
      )
    else
      for _, key in ipairs(sorted_keys(definition)) do
        if type(key) ~= "string" or not allowed_keys[key] then
          add_error(errors, child_path(path, tostring(key)), "unknown_key", "unknown agent configuration key")
        end
      end

      local process = parse_process_fields(definition, path, errors)
      local provider, provider_errors = Provider.normalize(definition.provider)
      for _, provider_error in ipairs(provider_errors) do
        add_error(
          errors,
          child_path(path, provider_error.path),
          provider_error_types[provider_error.type],
          provider_error.message or "configure provider as a service name, exact option routes, or option prefixes",
          provider_error.expected,
          provider_error.got
        )
      end

      local options
      if definition.options ~= nil then
        if type(definition.options) ~= "table" then
          add_error(
            errors,
            child_path(path, "options"),
            "wrong_type",
            "expected table, got " .. value_type(definition.options),
            "table",
            value_type(definition.options)
          )
        else
          options = copy_options(definition.options)
        end
      end

      local capabilities
      if definition.capabilities ~= nil then
        if type(definition.capabilities) ~= "table" then
          add_error(
            errors,
            child_path(path, "capabilities"),
            "wrong_type",
            "expected table, got " .. value_type(definition.capabilities),
            "string[]",
            value_type(definition.capabilities)
          )
        else
          capabilities = copy_capabilities(definition.capabilities, child_path(path, "capabilities"), errors)
        end
      end

      local defaults, prices
      if definition.delegation_defaults ~= nil or definition.comparison_prices ~= nil then
        local problems = Schema.validate(require("louiselm.agent.delegation").schema, {
          delegation_defaults = definition.delegation_defaults,
          comparison_prices = definition.comparison_prices,
        })
        for _, problem in ipairs(problems) do
          add_error(
            errors,
            child_path(path, problem.path),
            provider_error_types[problem.type],
            problem.message or "invalid delegation setting",
            problem.expected,
            problem.got
          )
        end
        if #problems == 0 then
          defaults = definition.delegation_defaults and {}
          for phase, choices in pairs(definition.delegation_defaults or {}) do
            defaults[phase] = copy_options(choices)
          end
          prices = definition.comparison_prices and {}
          for model, price in pairs(definition.comparison_prices or {}) do
            prices[model] = copy_options(price)
          end
        end
      end

      local reader
      if definition.reader ~= nil then
        local problems = Schema.validate(Reader.schema, { reader = definition.reader })
        for _, problem in ipairs(problems) do
          add_error(
            errors,
            child_path(path, problem.path),
            provider_error_types[problem.type],
            problem.message or "invalid reader setting",
            problem.expected,
            problem.got
          )
        end
        if #problems == 0 then
          reader = copy_options(definition.reader)
          reader.enabled = reader.enabled == true
          reader.paths = copy_options(reader.paths or {})
          reader.directories = copy_options(reader.directories or {})
          reader.exclude = copy_options(reader.exclude or {})
          reader.candidate = copy_options(reader.candidate)
          reader.candidate.options = copy_options(reader.candidate.options)
          reader.limits = copy_options(reader.limits)
          reader.limits.version = 1
          reader.limits.timeout_ms = reader.limits.timeout_ms or 30000
        end
      end

      local mcp_servers
      if definition.mcp_servers ~= nil then
        local selection_errors = Schema.validate(MCP.selection_schema, { mcp_servers = definition.mcp_servers })
        for _, selection_error in ipairs(selection_errors) do
          add_error(
            errors,
            child_path(path, selection_error.path),
            provider_error_types[selection_error.type],
            selection_error.message or "must be a dense array of unique MCP server names",
            selection_error.expected,
            selection_error.got
          )
        end
        if #selection_errors == 0 then
          mcp_servers = {}
          for index, server_name in ipairs(definition.mcp_servers) do
            mcp_servers[index] = server_name
          end
        end
      end

      for _, key in ipairs({ "share_delegated_process", "terminal_output" }) do
        if definition[key] ~= nil and type(definition[key]) ~= "boolean" then
          add_error(
            errors,
            child_path(path, key),
            "wrong_type",
            "must be a boolean",
            "boolean",
            value_type(definition[key])
          )
        end
      end

      local auto
      if definition.auto ~= nil then
        local auto_path = child_path(path, "auto")
        if type(definition.auto) ~= "table" then
          add_error(errors, auto_path, "wrong_type", "expected table", "table", value_type(definition.auto))
        else
          auto = {}
          for _, key in ipairs(sorted_keys(definition.auto)) do
            local value = definition.auto[key]
            if key == "default" then
              if type(value) ~= "boolean" then
                add_error(
                  errors,
                  child_path(auto_path, key),
                  "wrong_type",
                  "must be a boolean",
                  "boolean",
                  value_type(value)
                )
              else
                auto.default = value
              end
            elseif key == "classifier" then
              local problems = Schema.validate(require("louiselm.agent.helper").schema, { classifier = value })
              for _, problem in ipairs(problems) do
                add_error(
                  errors,
                  child_path(auto_path, problem.path),
                  provider_error_types[problem.type],
                  problem.message or "invalid classifier setting",
                  problem.expected,
                  problem.got
                )
              end
              if #problems == 0 then
                local owned = copy_options(value)
                owned.route = copy_options(value.route)
                owned.route.options = copy_options(value.route.options)
                owned.limits = copy_options(value.limits)
                auto.classifier = owned
              end
            elseif key == "rules" then
              local rule_errors = Schema.validate(Routing.rules_schema, { rules = value })
              for _, rule_error in ipairs(rule_errors) do
                add_error(
                  errors,
                  child_path(auto_path, rule_error.path),
                  provider_error_types[rule_error.type],
                  rule_error.message or "invalid routing rule",
                  rule_error.expected,
                  rule_error.got
                )
              end
              if #rule_errors == 0 then
                auto.rules = {}
                for workload, rule in pairs(value) do
                  local owned = { model = rule.model, effort = rule.effort, policy_revision = rule.policy_revision }
                  if rule.require_traits ~= nil then
                    owned.require_traits = {}
                    for index, trait in ipairs(rule.require_traits) do
                      owned.require_traits[index] = trait
                    end
                  end
                  auto.rules[workload] = owned
                end
              end
            elseif key ~= "model" and key ~= "effort" then
              add_error(errors, child_path(auto_path, tostring(key)), "unknown_key", "unknown Auto baseline key")
            elseif type(value) ~= "string" or value == "" then
              add_error(errors, child_path(auto_path, key), "invalid_value", "must be a non-empty advertised value")
            else
              auto[key] = value
            end
          end
          if definition.auto.model == nil then
            add_error(errors, child_path(auto_path, "model"), "missing_required", "baseline Model is required")
          end
        end
      end

      local transcript_layout = definition.transcript_layout
      if transcript_layout ~= nil then
        if type(transcript_layout) ~= "string" then
          add_error(
            errors,
            child_path(path, "transcript_layout"),
            "wrong_type",
            "expected string, got " .. value_type(transcript_layout),
            "string",
            value_type(transcript_layout)
          )
        elseif transcript_layout == "" then
          transcript_layout = nil
        end
      end

      local effective_skill_policy = skill_policy(definition.skills, child_path(path, "skills"), errors, default_policy)
      local latest
      if definition.latest ~= nil then
        latest = parse_command_check(definition.latest, child_path(path, "latest"), errors)
      end
      local version
      if definition.version ~= nil then
        version = parse_command_check(definition.version, child_path(path, "version"), errors)
      end
      local upgrade
      if definition.upgrade ~= nil then
        local upgrade_path = child_path(path, "upgrade")
        if type(definition.upgrade) == "string" then
          if definition.upgrade:match("%S") == nil then
            add_error(errors, upgrade_path, "invalid_value", "manual upgrade instructions must not be blank")
          else
            upgrade = definition.upgrade
          end
        elseif type(definition.upgrade) ~= "table" then
          add_error(
            errors,
            upgrade_path,
            "wrong_type",
            "must be an executable and arguments array or manual update instructions",
            "string[]|string",
            value_type(definition.upgrade)
          )
        else
          upgrade = copy_args(definition.upgrade, upgrade_path, errors)
          if upgrade ~= nil and (#upgrade == 0 or upgrade[1] == "") then
            add_error(errors, upgrade_path, "invalid_value", "must start with an upgrade executable")
          end
        end
      end
      normalized[name] = {
        command = process.command,
        provider = provider,
        auto = auto,
        comparison_prices = prices,
        delegation_defaults = defaults,
        reader = reader,
        args = process.args,
        env = process.env,
        options = options,
        capabilities = capabilities,
        mcp_servers = mcp_servers,
        share_delegated_process = definition.share_delegated_process,
        terminal_output = definition.terminal_output,
        transcript_layout = transcript_layout,
        skills = { policy = effective_skill_policy },
        latest = latest,
        version = version,
        upgrade = upgrade,
      }
    end
  end

  table.sort(errors, function(left, right)
    if left.path == right.path then
      return left.type < right.type
    end
    return left.path < right.path
  end)

  if #errors > 0 then
    return nil, errors
  end
  return normalized, errors
end

return M
