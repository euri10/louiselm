---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local root = nvim.fn.getcwd()
local check = nvim.tbl_contains(nvim.v.argv, "--check")
local types_path = root .. "/lua/louiselm/types.lua"

nvim.opt.rtp:prepend(root)
local Files = require("louiselm.dev.generator_files")

local output = require("louiselm.schema").generate_luacats(require("louiselm.config").schema)

if check then
  if Files.read(types_path) ~= output then
    io.stderr:write("lua/louiselm/types.lua is stale; run ./scripts/generate-luacats\n")
    os.exit(1)
  end
  os.exit(0)
end

Files.write(types_path, output)
