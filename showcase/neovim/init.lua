---@diagnostic disable-next-line: undefined-global -- Neovim init file
local nvim = vim
local root = assert(nvim.env.SHOWCASE_ROOT)
nvim.opt.runtimepath:prepend(root)
nvim.opt.runtimepath:prepend(root .. "/.deps/snacks.nvim")
nvim.o.termguicolors = true
nvim.opt.runtimepath:prepend(assert(nvim.env.SHOWCASE_THEME))
require("catppuccin").setup({ flavour = "frappe", no_italic = true })
nvim.cmd.colorscheme("catppuccin")
nvim.opt.fillchars:append({ eob = " " })
nvim.o.laststatus = 0
nvim.o.showmode = false
nvim.o.ruler = false
nvim.o.showcmd = false
nvim.o.guicursor = "a:ver25"

-- Each Session wraps before the context and ACP identity. Snacks normally
-- allows just one screen line per item.
local function fit_sessions(layout)
  for _, box in ipairs(layout.layout) do
    if box.win == "list" then
      box.height = 6
    end
  end
end

require("snacks").setup({
  picker = {
    enabled = true,
    ui_select = true,
    prompt = "› ",
    sources = {
      select = {
        focus = "list",
        layout = { layout = { width = 88, row = 13, border = "solid" } },
        kinds = {
          louiselm_session = {
            win = { list = { wo = { wrap = true, breakindentopt = "shift:3" } } },
            layout = { layout = { row = 12 }, config = fit_sessions },
          },
        },
      },
    },
  },
})

-- The tour shows two named Agents and the phone setup. Both are scripted.
local tour = nvim.env.SHOWCASE_TOUR
local function tour_agent(name, provider)
  return { provider = provider, command = "python3", args = { root .. "/showcase/neovim/tour_agent.py", name } }
end

local capture = nvim.env.SHOWCASE_CAPTURE
assert(require("louiselm").setup({
  phone_control = { enabled = capture ~= nil or tour ~= nil },
  capture = tour and { service = { "python3", root .. "/showcase/neovim/tour_phone.py", tour } } or capture and {
    service = { capture },
  } or nil,
  agents = tour and { codex = tour_agent("codex", "OpenAI"), claude = tour_agent("claude", "Anthropic") } or {
    demo = {
      provider = "demo",
      command = "python3",
      args = { root .. "/showcase/neovim/agent.py" },
      share_delegated_process = true,
    },
  },
}))
nvim.api.nvim_create_autocmd("VimEnter", {
  once = true,
  callback = function()
    nvim.cmd.LouiselmChat()
  end,
})
