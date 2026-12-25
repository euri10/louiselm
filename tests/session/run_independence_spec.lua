local MiniTest = require("mini.test")
local T = MiniTest.new_set()

T["ordinary Session consumers never load Run modules"] = function()
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    child.stop()
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  local loaded = child.lua([[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local root = vim.fn.tempname()
    vim.env.XDG_STATE_HOME = root
    vim.env.LOUISELM_CAPTURE_STATE_DIR = root
    local api = assert(require("louiselm.session").new({
      mock = { provider = "test", command = vim.v.progpath },
    }))
    local paste = require("louiselm.ui.attention_paste").new()
    for _ = 1, 2 do
      assert(require("louiselm").setup({
        attention = { enabled = true },
      }))
      local commands = vim.api.nvim_get_commands({ builtin = false })
      for _, name in ipairs({ "Chat", "Resume", "Attention", "PickSkill", "CaptureInbox" }) do
        assert(commands["Louiselm" .. name], name)
      end
      for _, name in ipairs({ "Park", "ResumePark", "Preflight" }) do
        assert(not commands["Louiselm" .. name], name)
      end
      local options = { attention = true, attention_paste = paste }
      local chat = assert(require("louiselm.ui.chat").new(api, options))
      chat.attention:seen("ordinary", string.rep("a", 32))
      local inbox = assert(require("louiselm.ui.attention_view").open())
      local phone = assert(require("louiselm.phone_control").start({}, api))
      assert(phone.controller:attach(string.rep("1", 32)))
      assert(phone.controller:attach(string.rep("2", 32)))
      assert(phone:dispose())
      assert(inbox:dispose())
      assert(chat:dispose())
    end
    paste:dispose()
    assert(api:dispose())

    local preview
    require("louiselm.session.usage_import").preview({
      from = "2026-08-31T17:00:00Z", until_time = "2026-08-31T18:00:00Z",
      max_files = 2, max_bytes = 1024,
      sources = { {
        kind = "acp", session_id = "ordinary", connection_id = "sample",
        connection_path = root .. "/sample.jsonl", session_path = root .. "/session.jsonl",
        first_line = 1, last_line = 1, proposal = { agent = "mock", provider = "test" },
      } },
    }, function(report, err) preview = report or err end)
    assert(vim.wait(5000, function() return preview ~= nil end))
    assert(preview.sources[1].connection.status == "missing")

    local runs = {}
    for name in pairs(package.loaded) do
      if name == "louiselm.workflow" or name:match("^louiselm%.workflow%.")
        or name == "louiselm.phone_control.run_owner"
        or name == "louiselm.ui.bead_run" or name == "louiselm.ui.run_promotion" then
        runs[#runs + 1] = name
      end
    end
    table.sort(runs)
    return runs
  ]])
  MiniTest.expect.equality(loaded, {})
end

return T
