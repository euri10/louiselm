local Skills = require("louiselm.skills")
local M = {}

---@diagnostic disable-next-line: undefined-global -- Neovim owns UI diagnostics.
local nvim = vim

---Resolve the first-prompt catalog for one new Session. Discovery failures warn without blocking the prompt.
---@param state louiselm.session.State Destination Session.
---@param paths string[] Configured Skill roots.
---@param explicit? string Caller-supplied catalog overriding discovery.
---@return string? catalog Nil when disabled, empty or unavailable.
function M.resolve(state, paths, explicit)
  if state.skills_policy ~= "inject" then
    return nil
  end
  if explicit or #paths == 0 then
    return explicit
  end
  local skills, diagnostics = Skills.discover(paths, state.working_dir)
  for _, diagnostic in ipairs(diagnostics) do
    if diagnostic.code == "missing_dependency" then
      nvim.notify("louiselm: skill injection is unavailable: " .. diagnostic.message, nvim.log.levels.WARN)
      return nil
    end
  end
  if #diagnostics > 0 then
    nvim.notify(
      string.format("louiselm: skill discovery found %d issue(s); run :checkhealth louiselm for details", #diagnostics),
      nvim.log.levels.WARN
    )
  end
  if #skills == 0 then
    return nil
  end
  local catalog, err = Skills.inject(skills)
  if not catalog then
    nvim.notify("louiselm: skill injection is unavailable: " .. err, nvim.log.levels.WARN)
    return nil
  end
  if #catalog.truncated > 0 or #catalog.omitted > 0 then
    nvim.notify(
      string.format(
        "louiselm: injected skill catalog shortened %d description(s) and omitted %d skill(s) to fit 8000 bytes",
        #catalog.truncated,
        #catalog.omitted
      ),
      nvim.log.levels.WARN
    )
  end
  return catalog.text
end

return M
