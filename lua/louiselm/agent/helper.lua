local Schema = require("louiselm.schema")
local fields = assert(require("louiselm.agent.reader").schema.fields.reader.fields)
local limits = assert(fields.limits.fields)
local M = {}

---@type louiselm.schema.Schema
M.schema = assert(Schema.define({
  classifier = {
    type = "table",
    optional = true,
    description = "Authorize one tool-less request within two seconds for unresolved Auto submissions with an eligible alternative. Omission disables conversation disclosure.",
    fields = {
      disclosure = {
        type = "string",
        description = "Set prompt_and_recent_messages to share prompt text, explicit phase and Skill names and bounded recent exchanges with this Provider.",
        validator = function(value)
          return value == "prompt_and_recent_messages", "expected prompt_and_recent_messages"
        end,
      },
      recent_turns = {
        type = "number",
        description = "Maximum complete recent exchanges held in memory and disclosed (1 to 4).",
        validator = function(value)
          return value % 1 == 0 and value >= 1 and value <= 4, "expected an integer from 1 to 4"
        end,
      },
      route = fields.candidate,
      limits = {
        type = "table",
        description = "One classifier attempt per eligible submission. Cancellation can still incur charges.",
        fields = {
          input_bytes = limits.input_bytes,
          output_bytes = limits.output_bytes,
          max_tokens = limits.max_tokens,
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
      local auto = type(definition) == "table" and definition.auto
      local classifier = type(auto) == "table" and auto.classifier
      local target = type(classifier) == "table" and classifier.route
      if type(target) == "table" and type(target.agent) == "string" and agents[target.agent] == nil then
        errors[#errors + 1] = {
          path = "agents." .. tostring(name) .. ".auto.classifier.route.agent",
          type = "invalid_value",
          message = "unknown classifier Agent",
        }
      end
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
