---@diagnostic disable-next-line: undefined-global -- Neovim init file
local nvim = vim
local root = assert(nvim.env.SHOWCASE_ROOT)
nvim.opt.runtimepath:prepend(root)
nvim.opt.runtimepath:prepend(root .. "/.deps/snacks.nvim")
nvim.o.termguicolors = true
nvim.cmd.colorscheme("default")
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
        layout = { layout = { width = 90, row = 14, border = "solid" } },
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

local highlight = nvim.api.nvim_set_hl
highlight(0, "WinBar", { fg = "#9caabc", bold = true })
highlight(0, "WinBarNC", { link = "WinBar" })
highlight(0, "LouiselmStatusWarning", { fg = "#ffd354", bold = true })
highlight(0, "LouiselmStatusReady", { fg = "#64dca8", bold = true })
highlight(0, "LouiselmStatusActive", { fg = "#91bcff", bold = true })
highlight(0, "LouiselmAcpValue", { fg = "#bed2eb" })
highlight(0, "SnacksPickerListCursorLine", { bg = "#314361" })
highlight(0, "FloatTitle", { fg = "#ffe08a", bold = true })
highlight(0, "NormalFloat", { bg = "#202938" })
highlight(0, "SnacksPickerBorder", { fg = "#7895bb" })
highlight(0, "SnacksPickerTotals", { fg = "#97acc8" })

assert(require("louiselm").setup({
  agents = {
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
