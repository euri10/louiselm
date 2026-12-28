---@diagnostic disable-next-line: undefined-global -- Neovim supplies the filesystem API.
local nvim = vim
local M = {}

---Resolve a permission target, including a suffix that has yet to be created.
---@param value string File or directory name.
---@param workspace? string Base for relative names.
---@return string? path Nil if any existing component or parent step cannot be resolved.
function M.resolve(value, workspace)
  if value == "" or value:find("\0", 1, true) or value:match("^%a[%w+.-]*://") then
    return nil
  end
  local path = nvim.fs.abspath(value, { cwd = workspace, plain = true })
  local suffix = ""
  while true do
    -- Let the filesystem walk links and parent components in their original order.
    local real, _, code = nvim.uv.fs_realpath(path)
    if real then
      return nvim.fs.joinpath(real, suffix)
    end
    if code ~= "ENOENT" then
      return nil
    end
    -- Only a genuinely absent component can be part of the new suffix.
    local _, _, missing = nvim.uv.fs_lstat(path)
    local parent, name = path:match("^(.*)/([^/]*)$")
    if missing ~= "ENOENT" or not parent or name == ".." or path == "/" then
      return nil
    end
    if name ~= "." then
      suffix = nvim.fs.joinpath(name, suffix)
    end
    path = parent == "" and "/" or parent
  end
end

return M
