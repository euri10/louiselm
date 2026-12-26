local MiniTest = require("mini.test")
local Config = require("louiselm.config")
local Schema = require("louiselm.schema")

local T = MiniTest.new_set()

T["setup schema accepts an omitted or explicit MCP catalog without modifying input"] = function()
  MiniTest.expect.equality(Schema.validate(Config.schema, {}), {})
  local input = {
    mcp = {
      servers = {
        echo = { type = "stdio", command = "/bin/echo" },
        docs = { type = "http", url = "https://example.test/mcp" },
      },
      default_servers = { "docs" },
    },
    agents = { agent = { command = "agent", provider = "test-service", mcp_servers = {} } },
  }
  MiniTest.expect.equality(Schema.validate(Config.schema, input), {})
  MiniTest.expect.equality(input.mcp.servers.echo.args, nil)
  MiniTest.expect.equality(input.mcp.servers.echo.env, nil)
  MiniTest.expect.equality(input.mcp.servers.docs.headers, nil)
end

T["setup schema rejects transport-specific fields and reports all independent MCP errors"] = function()
  local errors = Schema.validate(Config.schema, {
    mcp = {
      servers = {
        echo = { type = "stdio", command = "echo", env = false },
        docs = { type = "http", url = "file:///tmp/server", args = {} },
      },
      default_servers = { "echo", "echo" },
      surprise = true,
    },
  })
  local paths = {}
  for _, err in ipairs(errors) do
    paths[#paths + 1] = err.path
  end
  table.sort(paths)
  MiniTest.expect.equality(paths, {
    "mcp.default_servers",
    "mcp.servers.docs",
    "mcp.servers.docs.url",
    "mcp.servers.echo.command",
    "mcp.servers.echo.env",
    "mcp.surprise",
  })
end

T["delegation validates every phase and field at both configuration boundaries"] = function()
  local agent = require("louiselm.agent.config")
  local definition = { command = "agent", provider = "test-service" }
  local agents = { mock = definition }
  local normalized = assert(agent.normalize(agents))
  MiniTest.expect.equality(normalized.mock.delegation_defaults, nil)
  definition.delegation_defaults = { implementation = { model = "sol", effort = "high" }, design = { mode = "full" } }
  MiniTest.expect.equality(Schema.validate(Config.schema, { agents = agents }), {})
  normalized = assert(agent.normalize(agents))
  normalized.mock.delegation_defaults.design.mode = "edited"
  MiniTest.expect.equality(definition.delegation_defaults.design.mode, "full")
  definition.delegation_defaults =
    { coding = {}, implementation = { model = " ", effort = false, mode = "a\nb", typo = true } }
  MiniTest.expect.equality(#Schema.validate(Config.schema, { agents = agents }), 5)
  local invalid, errors = agent.normalize(agents)
  MiniTest.expect.equality(invalid, nil)
  MiniTest.expect.equality(#errors, 5)
end

T["comparison prices are optional, owned and validated for each exact Model"] = function()
  local agent = require("louiselm.agent.config")
  local definition = { command = "agent", provider = "service" }
  local config = { agents = { mock = definition } }
  MiniTest.expect.equality(assert(agent.normalize(config.agents)).mock.comparison_prices, nil)
  local rate =
    { currency = "USD", unit = 1000, source = "invented", uncached_input = 1.5, cached_input = 0, output = 4 }
  definition.comparison_prices = { sol = rate }
  MiniTest.expect.equality(Schema.validate(Config.schema, config), {})
  local normalized = assert(agent.normalize(config.agents))
  normalized.mock.comparison_prices.sol.output = 7
  MiniTest.expect.equality(rate.output, 4)
  definition.comparison_prices.sol = {
    currency = "usd",
    unit = 0.5,
    source = " ",
    uncached_input = -1,
    cached_input = math.huge,
    typo = 3,
  }
  local ok, report = require("louiselm").setup(config)
  assert(not ok and report)
  for _, key in ipairs({ "currency", "unit", "source", "uncached_input", "cached_input", "output", "typo" }) do
    assert(report.text:find("agents.mock.comparison_prices.sol." .. key, 1, true), report.text)
  end
  local bad, errors = agent.normalize(config.agents)
  assert(not bad and #errors == 7)
  definition.comparison_prices = { [" "] = rate }
  MiniTest.expect.equality(#Schema.validate(Config.schema, config), 1)
end

return T
