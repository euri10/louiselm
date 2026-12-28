local M = {}
local Picker = require("louiselm.ui.picker")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function absolute(path)
  return nvim.fs.normalize(nvim.fn.fnamemodify(path, ":p"), { plain = true })
end

---@param root? string Directory to scan; defaults to the current working directory.
---@return string? path Normalized directory path.
---@return string? error_message Validation or filesystem error.
local function normalize_root(root)
  if root == nil then
    root = nvim.fn.getcwd()
  end
  if type(root) ~= "string" or root == "" then
    return nil, "file context root must be a non-empty string"
  end
  local path = absolute(root)
  local stat = nvim.uv.fs_stat(path)
  if stat == nil or stat.type ~= "directory" then
    return nil, "file context root is not an existing directory"
  end
  return path
end

---List project files below a directory.
---@param root? string Directory to scan; defaults to the current working directory.
---@return string[]? paths Sorted absolute file paths, or nil on failure.
---@return string? error_message Validation or filesystem error.
function M.list(root)
  local path, root_error = normalize_root(root)
  if path == nil then
    return nil, root_error
  end
  local files = {}
  local entries = nvim.fs.dir(path, {
    plain = true,
    depth = math.huge,
    err = true,
    skip = function(name)
      return nvim.fs.basename(name) ~= ".git"
    end,
  })
  for name, kind, err in entries do
    if err and not kind then
      return nil, "could not scan file context root"
    end
    if kind == "file" and nvim.fs.basename(name) ~= ".git" then
      files[#files + 1] = nvim.fs.joinpath(path, name)
    end
  end
  table.sort(files)
  return files
end

---Build a context item pointing at one file.
---@param path string Absolute or relative file path.
---@return louiselm.ui.ContextItem? item File context, or nil on invalid input.
---@return string? error_message Validation error.
function M.context(path)
  if type(path) ~= "string" or path == "" then
    return nil, "file context path must be a non-empty string"
  end
  path = absolute(path)
  return { label = "file: " .. path, text = "Referenced file: " .. path }
end

---Pick a file through Neovim's configured UI picker.
---@param root? string Directory to scan; defaults to the current working directory.
---@param callback fun(path: string?, error_message?: string) Called once with the selection.
---@return boolean started True when the picker was opened.
---@return string? error_message Validation or filesystem error.
function M.pick(root, callback)
  if type(callback) ~= "function" then
    return false, "file context callback must be a function"
  end
  local files, list_error = M.list(root)
  if files == nil then
    callback(nil, list_error)
    return false, list_error
  end
  Picker.select(files, { prompt = "louiselm file: " }, function(choice)
    callback(choice)
  end)
  return true
end

return M
