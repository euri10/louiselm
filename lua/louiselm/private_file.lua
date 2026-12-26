local M = {}

---Publish bytes through a private temporary file; retain the destination on failure.
---The caller owns directory creation, encoding, and any post-publication work.
---@param uv table Libuv filesystem operations.
---@param path string Destination path.
---@param content string Encoded file bytes.
---@param name string File description used in returned errors.
---@param rename_action "replace"|"publish"|"create"|"unique" Use create for an exclusive destination or unique to allow a suffix on collision.
---@return boolean written
---@return string? error_message Failed filesystem operation and its detail.
---@return string? destination Actual path for successful exclusive writes.
function M.write(uv, path, content, name, rename_action)
  local file, temporary_or_error = uv.fs_mkstemp(path .. ".tmp-XXXXXX")
  if file == nil then
    return false, "could not create temporary " .. name .. ": " .. tostring(temporary_or_error)
  end
  local temporary = temporary_or_error
  local written, write_error = uv.fs_write(file, content, 0)
  if written ~= #content then
    uv.fs_close(file)
    uv.fs_unlink(temporary)
    return false, "could not write " .. name .. ": " .. tostring(write_error or "short write")
  end
  local synced, sync_error = uv.fs_fsync(file)
  if not synced then
    uv.fs_close(file)
    uv.fs_unlink(temporary)
    return false, "could not sync " .. name .. ": " .. tostring(sync_error)
  end
  local closed, close_error = uv.fs_close(file)
  if not closed then
    uv.fs_unlink(temporary)
    return false, "could not close " .. name .. ": " .. tostring(close_error)
  end
  if rename_action == "create" or rename_action == "unique" then
    local linked, link_error, code = uv.fs_link(temporary, path)
    if rename_action == "unique" and code == "EEXIST" then
      -- Reuse mkstemp's suffix without rewriting the bytes. Both links are exclusive.
      local stem, extension = path:match("^(.*)(%.[^./]+)$")
      path = (stem or path) .. "-" .. temporary:sub(-6) .. (extension or "")
      linked, link_error = uv.fs_link(temporary, path)
    end
    local removed, unlink_error = uv.fs_unlink(temporary)
    if not linked then
      return false, "could not create " .. name .. ": " .. tostring(link_error)
    end
    if not removed then
      return false, "could not unlink temporary " .. name .. ": " .. tostring(unlink_error)
    end
    return true, nil, path
  end
  local renamed, rename_error = uv.fs_rename(temporary, path)
  if not renamed then
    uv.fs_unlink(temporary)
    return false, "could not " .. rename_action .. " " .. name .. ": " .. tostring(rename_error)
  end
  return true, nil
end

---@diagnostic disable-next-line: undefined-global -- Neovim filesystem and main loop.
local nvim = vim

local function has_code(err, code)
  return type(err) == "string" and err:match("^" .. code .. ":") ~= nil
end

local function mkdir_private(path, callback)
  nvim.uv.fs_mkdir(path, 448, function(err)
    if err == nil or has_code(err, "EEXIST") then
      callback(true)
    elseif has_code(err, "ENOENT") then
      local parent = nvim.fs.dirname(path)
      if parent == nil or parent == path then
        callback(false)
        return
      end
      mkdir_private(parent, function(ok)
        if not ok then
          callback(false)
          return
        end
        nvim.uv.fs_mkdir(path, 448, function(retry_error)
          callback(retry_error == nil or has_code(retry_error, "EEXIST"))
        end)
      end)
    else
      callback(false)
    end
  end)
end

---Prepare or verify an owned 0700 directory, single-link 0600 database and sidecars.
---@param self { directory: string, path: string, lstat_sidecar: function } Store paths and asynchronous sidecar lookup.
---@param create boolean Allow creation of absent directory and file.
---@param callback fun(ok:boolean, journal:boolean) Main-loop result. False refuses access.
function M.prepare_sqlite(self, create, callback)
  local journal = false
  local function finish(ok)
    nvim.schedule(function()
      callback(ok, journal)
    end)
  end
  local function private_file(stat, links)
    return stat ~= nil
      and stat.type == "file"
      and stat.uid == nvim.uv.getuid()
      and stat.nlink == links
      and stat.mode % 512 == 384
  end
  local suffixes = { "-journal", "-wal", "-shm" }
  local function sidecars(index, rechecked)
    if index > #suffixes then
      finish(true)
      return
    end
    local suffix = suffixes[index]
    self.lstat_sidecar(self.path .. suffix, function(err, stat)
      -- SQLite DELETE can unlink the journal during lstat. Check the name
      -- once more, never authorize the zero-link inode or retry a write.
      if suffix == "-journal" and not rechecked and err == nil and private_file(stat, 0) then
        sidecars(index, true)
      elseif (err == nil and private_file(stat, 1)) or has_code(err, "ENOENT") then
        if suffix == "-journal" then
          journal = err == nil
        end
        sidecars(index + 1)
      else
        finish(false)
      end
    end)
  end
  local function check_file()
    nvim.uv.fs_lstat(self.path, function(err, stat)
      if err ~= nil or not private_file(stat, 1) then
        finish(false)
        return
      end
      sidecars(1)
    end)
  end
  local function check_directory()
    nvim.uv.fs_lstat(self.directory, function(err, stat)
      if err ~= nil or stat.type ~= "directory" or stat.uid ~= nvim.uv.getuid() or stat.mode % 512 ~= 448 then
        finish(false)
        return
      end
      if not create then
        check_file()
        return
      end
      nvim.uv.fs_open(self.path, "wx", 384, function(open_error, fd)
        if fd ~= nil then
          nvim.uv.fs_close(fd, function(close_error)
            if close_error == nil then
              check_file()
            else
              finish(false)
            end
          end)
        elseif has_code(open_error, "EEXIST") then
          check_file()
        else
          finish(false)
        end
      end)
    end)
  end
  if create then
    mkdir_private(self.directory, function(ok)
      if ok then
        check_directory()
      else
        finish(false)
      end
    end)
  else
    check_directory()
  end
end

return M
