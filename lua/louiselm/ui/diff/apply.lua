local Path = require("louiselm.permission.path")
local M = {}

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.ui.DiffReplacement
---@field old string Exact text the agent expects to find.
---@field new string Text that takes its place.
---@field all? boolean Replace every occurrence; absent replaces only the first.

---@class louiselm.ui.DiffEdit
---@field path string File to inspect.
---@field diff? string Unified diff for one file.
---@field content? string Replacement file content.
---@field replacement? louiselm.ui.DiffReplacement Exact-text replacement of one fragment.

---@class louiselm.ui.DiffPreview
---@field path string File being previewed.
---@field original string Content read before the preview.
---@field proposed string Content proposed by the agent.
---@field diff string Unified diff between original and proposed content.

local function split_lines(value, keep_newline)
  local lines = {}
  local start = 1
  while start <= #value do
    local newline = value:find("\n", start, true)
    if newline == nil then
      lines[#lines + 1] = value:sub(start)
      break
    end
    lines[#lines + 1] = value:sub(start, keep_newline and newline or newline - 1)
    start = newline + 1
  end
  return lines
end

---@param path unknown
---@return string? normalized_path
---@return string? error_message
local function normalize_path(path)
  if type(path) ~= "string" or path == "" then
    return nil, "diff path must be a non-empty string"
  end
  return nvim.fs.abspath(path, { cwd = nvim.fn.getcwd(), plain = true })
end

---Read the original text. A new file has empty content for an insertion.
---@param path string
---@return string? content
---@return string? error_message
---@return boolean? missing True only if the file did not exist.
function M.read(path)
  local normalized, path_error = normalize_path(path)
  if normalized == nil then
    return nil, path_error
  end
  local stat, _, code = nvim.uv.fs_stat(normalized)
  if stat == nil then
    if code == "ENOENT" then
      return "", nil, true
    end
    return nil, "could not inspect diff file"
  end
  if stat.type ~= "file" then
    return nil, "diff path is not a regular file"
  end
  local fd, open_error = nvim.uv.fs_open(normalized, "r", 420)
  if fd == nil then
    return nil, "could not read diff file: " .. tostring(open_error)
  end
  local content, read_error = nvim.uv.fs_read(fd, stat.size, 0)
  nvim.uv.fs_close(fd)
  if content == nil then
    return nil, "could not read diff file: " .. tostring(read_error)
  end
  return content
end

---@param original string
---@param value string
---@return string? proposed
---@return string? error_message
---@return boolean? mismatch Whether the patch requires different original text.
local function apply_unified_diff(original, value)
  local old_lines = split_lines(original, true)
  local patch_lines = split_lines(value)
  local result = {}
  local old_cursor = 1
  local found_hunk = false
  local index = 1

  while index <= #patch_lines do
    local line = patch_lines[index]
    local old_start, old_count, new_count = line:match("^@@ %-(%d+),?(%d*) %+%d+,?(%d*) @@")
    if old_start ~= nil then
      found_hunk = true
      old_start = tonumber(old_start)
      old_count = tonumber(old_count) or 1
      new_count = tonumber(new_count) or 1
      -- An empty range names the line before the insertion, including line zero.
      if old_count == 0 then
        old_start = old_start + 1
      end
      if old_start < old_cursor or old_start > #old_lines + 1 then
        return nil, "diff hunk starts outside the original file", true
      end
      while old_cursor < old_start do
        result[#result + 1] = old_lines[old_cursor]
        old_cursor = old_cursor + 1
      end

      local consumed_old = 0
      local produced_new = 0
      index = index + 1
      while index <= #patch_lines and patch_lines[index]:sub(1, 2) ~= "@@" do
        local patch_line = patch_lines[index]
        local prefix = patch_line:sub(1, 1)
        if prefix ~= " " and prefix ~= "-" and prefix ~= "+" then
          return nil, "diff contains an unsupported line"
        end
        -- The marker describes only the preceding line, on the side(s) it belongs to.
        local text = patch_line:sub(2)
        if patch_lines[index + 1] == "\\ No newline at end of file" then
          index = index + 1
        else
          text = text .. "\n"
        end
        if prefix ~= "+" then
          if old_lines[old_cursor] ~= text then
            local kind = prefix == "-" and "deletion" or "context"
            return nil, "diff " .. kind .. " does not match the original file", true
          end
          old_cursor = old_cursor + 1
          consumed_old = consumed_old + 1
        end
        if prefix ~= "-" then
          result[#result + 1] = text
          produced_new = produced_new + 1
        end
        index = index + 1
      end
      if consumed_old ~= old_count or produced_new ~= new_count then
        return nil, "diff hunk line counts do not match"
      end
    elseif found_hunk and (line:match("^diff ") ~= nil or line:match("^%-%-%- ") ~= nil) then
      return nil, "diff must contain one file"
    else
      index = index + 1
    end
  end

  if not found_hunk then
    return nil, "diff must contain a unified hunk"
  end
  while old_cursor <= #old_lines do
    result[#result + 1] = old_lines[old_cursor]
    old_cursor = old_cursor + 1
  end
  for i = 1, #result - 1 do
    if result[i]:sub(-1) ~= "\n" then
      return nil, "diff would join lines without a newline", true
    end
  end
  return table.concat(result)
end

---@param value unknown Replacement payload, if the agent sent one.
---@return louiselm.ui.DiffReplacement? replacement Nil when absent or invalid.
---@return string? error_message Validation error; nil when the payload was simply absent.
local function normalize_replacement(value)
  if value == nil then
    return nil
  end
  if type(value) ~= "table" then
    return nil, "diff edit replacement must be a table"
  end
  if type(value.old) ~= "string" or value.old == "" then
    return nil, "diff edit replacement must have non-empty old text"
  end
  if type(value.new) ~= "string" then
    return nil, "diff edit replacement must have new text"
  end
  if value.all ~= nil and type(value.all) ~= "boolean" then
    return nil, "diff edit replacement all must be a boolean"
  end
  return { old = value.old, new = value.new, all = value.all == true }
end

---@param original string Current file content.
---@param replacement louiselm.ui.DiffReplacement Exact-text replacement.
---@return string? proposed Content with the replacement applied.
---@return string? error_message Set when the old text is absent.
---@return boolean? mismatch Whether the original lacks the expected text.
local function apply_replacement(original, replacement)
  local start = original:find(replacement.old, 1, true)
  if start == nil then
    return nil, "diff edit replacement text is not in the file", true
  end
  local parts = {}
  local position = 1
  while start ~= nil do
    parts[#parts + 1] = original:sub(position, start - 1)
    parts[#parts + 1] = replacement.new
    position = start + #replacement.old
    start = replacement.all and original:find(replacement.old, position, true) or nil
  end
  parts[#parts + 1] = original:sub(position)
  return table.concat(parts)
end

---@param edit unknown Agent file-edit payload.
---@return louiselm.ui.DiffEdit? normalized_edit
---@return string? error_message
function M.normalize(edit)
  if type(edit) ~= "table" then
    return nil, "diff edit must be a table"
  end
  local path, path_error = normalize_path(edit.path or edit.filePath or edit.file_path)
  if path == nil then
    return nil, path_error
  end
  local diff = edit.diff
  local content = edit.content or edit.newText or edit.new_text
  local replacement, replacement_error = normalize_replacement(edit.replacement)
  if replacement_error ~= nil then
    return nil, replacement_error
  end
  if diff ~= nil and type(diff) ~= "string" then
    return nil, "diff edit diff must be a string"
  end
  if content ~= nil and type(content) ~= "string" then
    return nil, "diff edit content must be a string"
  end
  local provided = 0
  if diff ~= nil then
    provided = provided + 1
  end
  if content ~= nil then
    provided = provided + 1
  end
  if replacement ~= nil then
    provided = provided + 1
  end
  if provided > 1 then
    return nil, "diff edit must contain only one of diff, content, or replacement"
  end
  if provided == 0 then
    return nil, "diff edit must contain a diff, content, or replacement"
  end
  return { path = path, diff = diff, content = content, replacement = replacement }
end

---@alias louiselm.ui.DiffConflict "missing"|"mismatch"|"unreadable"|"multiple"

---Build a file preview from an ACP edit payload without changing the file.
---@param edit louiselm.ui.DiffEdit Agent file-edit payload.
---@return louiselm.ui.DiffPreview? preview Preview, or nil on invalid input or filesystem error.
---@return string? error_message Validation or filesystem error.
---@return louiselm.ui.DiffConflict? conflict Why the original text could not match.
function M.preview(edit)
  local normalized, normalize_error = M.normalize(edit)
  if normalized == nil then
    return nil, normalize_error
  end
  local original, read_error, missing = M.read(normalized.path)
  if original == nil then
    return nil, read_error, "unreadable"
  end
  local proposed = normalized.content
  if proposed == nil then
    local err, mismatch
    if normalized.replacement ~= nil then
      proposed, err, mismatch = apply_replacement(original, normalized.replacement)
    else
      proposed, err, mismatch = apply_unified_diff(original, normalized.diff)
    end
    if proposed == nil then
      return nil, err, mismatch and (missing and "missing" or "mismatch") or nil
    end
  end
  return {
    path = normalized.path,
    original = original,
    proposed = proposed,
    diff = nvim.text.diff(original, proposed, { result_type = "unified", ctxlen = 3 }),
  }
end

---Find loaded file buffers, including hidden files and aliases, without opening the target.
---@param path string Absolute file path.
---@param modified_only? boolean Restrict the search to buffers with unsaved changes.
---@return integer[] buffers Empty when there are no matches.
function M.loaded_buffers(path, modified_only)
  local target = nvim.uv.fs_stat(path)
  local missing = not target and Path.resolve(path)
  local buffers = {}
  for _, info in ipairs(nvim.fn.getbufinfo({ bufloaded = 1, bufmodified = modified_only and 1 or 0 })) do
    if info.name == path then
      buffers[#buffers + 1] = info.bufnr
    elseif info.name ~= "" and nvim.bo[info.bufnr].buftype == "" then
      local file = target and nvim.uv.fs_stat(info.name)
      if
        (target and file and file.dev == target.dev and file.ino == target.ino)
        or (missing and Path.resolve(info.name) == missing)
      then
        buffers[#buffers + 1] = info.bufnr
      end
    end
  end
  return buffers
end

---Check loaded buffers for unsaved work before reviewing or applying a proposal.
---@param path string Absolute file path.
---@return boolean dirty True when a matching buffer has unsaved changes.
function M.has_unsaved_changes(path)
  return #M.loaded_buffers(path, true) > 0
end

---Write a standalone proposal only if the source is unchanged and no buffer has unsaved work.
---@param preview unknown Preview returned by `preview`.
---@return boolean applied True when the proposed content was written.
---@return string? error_message Validation, stale-file, or filesystem error.
function M.apply(preview)
  if type(preview) ~= "table" then
    return false, "diff preview must be a table"
  end
  local path, path_error = normalize_path(preview.path)
  if path == nil then
    return false, path_error
  end
  if type(preview.original) ~= "string" or type(preview.proposed) ~= "string" then
    return false, "diff preview must contain original and proposed content"
  end
  local current, read_error = M.read(path)
  if current == nil then
    return false, read_error
  end
  if current ~= preview.original then
    return false, "file changed since diff preview"
  end
  if M.has_unsaved_changes(path) then
    return false, "buffer has unsaved changes"
  end
  local fd, open_error = nvim.uv.fs_open(path, "w", 420)
  if fd == nil then
    return false, "could not write diff file: " .. tostring(open_error)
  end
  local written, write_error = nvim.uv.fs_write(fd, preview.proposed, 0)
  nvim.uv.fs_close(fd)
  if written ~= #preview.proposed then
    return false, "could not write diff file: " .. tostring(write_error or "short write")
  end
  return true
end

return M
