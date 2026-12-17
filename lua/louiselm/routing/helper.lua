---Shared selectedContent/1 Session boundary. Callers own disclosure, time and disposal.
local Provider = require("louiselm.agent.provider")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime API.
local nvim = vim
local M = {}

---@class louiselm.routing.Helper
---@field session? louiselm.session.Session Owned distinct tool-less Session.
---@field done boolean Terminal guard.
---@field output string Memory-only answer chunks.
---@field output_bytes integer Answer plus thought bytes.

---Require exact advertised options and an independently resolved Provider.
---@param self louiselm.routing.Helper
---@param route louiselm.routing.ComparisonRoute
---@return table<string, string|boolean>? values
function M.confirmed(self, route)
  local session = self.session
  if session == nil then
    return nil
  end
  local state, values, model = session:inspect(), {}, nil
  for _, option in ipairs(state.config_options) do
    values[option.id] = option.current_value
    if option.category == "model" then
      model = option.id
    end
  end
  local provider = Provider.resolve(session.definition.provider, values)
  if model ~= route.model_option_id or provider ~= route.provider or not nvim.deep_equal(values, route.options) then
    return nil
  end
  return values
end

---@param self louiselm.routing.Helper
local function configure(self, route, ready, fail)
  local session = self.session
  if session == nil then
    fail("worker_failed", "helper Session disappeared")
    return
  end
  local options, keys = session:inspect().config_options, {}
  for key in pairs(route.options) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  -- A Model switch can replace the effort choices.
  for i, key in ipairs(keys) do
    if key == route.model_option_id then
      table.insert(keys, 1, table.remove(keys, i))
      break
    end
  end
  local index = 0
  local function next_option()
    if self.done then
      return
    end
    index = index + 1
    local key = keys[index]
    if key == nil then
      ready()
      return
    end
    local current
    for _, option in ipairs(options) do
      if option.id == key then
        current = option.current_value
      end
    end
    if current == route.options[key] then
      next_option()
      return
    end
    local id = session:set_config_option(key, route.options[key], function(updated, err)
      nvim.schedule(function()
        if self.done then
          return
        end
        if updated == nil or err ~= nil then
          local code = err == "ACP session/set_config_option did not confirm requested " .. key and "admission_changed"
            or "unsupported_route"
          fail(code, "worker option was not confirmed")
        else
          options = updated
          next_option()
        end
      end)
    end)
    if id == nil then
      fail("unsupported_route", "worker option is unavailable")
    end
  end
  next_option()
end

---@param self louiselm.routing.Helper
---@param event louiselm.session.Event
local function observe(self, event, limits, fail)
  if self.done then
    return
  end
  if event.type == "chunk" or event.type == "thought_chunk" then
    local data = event.data
    local content = type(data) == "table" and data.content or nil
    if type(content) ~= "table" or content.type ~= "text" or type(content.text) ~= "string" then
      fail("invalid_output", "worker output must contain text only")
      return
    end
    self.output_bytes = self.output_bytes + #content.text
    if self.output_bytes > limits.output_bytes then
      fail("output_limit", "worker output exceeds its byte limit")
    elseif event.type == "chunk" then
      self.output = self.output .. content.text
    end
  elseif
    event.type == "tool_call_started"
    or event.type == "tool_call_finished"
    or event.type == "permission_requested"
  then
    fail("forbidden_tool", "selected-content worker requested a prohibited tool")
  elseif event.type == "state_changed" and event.data.status == "disposed" then
    fail("cancelled", "worker owner was disposed")
  end
end

---Start and configure a fresh confined Session. Completion and failures arrive on the main loop.
---@param self louiselm.routing.Helper
---@param api louiselm.session.Registry
---@param route louiselm.routing.ComparisonRoute
---@param limits louiselm.session.SelectedContentLimits
---@param configured fun()
---@param fail fun(code: string, message: string)
function M.open(self, api, route, limits, configured, fail)
  local session = api:create_session(route.agent, {
    selected_content = limits,
    permission_policy = {
      name = "deny_all",
      evaluate = function()
        return "deny"
      end,
    },
    on_event = function(event)
      nvim.schedule(function()
        observe(self, event, limits, fail)
      end)
    end,
  }, function(ready)
    nvim.schedule(function()
      if self.done then
        return
      end
      if ready == nil then
        fail("unsupported_runtime", "Agent did not establish a selected-content Session")
      else
        configure(self, route, configured, fail)
      end
    end)
  end)
  if self.done and session then
    local ok, err = session:dispose()
    if not ok then
      fail("cleanup_failed", err or "helper disposal failed")
    end
    return
  end
  self.session = session
  if session == nil then
    fail("unsupported_runtime", "configured worker Agent is unavailable")
  end
end

return M
