---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

---Read the Python owner stub's reports, failing on malformed records.
---@param directory string
---@return table[]
return function(directory)
  local path = directory .. "/owner-reports.jsonl"
  local _, _, code = nvim.uv.fs_stat(path)
  if code == "ENOENT" then
    return {}
  end
  -- Binary mode keeps the field after the last newline. It may still be growing,
  -- even when the bytes so far happen to form valid JSON.
  local lines = nvim.fn.readfile(path, "b")
  local reports = {}
  for i = 1, #lines - 1 do
    reports[i] = nvim.json.decode(lines[i])
  end
  return reports
end
