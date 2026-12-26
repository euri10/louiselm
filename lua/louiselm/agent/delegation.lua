local Phase = require("louiselm.routing.phase")
local Schema = require("louiselm.schema")
local M = {}

local categories = { model = "model", effort = "thought_level", mode = "mode" }
local function field(description)
  return {
    type = "string",
    optional = true,
    description = description,
    validator = function(value)
      return #value <= 256 and value:find("%S") ~= nil and not value:find("%c"),
        "expected a nonblank advertised value of at most 256 bytes without control characters"
    end,
  }
end

local phases = {}
for _, name in ipairs(Phase.canonical()) do
  phases[name] = {
    type = "table",
    optional = true,
    description = "Defaults for delegated " .. name .. " tasks.",
    fields = {
      model = field("Advertised Model value, applied first."),
      effort = field("Advertised thought level for this Model."),
      mode = field("Advertised Agent access mode. LouiseLM permission policy is unchanged."),
    },
  }
end

phases.implementation.fields.trial_model = field(
  "Opt in to the bounded live coding comparison with this cheaper Model. Requires a distinct implementation Model. Omit to disable."
)
phases.implementation.validator = function(value)
  return value.trial_model == nil or (value.model ~= nil and value.model ~= value.trial_model),
    "trial_model requires a distinct normal implementation model"
end

local function rate(description)
  return {
    type = "number",
    description = description,
    validator = function(value)
      return value >= 0 and value < math.huge, "expected a finite nonnegative price"
    end,
  }
end

M.schema = assert(Schema.define({
  comparison_prices = {
    type = "map-of",
    optional = true,
    description = "Estimate missing coding comparison costs by exact Model at report time. Invented example for one Model: { small = { currency = 'USD', unit = 1000000, uncached_input = 2, cached_input = 0.5, output = 6, source = 'invented' } }. Does not enable enrollment.",
    validator = function(prices)
      for model in pairs(prices) do
        if type(model) == "string" and (not model:find("%S") or model:find("%c")) then
          return false, "expected nonblank Model IDs without control characters"
        end
      end
      return true
    end,
    items = {
      type = "table",
      fields = {
        currency = {
          type = "string",
          description = "Three uppercase currency letters, as for reported costs.",
          validator = function(value)
            return value:match("^[A-Z][A-Z][A-Z]$") ~= nil, "expected three uppercase currency letters"
          end,
        },
        unit = {
          type = "number",
          description = "Number of tokens per quoted price, for example 1000000.",
          validator = function(value)
            return value > 0 and value % 1 == 0, "expected a positive whole number of tokens"
          end,
        },
        source = {
          type = "string",
          description = "Price source shown with the estimate. Use public text only.",
          validator = function(value)
            return value:find("%S") ~= nil and not value:find("%c"),
              "expected nonblank source without control characters"
          end,
        },
        uncached_input = rate("Price per unit of fresh input, including cache writes."),
        cached_input = rate("Price per unit of cache reads."),
        output = rate("Price per unit of output."),
      },
    },
  },
  delegation_defaults = {
    type = "table",
    optional = true,
    description = "Child launch choices by declared task_phase. Explicit options win. Omitted choices inherit Agent settings.",
    fields = phases,
  },
}))

-- Resolve each dependent category from the latest replacement list. Never guess
-- option IDs from labels or from another Session's advertisement.
local function advertised(options, name)
  local found
  for _, option in ipairs(options) do
    if option.category == categories[name] then
      if found then
        return nil, "ambiguous advertised " .. name
      end
      found = option
    end
  end
  return found, "Agent does not advertise " .. name
end

---@alias louiselm.agent.DelegationDefaults {model: string?, effort: string?, mode: string?, trial_model: string?}
---@alias louiselm.agent.LaunchChoice {id:string, value:string|boolean, field?:string}

---Resolve the remaining choices in launch order against a fresh child.
---@param defaults louiselm.agent.DelegationDefaults
---@param explicit louiselm.agent.LaunchChoice[]
---@param applied louiselm.agent.LaunchChoice[] Already confirmed choices.
---@param options louiselm.session.ConfigOption[]
---@return louiselm.agent.LaunchChoice? choice Nil when complete or refused.
---@return string? error_message Missing, ambiguous or changed category.
function M.next_choice(defaults, explicit, applied, options)
  local done, requested = {}, {}
  for _, choice in ipairs(applied) do
    done[choice.id] = true
    if choice.field then
      local option, err = advertised(options, choice.field)
      if not option or option.id ~= choice.id then
        return nil, option and ("Agent changed " .. choice.field .. " option") or err
      end
    end
  end
  for _, choice in ipairs(explicit) do
    requested[choice.id] = choice
  end
  for _, name in ipairs({ "model", "effort", "mode" }) do
    local value = defaults[name]
    if value or (name == "model" and next(defaults)) then
      local option, err = advertised(options, name)
      if not option and value then
        return nil, err
      end
      if option and not done[option.id] then
        if requested[option.id] then
          return requested[option.id]
        elseif value then
          return { id = option.id, value = value, field = name }
        end
      end
    end
  end
  for _, choice in ipairs(explicit) do
    if not done[choice.id] then
      return choice
    end
  end
end

return M
