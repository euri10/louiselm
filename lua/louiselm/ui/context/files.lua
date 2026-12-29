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

-- Runs in a libuv worker with its own Lua state. Keep traversal, path building
-- and sorting off the editor loop even without an external file finder.
local function collect(root, listing, git)
  ---@diagnostic disable-next-line: undefined-global -- Neovim injects vim into worker threads.
  local editor = vim
  local files = {}
  if listing then
    for name in listing:gmatch("[^%z]+") do
      local path = editor.fs.joinpath(root, name)
      -- Git's index can include removed paths and submodule directories.
      if not git or (editor.uv.fs_lstat(path) or {}).type == "file" then
        files[#files + 1] = path
      end
    end
  else
    for name, kind, err in
      editor.fs.dir(root, {
        plain = true,
        depth = math.huge,
        err = true,
        skip = function(name)
          return name:match("[^/]+$") ~= ".git"
        end,
      })
    do
      -- Without a kind the root itself failed. Skip an unreadable subfolder.
      if err and not kind then
        return nil, "could not scan file context root"
      end
      local base = name:match("[^/]+$")
      if base == ".gitignore" or base == ".ignore" or base == ".rgignore" then
        return nil, "cannot apply ignore rules here. Enter the file path manually."
      end
      if kind == "file" and base ~= ".git" then
        files[#files + 1] = editor.fs.joinpath(root, name)
      end
    end
  end
  table.sort(files)
  return editor.mpack.encode(files)
end

---List project files below a directory without blocking the editor.
---@param root? string Directory to scan; defaults to the current working directory.
---@param callback fun(paths: string[]?, error_message?: string) Receives sorted absolute paths on the main loop.
---@return fun()? cancel Stop the search and suppress late delivery.
---@return string? error_message Validation or launch error.
function M.list(root, callback)
  if type(callback) ~= "function" then
    return nil, "file context callback must be a function"
  end
  local path, root_error = normalize_root(root)
  if path == nil then
    return nil, root_error
  end
  local cancelled, process
  local finish = nvim.schedule_wrap(function(encoded, err)
    if not cancelled then
      callback(encoded and nvim.mpack.decode(encoded) or nil, err)
    end
  end)
  local work = nvim.uv.new_work(collect, finish)
  local command
  if nvim.fn.executable("rg") == 1 then
    command =
      { "rg", "--no-config", "--threads=1", "--files", "--null", "--hidden", "--no-require-git", "--glob", "!.git" }
  elseif nvim.fn.executable("git") == 1 then
    command = { "git", "-c", "core.fsmonitor=false", "ls-files", "-z", "--cached", "--others", "--exclude-standard" }
  end
  if command then
    local ok, child = pcall(nvim.system, command, { cwd = path, text = false }, function(result)
      process = nil
      if cancelled then
        return
      end
      -- ripgrep exits 2 for one unreadable subfolder but still lists the rest.
      local partial = result.code == 2 and (result.stdout or "") ~= ""
      if result.code == 0 or (command[1] == "rg" and (result.code == 1 or partial)) then
        work:queue(path, result.stdout or "", command[1] == "git")
      elseif command[1] == "git" and result.code == 128 then
        work:queue(path)
      else
        finish(nil, "could not scan file context root")
      end
    end)
    if not ok then
      return nil, "could not start file search"
    end
    process = child
  else
    work:queue(path)
  end
  return function()
    cancelled = true
    if process and not process:is_closing() then
      process:kill(15)
    end
  end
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
  if path:find("[\r\n]") then
    return nil, "a file path with a line break cannot be staged"
  end
  return { label = "path: " .. path, text = "File path: " .. path }
end

---Pick a file through Neovim's configured UI picker.
---@param root? string Directory to scan; defaults to the current working directory.
---@param callback fun(path: string?, error_message?: string) Called once with the selection.
---@param ready? fun(): boolean Check the owner just before presenting the list.
---@return fun()? cancel Cancel a pending scan before the picker opens.
---@return string? error_message Validation or launch error.
function M.pick(root, callback, ready)
  if type(callback) ~= "function" then
    return nil, "file context callback must be a function"
  end
  return M.list(root, function(files, err)
    if ready and not ready() then
      return
    end
    if not files or #files == 0 then
      callback(nil, err or "no files found")
      return
    end
    Picker.select(files, { prompt = "louiselm file path: " }, function(choice)
      callback(choice)
    end)
  end)
end

return M
