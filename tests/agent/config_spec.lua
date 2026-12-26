local MiniTest = require("mini.test")
local Config = require("louiselm.agent.config")

local T = MiniTest.new_set()

T["validate"] = MiniTest.new_set()

T["validate"]["terminal output requires an explicit boolean in setup and headless APIs"] = function()
  local agents = { worker = { command = "agent", provider = "test-service", terminal_output = "true" } }
  local definitions, errors = Config.normalize(agents)
  MiniTest.expect.equality(definitions, nil)
  local schema = require("louiselm.config").schema
  for _, issues in ipairs({ errors, require("louiselm.schema").validate(schema, { agents = agents }) }) do
    MiniTest.expect.equality(issues[1].path, "agents.worker.terminal_output")
    MiniTest.expect.equality(issues[1].type, "wrong_type")
  end
  agents.worker.terminal_output = true
  MiniTest.expect.equality(require("louiselm.schema").validate(schema, { agents = agents }), {})
end

T["validate"]["sharing a delegated process requires a per-Agent opt-in"] = function()
  local agents = {
    plain = { command = "agent", provider = "test-service" },
    separate = { command = "agent", provider = "test-service", share_delegated_process = false },
    shared = { command = "agent", provider = "test-service", share_delegated_process = true },
  }
  local Schema = require("louiselm.schema")
  MiniTest.expect.equality(Schema.validate(require("louiselm.config").schema, { agents = agents }), {})
  local definitions, errors = Config.normalize(agents)
  MiniTest.expect.equality(errors, {})
  assert(definitions)
  MiniTest.expect.equality(definitions.plain.share_delegated_process, nil)
  MiniTest.expect.equality(definitions.separate.share_delegated_process, false)
  MiniTest.expect.equality(definitions.shared.share_delegated_process, true)
  MiniTest.expect.equality(agents.plain.share_delegated_process, nil)
end

T["validate"]["setup and headless Agent configuration reject non-boolean delegated process sharing"] = function()
  local Schema = require("louiselm.schema")
  local schema = require("louiselm.config").schema
  for _, value in ipairs({ "false", 1, {} }) do
    local agents = { worker = { command = "agent", provider = "test-service", share_delegated_process = value } }
    local definitions, errors = Config.normalize(agents)
    MiniTest.expect.equality(definitions, nil)
    for _, issues in ipairs({ errors, Schema.validate(schema, { agents = agents }) }) do
      MiniTest.expect.equality(issues[1].path, "agents.worker.share_delegated_process")
      MiniTest.expect.equality(issues[1].type, "wrong_type")
    end
  end
end

T["validate"]["MCP selection distinguishes inheritance from explicit empty overrides"] = function()
  local chosen = { "docs" }
  local definitions, errors = Config.normalize({
    inherited = { command = "agent", provider = "test-service" },
    disabled = { command = "agent", provider = "test-service", mcp_servers = {} },
    selected = { command = "agent", provider = "test-service", mcp_servers = chosen },
  })
  MiniTest.expect.equality(errors, {})
  assert(definitions)
  MiniTest.expect.equality(definitions.inherited.mcp_servers, nil)
  MiniTest.expect.equality(definitions.disabled.mcp_servers, {})
  MiniTest.expect.equality(definitions.selected.mcp_servers, { "docs" })
  chosen[1] = "changed"
  MiniTest.expect.equality(definitions.selected.mcp_servers, { "docs" })
end

T["validate"]["MCP selection uses the same validation in setup and headless Agent configuration"] = function()
  local Schema = require("louiselm.schema")
  local schema = require("louiselm.config").schema
  for _, names in ipairs({ false, "docs", { "docs", "docs" }, { [2] = "docs" }, { "" }, { 1 } }) do
    local agents = { agent = { command = "agent", provider = "test-service", mcp_servers = names } }
    local definitions, errors = Config.normalize(agents)
    MiniTest.expect.equality(definitions, nil)
    MiniTest.expect.equality(errors[1].path:find("agents.agent.mcp_servers", 1, true), 1)
    local setup_errors = Schema.validate(schema, { agents = agents })
    MiniTest.expect.equality(setup_errors[1].path:find("agents.agent.mcp_servers", 1, true), 1)
  end
end

T["validate"]["Auto defaults are boolean, optional and caller-owned"] = function()
  local auto = { model = "baseline", default = false }
  local definitions, errors =
    Config.normalize({ agent = { command = "agent", provider = "test-service", auto = auto } })
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(assert(definitions).agent.auto, auto)
  MiniTest.expect.equality(auto, { model = "baseline", default = false })
  for _, value in ipairs({ "false", 0, {} }) do
    local rejected, issues = Config.normalize({
      agent = { command = "agent", provider = "test-service", auto = { model = "baseline", default = value } },
    })
    MiniTest.expect.equality(rejected, nil)
    MiniTest.expect.equality(issues[1].path, "agents.agent.auto.default")
  end
end

T["validate"]["setup accepts the documented Auto default and rejects non-booleans"] = function()
  local Schema = require("louiselm.schema")
  local schema = require("louiselm.config").schema
  local input =
    { agents = { agent = { command = "agent", provider = "OpenAI", auto = { model = "large", default = false } } } }
  MiniTest.expect.equality(Schema.validate(schema, input), {})
  MiniTest.expect.equality(input.agents.agent.auto.default, false)
  for _, bad in ipairs({ "false", 0, {} }) do
    input.agents.agent.auto.default = bad
    MiniTest.expect.equality(Schema.validate(schema, input)[1].type, "wrong_type")
  end
end

T["validate"]["normalization owns nested routing rules and capability constraints"] = function()
  local rules = {
    implementation = { model = "small", effort = "low", policy_revision = "policy-1", require_traits = { "coding" } },
  }
  local input = { agent = { command = "agent", provider = "OpenAI", auto = { model = "large", rules = rules } } }
  local normalized = assert(Config.normalize(input))
  rules.implementation.model, rules.implementation.effort, rules.implementation.policy_revision =
    "changed", "changed", "changed"
  rules.implementation.require_traits[1] = "changed"
  MiniTest.expect.equality(normalized.agent.auto.rules.implementation, {
    model = "small",
    effort = "low",
    policy_revision = "policy-1",
    require_traits = { "coding" },
  })
end

T["validate"]["exact workload rules use the same closed schema in setup and headless configuration"] = function()
  local rules = {
    implementation = { model = "small", effort = "low", policy_revision = "policy-1", require_traits = { "coding" } },
  }
  local input =
    { agent = { command = "agent", provider = "OpenAI", auto = { model = "large", effort = "high", rules = rules } } }
  local normalized, errors = Config.normalize(input)
  MiniTest.expect.equality(errors, {})
  assert(normalized)
  MiniTest.expect.equality(assert(normalized).agent.auto.rules, rules)
  MiniTest.expect.equality(normalized.agent.auto.rules == rules, false)
  local Schema = require("louiselm.schema")
  MiniTest.expect.equality(Schema.validate(require("louiselm.config").schema, { agents = input }), {})
  for _, bad in ipairs({
    { model = "small" },
    { model = "", policy_revision = "policy-1" },
    { model = "small", policy_revision = "policy-1", agent = "other" },
    { model = "small", policy_revision = "policy-1", require_traits = { false } },
  }) do
    input.agent.auto.rules = { implementation = bad }
    MiniTest.expect.equality(Config.normalize(input), nil)
    assert(#Schema.validate(require("louiselm.config").schema, { agents = input }) > 0)
  end
end

T["validate"]["requires an explicit complete Auto baseline and copies it"] = function()
  local auto = { model = "baseline", effort = "medium" }
  local definitions, errors = Config.normalize({
    on = { provider = "test-service", command = "agent", auto = auto },
    off = { provider = "test-service", command = "agent" },
  })
  MiniTest.expect.equality(errors, {})
  assert(definitions)
  MiniTest.expect.equality(definitions.on.auto, auto)
  MiniTest.expect.equality(definitions.on.auto == auto, false)
  MiniTest.expect.equality(definitions.off.auto, nil)
  for _, invalid in ipairs({
    {},
    { model = "" },
    { model = "baseline", effort = false },
    { model = "baseline", other = "x" },
  }) do
    local rejected, issues = Config.normalize({ on = { provider = "test-service", command = "agent", auto = invalid } })
    MiniTest.expect.equality(rejected, nil)
    MiniTest.expect.equality(issues[1].path:find("agents.on.auto", 1, true), 1)
  end
end

T["validate"]["copies optional upgrade argv and leaves it unset by default"] = function()
  local upgrade = { "npm", "install", "-g", "mock-acp@latest" }
  local normalized, errors = Config.normalize({
    mock = { provider = "test-service", command = "mock-acp", upgrade = upgrade },
    other = { provider = "test-service", command = "other-acp" },
  })
  MiniTest.expect.equality(errors, {})
  assert(normalized)
  MiniTest.expect.equality(normalized.mock.upgrade, upgrade)
  MiniTest.expect.equality(normalized.mock.upgrade == upgrade, false)
  MiniTest.expect.equality(normalized.other.upgrade, nil)
end

T["validate"]["preserves manual upgrade instructions"] = function()
  local instructions = "Update and rebuild the local checkout; npm upgrades do not affect it."
  local normalized, errors = Config.normalize({
    mock = { provider = "test-service", command = "mock-acp", upgrade = instructions },
  })
  MiniTest.expect.equality(errors, {})
  assert(normalized)
  MiniTest.expect.equality(normalized.mock.upgrade, instructions)
end

T["validate"]["rejects malformed upgrade guidance"] = function()
  for _, upgrade in ipairs({ false, "", " \n ", {}, { "" }, { "npm", false }, { [2] = "npm" } }) do
    local normalized, errors =
      Config.normalize({ mock = { provider = "test-service", command = "mock-acp", upgrade = upgrade } })
    MiniTest.expect.equality(normalized, nil)
    MiniTest.expect.equality(errors[1].path:find("agents.mock.upgrade", 1, true), 1)
  end
end

T["validate"]["accepts named agent definitions and returns owned copies"] = function()
  local definitions = {
    claude = {
      provider = "test-service",
      command = "claude-agent-acp",
      args = { "--verbose" },
      env = { ANTHROPIC_LOG = "debug" },
      options = { model = "sonnet" },
    },
  }

  local normalized, errors = Config.normalize(definitions)

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized ~= definitions, true)
  MiniTest.expect.equality(normalized.claude.command, definitions.claude.command)
  MiniTest.expect.equality(normalized.claude.args, definitions.claude.args)
  MiniTest.expect.equality(normalized.claude.args == definitions.claude.args, false)
  MiniTest.expect.equality(normalized.claude.skills.policy, "off")
end

T["validate"]["preserves an optional transcript layout"] = function()
  local normalized, errors = Config.normalize({
    renamed_codex = { provider = "test-service", command = "codex-acp", transcript_layout = "codex" },
  })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.renamed_codex.transcript_layout, "codex")
end

T["validate"]["rejects a malformed transcript layout without coercion"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-acp", transcript_layout = false },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.codex.transcript_layout")
  MiniTest.expect.equality(errors[1].type, "wrong_type")
end

T["validate"]["resolves per-agent skill policy against the global default"] = function()
  local normalized, errors = Config.normalize({
    claude = { provider = "test-service", command = "claude-agent-acp" },
    deepseek = { provider = "test-service", command = "acp-llm-adapter", skills = { policy = "inject" } },
  }, "off")

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.claude.skills.policy, "off")
  MiniTest.expect.equality(normalized.deepseek.skills.policy, "inject")
end

T["validate"]["rejects unknown per-agent skill settings"] = function()
  local normalized, errors = Config.normalize({
    claude = { provider = "test-service", command = "claude-agent-acp", skills = { paths = { "/tmp/skills" } } },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.claude.skills.paths")
end

T["validate"]["rejects an empty per-agent skill override"] = function()
  local normalized, errors =
    Config.normalize({ claude = { provider = "test-service", command = "claude-agent-acp", skills = {} } })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.claude.skills.policy")
  MiniTest.expect.equality(errors[1].type, "missing_required")
end

T["validate"]["accepts an optional latest-version check shaped like command/args/env"] = function()
  local definitions = {
    codex = {
      provider = "test-service",
      command = "codex-agent-acp",
      latest = {
        command = "npm",
        args = { "view", "@agentclientprotocol/codex-acp", "version" },
        env = { NPM_CONFIG_LOGLEVEL = "error" },
      },
    },
  }

  local normalized, errors = Config.normalize(definitions)

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.latest, definitions.codex.latest)
  MiniTest.expect.equality(normalized.codex.latest ~= definitions.codex.latest, true)
  MiniTest.expect.equality(normalized.codex.latest.args ~= definitions.codex.latest.args, true)
end

T["validate"]["defaults latest.args to an empty array when omitted"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", latest = { command = "npm" } },
  })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.latest, { command = "npm", args = {} })
end

T["validate"]["leaves latest nil when the agent has no latest-version check"] = function()
  local normalized, errors = Config.normalize({ codex = { provider = "test-service", command = "codex-agent-acp" } })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.latest, nil)
end

T["validate"]["rejects a malformed latest-version check without coercion"] = function()
  local normalized, errors = Config.normalize({
    codex = {
      provider = "test-service",
      command = "codex-agent-acp",
      latest = { command = 7, args = { "view", false }, bogus = true },
    },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(#errors, 3)
  MiniTest.expect.equality(errors[1].path, "agents.codex.latest.args[2]")
  MiniTest.expect.equality(errors[2].path, "agents.codex.latest.bogus")
  MiniTest.expect.equality(errors[2].type, "unknown_key")
  MiniTest.expect.equality(errors[3].path, "agents.codex.latest.command")
  MiniTest.expect.equality(errors[3].type, "wrong_type")
end

T["validate"]["rejects a latest-version check that is not a table"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", latest = "npm view codex-acp version" },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.codex.latest")
  MiniTest.expect.equality(errors[1].type, "wrong_type")
end

T["validate"]["accepts an optional installed-version check shaped like command/args/env"] = function()
  local definitions = {
    deepseek = {
      provider = "test-service",
      command = "/opt/acp-debug.sh",
      args = { "acp-llm-adapter", "serve", "--backend", "deepseek" },
      version = {
        command = "/opt/acp-debug.sh",
        args = { "acp-llm-adapter", "--version" },
      },
    },
  }

  local normalized, errors = Config.normalize(definitions)

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.deepseek.version, definitions.deepseek.version)
  MiniTest.expect.equality(normalized.deepseek.version ~= definitions.deepseek.version, true)
  MiniTest.expect.equality(normalized.deepseek.version.args ~= definitions.deepseek.version.args, true)
end

T["validate"]["defaults version.args to an empty array when omitted"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", version = { command = "codex-agent-acp" } },
  })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.version, { command = "codex-agent-acp", args = {} })
end

T["validate"]["leaves version nil when the agent has no installed-version override"] = function()
  local normalized, errors = Config.normalize({ codex = { provider = "test-service", command = "codex-agent-acp" } })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.version, nil)
end

T["validate"]["rejects a malformed installed-version check without coercion"] = function()
  local normalized, errors = Config.normalize({
    codex = {
      provider = "test-service",
      command = "codex-agent-acp",
      version = { command = 7, args = { "view", false }, bogus = true },
    },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(#errors, 3)
  MiniTest.expect.equality(errors[1].path, "agents.codex.version.args[2]")
  MiniTest.expect.equality(errors[2].path, "agents.codex.version.bogus")
  MiniTest.expect.equality(errors[2].type, "unknown_key")
  MiniTest.expect.equality(errors[3].path, "agents.codex.version.command")
  MiniTest.expect.equality(errors[3].type, "wrong_type")
end

T["validate"]["rejects an installed-version check that is not a table"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", version = "acp-llm-adapter --version" },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.codex.version")
  MiniTest.expect.equality(errors[1].type, "wrong_type")
end

T["validate"]["accepts declared capabilities and returns an owned copy"] = function()
  local definitions = {
    codex = { provider = "test-service", command = "codex-agent-acp", capabilities = { "image-generation" } },
  }

  local normalized, errors = Config.normalize(definitions)

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.capabilities, { "image-generation" })
  MiniTest.expect.equality(normalized.codex.capabilities ~= definitions.codex.capabilities, true)
end

T["validate"]["leaves capabilities nil when the agent declares none"] = function()
  local normalized, errors = Config.normalize({ codex = { provider = "test-service", command = "codex-agent-acp" } })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.capabilities, nil)
end

T["validate"]["accepts an empty capabilities list"] = function()
  local normalized, errors =
    Config.normalize({ codex = { provider = "test-service", command = "codex-agent-acp", capabilities = {} } })

  MiniTest.expect.equality(errors, {})
  assert(normalized ~= nil)
  MiniTest.expect.equality(normalized.codex.capabilities, {})
end

T["validate"]["rejects a capabilities value that is not a table"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", capabilities = "image-generation" },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.codex.capabilities")
  MiniTest.expect.equality(errors[1].type, "wrong_type")
end

T["validate"]["rejects a non-dense capabilities table"] = function()
  local normalized, errors = Config.normalize({
    codex = {
      provider = "test-service",
      command = "codex-agent-acp",
      capabilities = { [1] = "image-generation", [3] = "ocr" },
    },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.codex.capabilities")
  MiniTest.expect.equality(errors[1].type, "invalid_value")
end

T["validate"]["rejects non-string and empty-string capability entries without coercion"] = function()
  local normalized, errors = Config.normalize({
    codex = { provider = "test-service", command = "codex-agent-acp", capabilities = { "image-generation", "", 7 } },
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(#errors, 2)
  MiniTest.expect.equality(errors[1].path, "agents.codex.capabilities[2]")
  MiniTest.expect.equality(errors[1].type, "invalid_value")
  MiniTest.expect.equality(errors[2].path, "agents.codex.capabilities[3]")
  MiniTest.expect.equality(errors[2].type, "invalid_value")
end

T["validate"]["collects malformed definitions without coercion"] = function()
  local normalized, errors = Config.normalize({
    claude = {
      provider = "test-service",
      command = 42,
      args = { "ok", false },
      env = { TOKEN = 123 },
      extra = true,
    },
    ["bad.name"] = "not a definition",
  })

  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(#errors, 5)
  MiniTest.expect.equality(errors[1].path, "agents.bad.name")
  MiniTest.expect.equality(errors[2].path, "agents.claude.args[2]")
  MiniTest.expect.equality(errors[3].path, "agents.claude.command")
  MiniTest.expect.equality(errors[3].type, "wrong_type")
  MiniTest.expect.equality(errors[4].path, "agents.claude.env.TOKEN")
  MiniTest.expect.equality(errors[5].path, "agents.claude.extra")
end

T["validate"]["requires explicit Provider and rejects malformed routes"] = function()
  for _, provider in ipairs({ false, "", "   ", {}, { { provider = "service", options = {} } } }) do
    local normalized, errors = Config.normalize({ agent = { command = "agent", provider = provider } })
    MiniTest.expect.equality(normalized, nil)
    MiniTest.expect.equality(errors[1].path:find("agents.agent.provider", 1, true), 1)
  end
  local normalized, errors = Config.normalize({ agent = { command = "agent" } })
  MiniTest.expect.equality(normalized, nil)
  MiniTest.expect.equality(errors[1].path, "agents.agent.provider")
end

T["validate"]["owns Provider route values without coercing booleans"] = function()
  local definitions = {
    agent = {
      command = "agent",
      provider = {
        { provider = "service", options = { route = "direct", enabled = false } },
      },
    },
  }
  local normalized, errors = Config.normalize(definitions)
  MiniTest.expect.equality(errors, {})
  assert(normalized)
  definitions.agent.provider[1].options.enabled = true
  MiniTest.expect.equality(normalized.agent.provider[1].options.enabled, false)
end

return T
