---Skip the current case with a visible reason when its fixture needs Linux.
---@param reason string Linux facility used by this case.
return function(reason)
  ---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
  if vim.fn.has("linux") == 0 then
    require("mini.test").skip("Skipped. This test needs Linux " .. reason .. ".")
  end
end
