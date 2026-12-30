---@diagnostic disable-next-line: undefined-global -- Neovim provides vim in its init file.
local nvim = vim
local root = assert(nvim.env.SHOWCASE_ROOT)
nvim.opt.runtimepath:prepend(root)
nvim.opt.runtimepath:prepend(assert(nvim.env.SHOWCASE_THEME))
nvim.o.termguicolors = true
nvim.o.laststatus = 0
nvim.o.ruler = false
nvim.o.showmode = false
nvim.o.showcmd = false
nvim.o.guicursor = "a:ver25"
nvim.cmd.colorscheme("catppuccin-frappe")

-- Only an empty Chat is needed to run :LouiselmInspectBead.
assert(require("louiselm").setup({
  beads = { enabled = true },
  agents = {
    demo = {
      provider = "demo",
      command = "python3",
      args = { root .. "/showcase/neovim/agent.py" },
    },
  },
}))
