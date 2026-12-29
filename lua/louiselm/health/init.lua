---@class louiselm.health.Configuration
---@field config unknown Validated user configuration.
---@field schema louiselm.schema.Schema Schema used to validate the configuration.
---@field phone_probe? {timer: table, process?: table, timed_out?: boolean} Pending helper check.

local Agent = require("louiselm.agent")
local Schema = require("louiselm.schema")
local Skills = require("louiselm.skills")
local Config = require("louiselm.config")

local M = {
  WINDOWS_ERROR = "Native Windows is unsupported. Use WSL2 to run Neovim and your Agent.",
  VERSION_ERROR = "LouiseLM needs Neovim 0.13 or newer. Update Neovim, then restart it.",
}
local systems = "LouiseLM is tested on Linux. On macOS the Lua tests pass, but real chat is untested. "
  .. "WSL2 is untested. Phone actions need Linux."
local configuration ---@type louiselm.health.Configuration?

---@return table
local function nvim()
  ---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
  return vim
end

---@param message string
---@param ok boolean
local function report(message, ok)
  local health = nvim().health
  if ok then
    health.ok(message)
  else
    health.error(message)
  end
end

---Build the human-readable report for an agent health result.
---@param result louiselm.agent.HealthResult
---@return string message
---@return boolean ok Whether the version check itself succeeded.
---@return boolean outdated Whether the installed version trails the configured latest check.
local function describe_agent_result(result)
  local message = result.command
  if result.version ~= nil then
    message = message .. " — " .. result.version
  end
  if not result.ok then
    return message .. ": " .. (result.error or "version check failed"), false, false
  end
  if result.outdated then
    message = message .. " (latest " .. (result.latest_version or "unknown") .. " available)"
  elseif result.latest_version ~= nil and result.outdated == nil then
    message = message .. " (cannot compare versions)"
  end
  return message, true, result.outdated == true
end

---@param result louiselm.agent.HealthResult
local function report_agent_result(result)
  local message, ok, outdated = describe_agent_result(result)
  if not ok then
    report(message, false)
  elseif outdated then
    nvim().health.warn(message)
  else
    report(message, true)
  end
end

---@param result louiselm.agent.HealthResult
local function report_agent_result_safely(result)
  local editor = nvim()
  if not editor.in_fast_event() then
    report_agent_result(result)
    return
  end

  local emit = function()
    local message, ok, outdated = describe_agent_result(result)
    local level = editor.log.levels.INFO
    if not ok then
      level = editor.log.levels.ERROR
    elseif outdated then
      level = editor.log.levels.WARN
    end
    editor.notify("louiselm health: " .. message, level)
  end

  -- vim.system callbacks run in a fast event; health reporting is editor work.
  editor.schedule(emit)
end

---@param value unknown
---@return table<string, louiselm.agent.Definition>? definitions
local function configured_agents(value)
  if type(value) == "table" and value.agents ~= nil then
    return value.agents
  end
  return nil
end

---@param value table<string, louiselm.agent.Definition>
---@return string[] names
local function sorted_agent_names(value)
  local names = {}
  for name in pairs(value) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

---@param value unknown
---@return unknown paths
local function configured_skill_paths(value)
  if type(value) ~= "table" or type(value.skills) ~= "table" then
    return nil
  end
  return value.skills.paths
end

---@param value unknown
---@return unknown policy
local function configured_skill_policy(value)
  if type(value) ~= "table" or type(value.skills) ~= "table" then
    return nil
  end
  return value.skills.policy
end

---@param paths unknown
---@return boolean
local function has_relative_path(paths)
  if type(paths) ~= "table" then
    return false
  end
  local editor = nvim()
  for _, path in ipairs(paths) do
    if type(path) == "string" then
      local normalized = editor.fs.normalize(path)
      if editor.fs.abspath(normalized) ~= normalized then
        return true
      end
    end
  end
  return false
end

---@param config louiselm.health.Configuration
local function check_configuration(config)
  local validation = Schema.report(Schema.validate(config.schema, config.config))
  if validation.ok then
    report("configuration is valid", true)
  else
    report(validation.text, false)
  end
end

---@param config louiselm.health.Configuration
local function check_agents(config)
  local definitions = configured_agents(config.config)
  if definitions == nil then
    nvim().health.info("no agent definitions configured")
    return
  end

  local normalized, errors = Agent.normalize(definitions)
  if normalized == nil then
    for _, error_item in ipairs(errors) do
      report(error_item.path .. ": " .. error_item.message, false)
    end
    return
  end

  for _, name in ipairs(sorted_agent_names(normalized)) do
    local definition = normalized[name]
    if definition.capabilities ~= nil and #definition.capabilities > 0 then
      nvim().health.info("agent " .. name .. " capabilities: " .. table.concat(definition.capabilities, ", "))
    else
      nvim().health.info("agent " .. name .. " capabilities: none declared")
    end
    local callback_called = false
    local handle, error_message = Agent.check(definition, function(result)
      callback_called = true
      report_agent_result_safely(result)
    end)
    if handle == nil then
      if error_message ~= nil and not callback_called then
        report("agent " .. name .. ": " .. error_message, false)
      end
    else
      nvim().health.info("agent " .. name .. ": checking executable and version")
    end
  end
end

---@param config louiselm.health.Configuration
local function check_skills(config)
  local default_policy = Skills.policy(configured_skill_policy(config.config))
  if default_policy == nil then
    return
  end
  local definitions = configured_agents(config.config) or {}
  local normalized = Agent.normalize(definitions, default_policy)
  if normalized == nil then
    return
  end

  local local_enabled = false
  local inject_enabled = false
  local names = sorted_agent_names(normalized)
  if #names == 0 then
    nvim().health.info("default agent skills policy: " .. default_policy)
    local_enabled = default_policy ~= "off"
    inject_enabled = default_policy == "inject"
  else
    for _, name in ipairs(names) do
      local policy = normalized[name].skills.policy
      nvim().health.info("agent " .. name .. " skills policy: " .. policy)
      local_enabled = local_enabled or policy ~= "off"
      inject_enabled = inject_enabled or policy == "inject"
    end
  end
  if not local_enabled then
    nvim().health.info(
      "Local skill invocation is disabled; set skills.policy = 'native' or 'inject', or agents.<name>.skills.policy. Configure skills.paths; local discovery needs lyaml. See :help louiselm-config-skills."
    )
    return
  end

  local paths = configured_skill_paths(config.config)
  if paths == nil then
    nvim().health.info("no skill paths configured")
    return
  end

  local cwd = nvim().fn.getcwd()
  if has_relative_path(paths) then
    nvim().health.info("relative skill paths resolve against Neovim's current working directory: " .. cwd)
  end
  local skills, errors = Skills.discover(paths, cwd)
  for _, error_item in ipairs(errors) do
    local message = error_item.path .. ": " .. (error_item.detail or error_item.message)
    if error_item.severity == "warning" then
      nvim().health.warn(message)
    else
      nvim().health.warn(message)
    end
  end
  report(string.format("discovered %d skill%s", #skills, #skills == 1 and "" or "s"), true)
  if inject_enabled then
    local catalog, catalog_error = Skills.inject(skills)
    if catalog == nil then
      nvim().health.warn("injected skill catalog: " .. (catalog_error or "could not build catalog"))
      return
    end
    nvim().health.info(string.format("injected skill catalog: %d/8000 bytes", #catalog.text))
    if #catalog.truncated > 0 then
      nvim().health.warn("injected skill catalog shortened descriptions: " .. table.concat(catalog.truncated, ", "))
    end
    if #catalog.omitted > 0 then
      nvim().health.warn("injected skill catalog omitted skills: " .. table.concat(catalog.omitted, ", "))
    end
  end
end

---@param config louiselm.health.Configuration
local function check_capture(config)
  if not Config.enabled(config.config, "capture") then
    nvim().health.info(
      "Desktop capture is disabled; set capture.enabled = true. Requires a recorder and louiselm-capture; see :help louiselm-config-capture. Audio is stored locally; receiver, transcription and push are separate service opt-ins."
    )
    return
  end
  local capture = type(config.config) == "table" and config.config.capture or nil
  capture = type(capture) == "table" and capture or {}
  local commands = {
    { label = "capture recorder", command = (capture.recorder or { "pw-record" })[1] },
    { label = "capture service", command = (capture.service or { "louiselm-capture" })[1] },
  }
  for _, item in ipairs(commands) do
    if nvim().fn.executable(item.command) == 1 then
      report(item.label .. " is executable: " .. item.command, true)
    else
      nvim().health.warn(
        item.label
          .. " is not executable: "
          .. item.command
          .. "; install it manually, then rerun :checkhealth louiselm (:help louiselm-config-capture)"
      )
    end
  end
end

local function stop_phone_probe(config)
  local probe = config.phone_probe
  config.phone_probe = nil
  if probe == nil then
    return
  end
  probe.timer:stop()
  probe.timer:close()
  if probe.process ~= nil and not probe.process:is_closing() then
    probe.process:kill(9)
  end
end

---@param config louiselm.health.Configuration
local function check_phone_helper(config)
  stop_phone_probe(config)
  if not Config.enabled(config.config, "phone_control") then
    nvim().health.info(
      "Phone Session actions are off by default. Approved Sessions are read-only. Add phone_control = { enabled = true }, inside setup() and approve Operate Sessions in :LouiselmPhone to allow actions."
    )
    return
  end
  local editor = nvim()
  local capture = type(config.config) == "table" and config.config.capture or nil
  local service = type(capture) == "table" and capture.service or Config.schema.fields.capture.fields.service.default
  ---@cast service string[] -- The validated capture schema supplies an argv prefix.
  local instruction =
    "check capture.service and its arguments; if needed, install a matching helper manually (capture-service/README.md), then rerun :checkhealth louiselm"
  if editor.fn.executable(service[1]) ~= 1 then
    editor.health.warn("Phone Send helper is not executable: " .. service[1] .. "; " .. instruction)
    return
  end
  local cwd, timer = editor.uv.cwd(), editor.uv.new_timer()
  if cwd == nil or timer == nil then
    if timer ~= nil then
      timer:close()
    end
    editor.health.warn("Phone Send helper check could not start; " .. instruction)
    return
  end
  local env = {}
  for _, key in ipairs({
    "PATH",
    "HOME",
    "LANG",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
  }) do
    if editor.env[key] ~= nil then
      env[key] = editor.env[key]
    end
  end
  local probe = { timer = timer }
  config.phone_probe = probe
  local argv = editor.list_extend(editor.deepcopy(service), { "phone-control", "verify-process", "--help" })
  local started, process = pcall(editor.system, argv, {
    cwd = cwd,
    env = env,
    clear_env = true,
    stdout = false,
    stderr = false,
  }, function(result)
    if config.phone_probe ~= probe then
      return
    end
    probe.timer:stop()
    editor.schedule(function()
      if configuration ~= config or config.phone_probe ~= probe then
        return
      end
      local timed_out = probe.timed_out
      stop_phone_probe(config)
      local message, level
      if timed_out or result.signal ~= 0 then
        message = "Phone Send helper check could not determine whether phone-control verify-process --help is available; "
          .. instruction
        level = editor.log.levels.WARN
      elseif result.code ~= 0 then
        message = "Phone Send helper check: capture.service phone-control verify-process --help exited with code "
          .. result.code
          .. "; the helper may be older or its command/arguments may be invalid; "
          .. instruction
        level = editor.log.levels.WARN
      else
        message =
          "Phone Send helper: capture.service phone-control verify-process --help exited successfully; Send readiness was not checked"
        level = editor.log.levels.INFO
      end
      editor.notify("louiselm health: " .. message, level)
    end)
  end)
  if not started or process == nil then
    stop_phone_probe(config)
    editor.health.warn("Phone Send helper check could not start; " .. instruction)
    return
  end
  probe.process = process
  local timer_started = timer:start(5000, 0, function()
    probe.timed_out = true
    if not process:is_closing() then
      process:kill(9)
    end
  end)
  if not timer_started then
    stop_phone_probe(config)
    editor.health.warn("Phone Send helper check could not start; " .. instruction)
    return
  end
  editor.health.info(
    "Phone Send helper: checking capture.service phone-control verify-process --help; result will be notified"
  )
end

local function check_optional(config)
  local health = nvim().health
  if Config.enabled(config.config, "beads") then
    if nvim().fn.executable("br") == 1 then
      local editor = nvim()
      local workspace = editor.fs.find(".beads", { path = editor.fn.getcwd(), upward = true, type = "directory" })[1]
      if workspace == nil then
        health.warn(
          "Beads inspection is blocked here: select an existing .beads workspace; never initialized automatically"
        )
      else
        health.ok("Beads inspection: br is executable and an existing workspace is available")
      end
    else
      health.warn("Beads inspection is blocked: install br manually, then rerun :checkhealth louiselm")
    end
    health.info(
      "bvr is needed only for Beads Provenance correlations; basic inspection needs only br. See :help louiselm-config-beads."
    )
  else
    health.info(
      "Beads inspection is disabled; set beads.enabled = true. Requires br and an existing .beads workspace; see :help louiselm-config-beads."
    )
  end
  if not Config.enabled(config.config, "attention") then
    health.info(
      "attention is disabled; set attention.enabled = true. Requires the corresponding local service capability; see :help louiselm-optional-capabilities."
    )
  else
    health.info(
      "attention is enabled in the editor. Configure the service separately; this setting cannot start or reconfigure a shared daemon. See :help louiselm-optional-capabilities."
    )
    local editor = nvim()
    local root = editor.env.LOUISELM_CAPTURE_STATE_DIR
    if root == nil or root == "" then
      root = editor.env.XDG_STATE_HOME
    end
    if root == nil or root == "" then
      root = editor.fs.joinpath(editor.fn.expand("~"), ".local", "state")
    end
    local path = editor.fs.joinpath(root, "louiselm", "workflow", "attention.sock")
    local stat = editor.uv.fs_stat(path)
    if stat == nil or stat.type ~= "socket" then
      health.warn(
        "attention is blocked: no service socket at " .. path .. "; enable the service capability and start it manually"
      )
    else
      health.info("attention service socket exists; authentication and operation readiness are checked on use")
    end
  end
end

local function check_profiles(config)
  local editor = nvim()
  local profile = require("louiselm.profile")
  local source = type(config) == "table" and config.profile_file or nil
  for name, agent in editor.spairs(configured_agents(config) or {}) do
    local result = profile.check(editor.uv, agent, source, false)
    local message = name .. " profile: " .. result.status
    if result.path then
      message = message .. " at " .. result.path
    end
    if result.reason then
      message = message .. ". " .. result.reason
    end
    if not source then
      editor.health.info(message)
    elseif result.status == "delivered" then
      editor.health.ok(message)
    else
      editor.health.warn(message)
    end
  end
end

---Register the configuration that `:checkhealth louiselm` should inspect.
---@param config unknown Validated user configuration. The table is only read.
---@param schema louiselm.schema.Schema Normalized schema used for validation.
---@return boolean registered True when the registration arguments are valid.
---@return string? error_message Why registration failed.
function M.configure(config, schema)
  if type(schema) ~= "table" or schema.type ~= "table" or type(schema.fields) ~= "table" then
    return false, "health configuration requires a normalized schema"
  end
  local previous = configuration and configuration.config
  if type(previous) == "table" and previous.profile_file and not (type(config) == "table" and config.profile_file) then
    nvim().notify(
      "louiselm: profile_file is off. Native links remain active. Use :checkhealth louiselm to review paths and unlink only verified profile links.",
      nvim().log.levels.WARN
    )
  end
  M.reset()
  configuration = { config = nvim().deepcopy(config), schema = schema }
  return true
end

---Forget the configuration used by the healthcheck.
---@return boolean cleared Always true.
function M.reset()
  if configuration ~= nil then
    stop_phone_probe(configuration)
  end
  configuration = nil
  return true
end

---Run the LouiseLM healthcheck discovered by `:checkhealth`.
---@return boolean checked False on native Windows or before setup.
function M.check()
  local health = nvim().health
  health.start("louiselm")
  health.info(systems)
  if require("louiselm.is_windows")() then
    health.error(M.WINDOWS_ERROR)
    return false
  end
  if nvim().fn.has("nvim-0.13") == 0 then
    health.error(M.VERSION_ERROR)
    return false
  end
  health.info(M.WINDOWS_ERROR)
  if configuration == nil then
    health.warn("LouiseLM has not been configured; run setup() before checking configuration")
    return false
  end

  check_configuration(configuration)
  check_agents(configuration)
  check_skills(configuration)
  check_capture(configuration)
  check_phone_helper(configuration)
  check_optional(configuration)
  check_profiles(configuration.config)
  health.info(require("louiselm.ui.session_control").PROTECTION_BLOCKER)
  report(
    "turn recording requires sqlite3 >= 3.38 with JSON support on PATH (features verified at each write)",
    nvim().fn.executable("sqlite3") == 1
  )
  return true
end

return M
