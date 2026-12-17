local Schema = require("louiselm.schema")
local M = {}

local function text(value)
  return value:find("%S") ~= nil and not value:find("%c"), "expected nonblank text without control characters"
end

local function bound(maximum, description, default)
  return {
    type = "number",
    description = description,
    default = default,
    validator = function(value)
      return value % 1 == 0 and value >= 1 and value <= maximum, "expected an integer from 1 to " .. maximum
    end,
  }
end

local instructions = { ["agents.md"] = true, ["skill.md"] = true, ["claude.md"] = true, ["gemini.md"] = true }
local function source(path)
  local name = path:match("[^/]+$")
  local absolute = path:sub(1, 1) == "/" and not path:find("//", 1, true) and not (path .. "/"):find("/%.%.?/")
  return absolute and name ~= nil and #path <= 512 and not path:find("[%c*?%[%]]") and not instructions[name:lower()],
    "expected an exact absolute source path up to 512 bytes, excluding instructions"
end

local function paths(value)
  if #value < 1 or #value > 64 then
    return false, "select 1 to 64 sources"
  end
  local seen = {}
  for _, path in ipairs(value) do
    if type(path) == "string" then
      if seen[path] then
        return false, "source paths must be unique"
      end
      seen[path] = true
    end
  end
  return true
end

---@type louiselm.schema.Schema
M.schema = assert(Schema.define({
  reader = {
    type = "table",
    optional = true,
    description = "Standing permission for automatic selected reads on the maintained v1 adapter. Independent of Auto. Requires an approved comparison and eligible economics.",
    validator = function(value)
      return type(value.min_bytes) ~= "number"
        or type(value.limits) ~= "table"
        or type(value.limits.input_bytes) ~= "number"
        or value.min_bytes <= value.limits.input_bytes,
        "min_bytes exceeds the entire input allowance"
    end,
    fields = {
      enabled = {
        type = "boolean",
        default = false,
        description = "Enable for new Sessions. Switching Reader off cancels the active job immediately.",
      },
      paths = {
        type = "array-of",
        items = { type = "string", validator = source },
        validator = paths,
        description = "1 to 64 exact absolute source files. Exclude all instructions and their required references.",
      },
      min_bytes = bound(131072, "Minimum complete read size in bytes."),
      requests = bound(64, "Maximum jobs per main turn, including failures (1 to 64)."),
      workload = {
        type = "string",
        validator = text,
        description = "Approved reader workload ID. Each submission must explicitly match this ID or its bound Skill.",
      },
      skill = {
        type = "string",
        optional = true,
        validator = text,
        description = "Exact Skill name bound to this workload. Only a single selected Skill can match.",
      },
      policy_revision = {
        type = "string",
        validator = text,
        description = "Exact approved comparison policy revision.",
      },
      candidate = {
        type = "table",
        description = "The single allowed worker route.",
        validator = function(route)
          return type(route.options) ~= "table"
            or type(route.model_option_id) ~= "string"
            or route.options[route.model_option_id] == route.model,
            "the Model option must match the candidate Model"
        end,
        fields = {
          agent = { type = "string", validator = text, description = "Configured worker Agent." },
          provider = { type = "string", validator = text, description = "Approved access Provider." },
          model = { type = "string", validator = text, description = "Approved worker Model." },
          model_option_id = { type = "string", validator = text, description = "Advertised Model option ID." },
          options = {
            type = "map-of",
            items = { type = "one-of", options = { { type = "string" }, { type = "boolean" } } },
            description = "Complete advertised option values, including Model and effort when present.",
          },
        },
      },
      limits = {
        type = "table",
        description = "One attempt per read. Cancellation can still incur charges.",
        fields = {
          version = bound(1, "Selected content contract version.", 1),
          input_bytes = bound(131072, "Maximum encoded worker prompt bytes (1 to 131072)."),
          output_bytes = bound(65536, "Maximum answer and thought bytes (1 to 65536)."),
          max_tokens = bound(8192, "Maximum upstream output tokens (1 to 8192)."),
          timeout_ms = bound(30000, "Total job deadline in milliseconds (1 to 30000).", 30000),
        },
      },
    },
  },
}))

---Only a complete registry can resolve references. Process validation sees one Agent at a time.
---@param agents unknown
---@return louiselm.agent.ConfigError[] errors
function M.references(agents)
  local errors = {}
  if type(agents) == "table" then
    for name, definition in pairs(agents) do
      local reader = type(definition) == "table" and definition.reader
      local route = type(reader) == "table" and reader.candidate
      if type(route) == "table" and type(route.agent) == "string" and agents[route.agent] == nil then
        errors[#errors + 1] = {
          path = "agents." .. tostring(name) .. ".reader.candidate.agent",
          type = "invalid_value",
          message = "unknown reader Agent",
        }
      end
    end
  end
  table.sort(errors, function(a, b)
    return a.path < b.path
  end)
  return errors
end

return M
