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
local function absolute(path)
  local clean = not path:find("//", 1, true) and not (path .. "/"):find("/%.%.?/") and not path:find("[%c*?%[%]]")
  return clean and #path <= 512 and path:sub(1, 1) == "/" and path:sub(-1) ~= "/",
    "expected a clean absolute path up to 512 bytes without globs or trailing slash"
end

local function source(path)
  return absolute(path) and not instructions[(path:match("[^/]+$") or ""):lower()],
    "expected an exact absolute source path up to 512 bytes, excluding instructions"
end

local function count(value)
  local n = 0
  if type(value) == "table" then
    for _ in pairs(value) do
      n = n + 1
    end
  end
  return n
end

local function paths(value)
  if count(value) > 64 then
    return false, "at most 64 paths"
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

local function within(path, root)
  return path:sub(1, #root + 1) == root .. "/"
end

---Check the adapter's resolved path against the frozen operator rule. No filesystem access.
---@param policy louiselm.session.ReaderPolicy
---@param path string
---@return boolean allowed False on an invalid, excluded or unlisted path.
function M.allowed(policy, path)
  if not source(path) then
    return false
  end
  for _, excluded in ipairs(policy.exclude) do
    if path == excluded or within(path, excluded) then
      return false
    end
  end
  for _, file in ipairs(policy.paths) do
    if file == path then
      return true
    end
  end
  for _, directory in ipairs(policy.directories) do
    if within(path, directory) then
      return true
    end
  end
  return false
end

---@type louiselm.schema.Schema
M.schema = assert(Schema.define({
  reader = {
    type = "table",
    optional = true,
    description = "Standing permission for selected reads on the maintained ACP v1 adapter, including explicit whole-file analysis within the encoded input cap. Independent of Auto. Requires an approved comparison and eligible economics.",
    validator = function(value)
      local total = count(value.paths) + count(value.directories)
      if total < 1 or total > 64 then
        return false, "select 1 to 64 files and directories in total"
      end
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
        optional = true,
        items = { type = "string", validator = source },
        validator = paths,
        description = "Exact absolute files, including later edits. Select 1 to 64 files and directories in total.",
      },
      directories = {
        type = "array-of",
        optional = true,
        items = { type = "string", validator = absolute },
        validator = paths,
        description = "Absolute directory trees including future descendants. Omit trailing slashes.",
      },
      exclude = {
        type = "array-of",
        optional = true,
        items = { type = "string", validator = absolute },
        validator = paths,
        description = "Up to 64 absolute files or trees that always stay direct. Include sensitive files and all required references.",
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
