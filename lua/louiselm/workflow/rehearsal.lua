---Decide whether a completed readiness check may continue after input cleanup.
local M = {}
M.space_error =
  "Insufficient Control broker input space in /run/louiselm (ENOSPC, errno 28). Check capacity before a new Run."

-- Match both the exit status and the complete canonical diagnostic. Never relay stderr.
---@param result unknown Completed staging command.
---@return boolean full Whether the broker reported a staging space failure.
function M.staging_full(result)
  return type(result) == "table"
    and result.code == 7
    and result.stderr
      == '{"schema":"louiselm.operator-error/1","error":"staging_enospc","next_action":"check_input_space"}'
end

---@param removed boolean Whether the private input was removed.
---@param cleanup_error string? Filesystem failure, retained for the operator.
---@param disposed boolean Whether the controller was disposed meanwhile.
---@return boolean? proceed False settles a current check as a failure; nil suppresses a late callback.
---@return string? error_message Cleanup failure, including after disposal.
function M.after_cleanup(removed, cleanup_error, disposed)
  if not removed then
    local message = "Readiness input cleanup failed; paid dispatch refused: " .. tostring(cleanup_error)
    if disposed then
      return nil, message
    end
    return false, message
  end
  if disposed then
    return nil
  end
  return true
end

return M
