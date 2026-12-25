---Read a stable, bounded regular file without blocking the editor.
---@diagnostic disable-next-line: undefined-global -- Neovim owns filesystem and scheduling.
local nvim = vim
local M = {}

local function same_file(a, b)
  return a
    and b
    and a.type == "file"
    and b.type == "file"
    and a.dev == b.dev
    and a.ino == b.ino
    and a.size == b.size
    and a.mtime.sec == b.mtime.sec
    and a.mtime.nsec == b.mtime.nsec
    and a.ctime.sec == b.ctime.sec
    and a.ctime.nsec == b.ctime.nsec
end

---Read one regular file, refusing replacements and changes during the read.
---@param filename string Absolute source path.
---@param remaining integer Maximum accepted file size in bytes.
---@param callback fun(bytes: string?, status: string) Called on the main loop after descriptor cleanup.
function M.read(filename, remaining, callback)
  local uv = nvim.uv
  uv.fs_lstat(
    filename,
    nvim.schedule_wrap(function(stat_error, before)
      if stat_error or not before then
        callback(nil, stat_error and stat_error:match("ENOENT") and "missing" or "unreadable")
        return
      end
      if before.type ~= "file" then
        callback(nil, "unsupported")
        return
      end
      if before.size > remaining then
        callback(nil, "byte_limit")
        return
      end
      -- A raced replacement with a FIFO must not block a libuv worker on open.
      local flags = uv.constants.O_RDONLY + (uv.constants.O_NONBLOCK or 0)
      uv.fs_open(
        filename,
        flags,
        0,
        nvim.schedule_wrap(function(open_error, fd)
          if open_error or not fd then
            callback(nil, "unreadable")
            return
          end
          local function finish(bytes, status)
            uv.fs_close(
              fd,
              nvim.schedule_wrap(function(close_error)
                if close_error then
                  callback(nil, "unreadable")
                else
                  callback(bytes, status)
                end
              end)
            )
          end
          uv.fs_fstat(
            fd,
            nvim.schedule_wrap(function(open_stat_error, opened)
              if open_stat_error or not same_file(before, opened) then
                finish(nil, "changed")
                return
              end
              uv.fs_read(
                fd,
                before.size,
                0,
                nvim.schedule_wrap(function(read_error, bytes)
                  if read_error or bytes == nil then
                    finish(nil, "unreadable")
                    return
                  end
                  uv.fs_fstat(
                    fd,
                    nvim.schedule_wrap(function(end_error, after)
                      if end_error or not same_file(before, after) or #bytes ~= before.size then
                        finish(nil, "changed")
                        return
                      end
                      uv.fs_lstat(
                        filename,
                        nvim.schedule_wrap(function(path_error, current)
                          if path_error or not same_file(before, current) then
                            finish(nil, "changed")
                            return
                          end
                          finish(bytes, "ok")
                        end)
                      )
                    end)
                  )
                end)
              )
            end)
          )
        end)
      )
    end)
  )
end

return M
