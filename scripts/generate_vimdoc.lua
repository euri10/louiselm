---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local root = nvim.fn.getcwd()
local check = nvim.tbl_contains(nvim.v.argv, "--check")
local doc_directory = root .. "/doc"
local doc_path = doc_directory .. "/louiselm.txt"
local tags_path = doc_directory .. "/tags"

nvim.opt.rtp:prepend(root)
local Files = require("louiselm.dev.generator_files")
require("louiselm.ui.chat.command").register()
require("louiselm.capture.command").register()

local output = require("louiselm.docs.vimdoc").generate(
  require("louiselm.config").schema,
  nvim.api.nvim_get_commands({ builtin = false }),
  require("louiselm.ui.keymaps").defaults()
)

---@return string
local function generated_tags()
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  Files.write(directory .. "/louiselm.txt", output)
  nvim.cmd.helptags(directory)
  local tags = assert(Files.read(directory .. "/tags"))
  nvim.fn.delete(directory, "rf")
  return tags
end

local tags = generated_tags()
if check then
  if Files.read(doc_path) ~= output or Files.read(tags_path) ~= tags then
    nvim.api.nvim_err_writeln("louiselm Vimdoc is stale; run ./scripts/generate-vimdoc")
    nvim.cmd.cquit({ args = { "1" }, bang = true })
    return
  end
  nvim.cmd.quit({ bang = true })
  return
end

assert(nvim.fn.mkdir(doc_directory, "p") == 1)
Files.write(doc_path, output)
Files.write(tags_path, tags)
nvim.cmd.quit({ bang = true })
