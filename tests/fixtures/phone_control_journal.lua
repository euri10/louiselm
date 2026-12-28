local MiniTest = require("mini.test")
local Journal = require("louiselm.phone_control.action_journal")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function prepare_owner(binary, directory, initialized)
  local env = {
    LOUISELM_CAPTURE_CONFIG_DIR = directory,
    LOUISELM_CAPTURE_DATA_DIR = directory,
    LOUISELM_CAPTURE_STATE_DIR = directory,
  }
  local tls = directory .. "/louiselm/capture/tls"
  if initialized then
    -- Use real personal startup, isolated from the desktop registrar and /run.
    env.XDG_STATE_HOME = directory
    env.LOUISELM_RECEIVER_ENABLED = "true"
    env.LOUISELM_PHONE_CONTROL_ENABLED = "true"
    env.PATH = "/usr/bin:/bin"
    local command = { binary, "serve" }
    if nvim.env.LOUISELM_TEST_PHONE_NAMESPACE ~= "1" then
      command = {
        "unshare",
        "-Ucmn",
        "--keep-caps",
        "--propagation",
        "private",
        "--",
        "/bin/sh",
        "-ec",
        'mount -t tmpfs tmpfs /run; ip link set lo up; exec setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all "$1" serve',
        "sh",
        binary,
      }
    end
    local service = nvim.system(command, { clear_env = true, env = env, text = true, timeout = 15000 })
    local ready = nvim.wait(10000, function()
      return nvim.uv.fs_stat(directory .. "/louiselm/workflow/phone-control-admin.sock") ~= nil or service:is_closing()
    end)
    if not service:is_closing() then
      service:kill(15)
    end
    local result = service:wait()
    assert(ready and result.signal == 15, result.stderr)
    local guard = nvim.json.decode(table.concat(nvim.fn.readfile(tls .. "/phone-action-owner.json"), "\n"))
    return assert(guard.receiver_identity), assert(guard.generation)
  end

  for _, args in ipairs({
    { "configure-network", "--profile", "lan", "--bind", "192.168.1.20:7391", "--url", "https://192.168.1.20:7391" },
    { "pair", "--svg", directory .. "/pairing.svg" },
  }) do
    local result = nvim
      .system(nvim.list_extend({ binary }, args), { clear_env = true, env = env, text = true, timeout = 10000 })
      :wait()
    assert(result.code == 0, result.stderr)
  end
  assert(nvim.uv.fs_stat(tls .. "/receiver-key.pem"))
  assert(nvim.uv.fs_stat(tls .. "/receiver-cert.pem"))
  assert(nvim.uv.fs_stat(tls .. "/phone-action-owner.json.lock") == nil)
  assert(nvim.uv.fs_stat(directory .. "/louiselm/workflow/phone-action-owner") == nil)
  return string.rep("02", 32), string.rep("09", 16)
end

return function(initialized)
  require("needs_linux")("Capture and isolated namespaces")
  local binary = nvim.env.LOUISELM_TEST_CAPTURE
  if binary == nil or binary == "" then
    MiniTest.skip("Skipped. Set LOUISELM_TEST_CAPTURE to the built capture executable.")
  end
  binary = nvim.fn.fnamemodify(binary, ":p")
  local journal = Journal.new({ service = { binary } })
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  MiniTest.finally(function()
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    assert(journal:dispose())
  end)
  local directory = require("tests.fixtures.phone_socket_directory")()
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local receiver, generation = prepare_owner(binary, directory, initialized)
  return journal, receiver, generation, directory
end
