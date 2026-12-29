local MiniTest = require("mini.test")
local Context = require("louiselm.ui.context")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

T["buffer"] = MiniTest.new_set()

T["buffer"]["mentions the current named buffer"] = function()
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_name(buffer, nvim.fs.joinpath(nvim.fn.getcwd(), "lua", "init.lua"))
  nvim.api.nvim_set_current_buf(buffer)

  MiniTest.expect.equality(Context.buffer(), {
    label = "buffer: " .. nvim.fs.joinpath(nvim.fn.getcwd(), "lua", "init.lua"),
    text = "Current buffer: " .. nvim.fs.joinpath(nvim.fn.getcwd(), "lua", "init.lua"),
  })
  nvim.api.nvim_buf_delete(buffer, { force = true })
end

T["selection"] = MiniTest.new_set()

T["selection"]["captures visual text and its location"] = function()
  local buffer = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    nvim.api.nvim_buf_delete(buffer, { force = true })
  end)
  nvim.api.nvim_buf_set_name(buffer, "/tmp/context.lua")
  local path = nvim.api.nvim_buf_get_name(buffer)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "local first = 1", "local second = 2" })
  nvim.api.nvim_set_current_buf(buffer)
  nvim.api.nvim_buf_set_mark(buffer, "<", 1, 6, {})
  nvim.api.nvim_buf_set_mark(buffer, ">", 2, 11, {})

  local selection = assert(Context.selection())
  MiniTest.expect.equality(selection.label, "selection: " .. path .. ":1-2")
  MiniTest.expect.equality(selection.text, "Selection from " .. path .. ":1-2\n```\nfirst = 1\nlocal second\n```")
end

T["selection"]["uses completed source marks only outside Visual mode"] = function()
  local source = nvim.api.nvim_create_buf(false, true)
  local other = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    nvim.api.nvim_feedkeys(nvim.keycode("<Esc>"), "nx!", false)
    nvim.api.nvim_buf_delete(source, { force = true })
    nvim.api.nvim_buf_delete(other, { force = true })
  end)
  nvim.api.nvim_set_current_buf(source)
  nvim.api.nvim_set_current_line("source")
  nvim.api.nvim_feedkeys(nvim.keycode("V<Esc>"), "nx!", false)
  nvim.api.nvim_set_current_buf(other)
  nvim.api.nvim_set_current_line("other")
  MiniTest.expect.equality(assert(Context.selection(source)).text, "Selection from [No Name]:1-1\n```\nsource\n```")
  nvim.api.nvim_feedkeys("v", "nx!", false)
  MiniTest.expect.equality(assert(Context.selection(source)).text, "Selection from [No Name]:1-1\n```\no\n```")
end

T["selection"]["native geometry"] = MiniTest.new_set({
  parametrize = {
    { "gg0lv", "inclusive" },
    { "gg0llvh", "exclusive" },
    { "G0lvgg0l", "inclusive" },
    { "gg0lvj0", "exclusive" },
    { "GVk", "inclusive" },
    { "gg0<C-v>jl", "inclusive" },
  },
})

T["selection"]["native geometry"]["matches a yank while active and after leaving Visual mode"] = function(keys, option)
  local buffer = nvim.api.nvim_create_buf(false, true)
  local previous = nvim.o.selection
  local register = nvim.fn.getreginfo("z")
  MiniTest.finally(function()
    nvim.api.nvim_feedkeys(nvim.keycode("<Esc>"), "nx!", false)
    nvim.o.selection = previous
    nvim.fn.setreg("z", register)
    nvim.api.nvim_buf_delete(buffer, { force = true })
  end)
  nvim.o.selection = option
  nvim.api.nvim_set_current_buf(buffer)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "aéz!", "b中x", "cöd" })
  nvim.api.nvim_feedkeys(nvim.keycode("ggjV<Esc>" .. keys), "nx!", false)
  local active = assert(Context.selection())
  nvim.api.nvim_feedkeys('"zy', "nx!", false)
  local expected = table.concat(nvim.fn.getreg("z", 1, true), "\n")
  MiniTest.expect.equality(active.text:match("\n```\n(.*)\n```$"), expected)
  MiniTest.expect.equality(assert(Context.selection()), active)
end

T["quoted context"] = MiniTest.new_set({
  parametrize = {
    { "selection", "```" },
    { "diagnostics", "```" },
    { "selection", "   ``````" },
    { "diagnostics", "  `````" },
    { "diagnostics", string.rep("`", 255), "~~~" },
    { "selection", string.rep("`", 255), string.rep("~", 255) },
  },
})

T["quoted context"]["keeps the whole item inside one Markdown block and the question outside"] = function(
  kind,
  fence,
  other
)
  local buffer = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    nvim.api.nvim_buf_delete(buffer, { force = true })
  end)
  nvim.api.nvim_set_current_buf(buffer)
  local lines = { "intro", fence, other }
  lines[#lines + 1] = "after"
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  local expected = table.concat(lines, "\n")
  local item
  if kind == "selection" then
    nvim.api.nvim_feedkeys(nvim.keycode("ggVG<Esc>"), "nx!", false)
    item = assert(Context.selection())
  else
    nvim.diagnostic.set(nvim.api.nvim_create_namespace("context_test"), buffer, {
      { lnum = 0, col = 0, severity = nvim.diagnostic.severity.ERROR, message = expected },
    })
    item = Context.diagnostics.context(buffer)
    expected = "ERROR 1:1: " .. expected
  end

  local prompt = assert(item.text) .. "\n\nWhat happened?"
  local root = nvim.treesitter.get_string_parser(prompt, "markdown"):parse()[1]:root()
  local query =
    nvim.treesitter.query.parse("markdown", "[(code_fence_content) (indented_code_block) (paragraph)] @part")
  local blocks, paragraphs = {}, {}
  for _, node in query:iter_captures(root, prompt) do
    local text = nvim.treesitter.get_node_text(node, prompt)
    if node:type() == "paragraph" then
      paragraphs[#paragraphs + 1] = text
    else
      if node:type() == "indented_code_block" then
        text = text:sub(5):gsub("\n    ", "\n")
      end
      blocks[#blocks + 1] = text:gsub("\n+$", "")
    end
  end
  MiniTest.expect.equality(blocks, { expected })
  MiniTest.expect.equality(#paragraphs, 2)
  MiniTest.expect.equality(paragraphs[2], "What happened?")
end

T["files"] = MiniTest.new_set()

local function listed(root)
  local result
  local cancel = assert(Context.files.list(root, function(files, err)
    result = { files, err, nvim.in_fast_event() }
  end))
  assert(type(cancel) == "function", "file listing must return a cancellation function")
  MiniTest.finally(function()
    cancel()
  end)
  MiniTest.expect.equality(result, nil)
  assert(nvim.wait(3000, function()
    return result ~= nil
  end, 5))
  MiniTest.expect.equality(result[3], false)
  return assert(result[1], result[2])
end

T["files"]["skips ignored output and Git metadata without losing hidden or literal names"] = function()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  assert(nvim.fn.mkdir(root .. "/build", "p") == 1)
  local init = nvim.system({ "git", "init", "-q" }, { cwd = root }):wait()
  assert(init.code == 0, init.stderr)
  for _, name in ipairs({ "build/object", "old.o", ".hidden", "a [1] $.lua" }) do
    assert(nvim.fn.writefile({}, root .. "/" .. name) == 0)
  end
  assert(nvim.fn.writefile({ "build/", "*.o" }, root .. "/.gitignore") == 0)
  MiniTest.expect.equality(listed(root), { root .. "/.gitignore", root .. "/.hidden", root .. "/a [1] $.lua" })
end

T["files"]["scans plain folders in a worker even without search tools"] = function()
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(child.stop)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.lua([[
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local root = vim.fn.tempname()
    assert(vim.fn.mkdir(root .. "/nested/.git", "p") == 1)
    vim.fn.writefile({}, root .. "/nested/.git/info")
    vim.fn.writefile({}, root .. "/nested/plain")
    vim.env.PATH = root
    local result
    assert(require("louiselm.ui.context.files").list(root, function(files, err) result = { files, err } end))
    assert(vim.wait(3000, function() return result end))
    assert(vim.deep_equal(result[1], { root .. "/nested/plain" }), vim.inspect(result))
  ]])
end

T["files"]["skips an unreadable folder and keeps the other files"] = function()
  local root, path = nvim.fn.tempname(), nvim.env.PATH
  local locked = root .. "/locked"
  assert(nvim.fn.mkdir(locked, "p") == 1)
  MiniTest.finally(function()
    nvim.env.PATH = path
    assert(nvim.uv.fs_chmod(locked, 448))
    nvim.fn.delete(root, "rf")
  end)
  assert(nvim.fn.writefile({}, root .. "/plain") == 0)
  assert(nvim.uv.fs_chmod(locked, 0))
  MiniTest.expect.equality(listed(root), { root .. "/plain" })
  nvim.env.PATH = root
  MiniTest.expect.equality(listed(root), { root .. "/plain" })
end

T["files"]["keeps directory and file names literal in staged context"] = function()
  local root = nvim.fn.tempname()
  local cwd = nvim.fn.getcwd()
  MiniTest.finally(function()
    nvim.api.nvim_set_current_dir(cwd)
    nvim.fn.delete(root, "rf")
  end)
  local folder = nvim.fs.joinpath(root, "sample`touch folder_marker`")
  assert(nvim.fn.mkdir(folder, "p") == 1)
  nvim.api.nvim_set_current_dir(root)
  local path = nvim.fs.joinpath(folder, "notes`touch file_marker`.md")
  local literal = nvim.fs.joinpath(folder, "$HOME.txt")
  assert(nvim.fn.writefile({}, path) == 0)
  assert(nvim.fn.writefile({}, literal) == 0)
  local files = listed(folder)
  local item = assert(Context.files.context(path))
  MiniTest.expect.equality(nvim.fn.readdir(root), { nvim.fs.basename(folder) })
  MiniTest.expect.equality(files, { literal, path })
  MiniTest.expect.equality(item, { label = "path: " .. path, text = "File path: " .. path })
  MiniTest.expect.equality(assert(Context.files.context(literal)).label, "path: " .. literal)
end

T["files"]["lists files and picks one through the native picker"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(nvim.fs.joinpath(root, "nested"), "p") == 1)
  nvim.fn.writefile({ "one" }, nvim.fs.joinpath(root, "one.txt"))
  nvim.fn.writefile({ "two" }, nvim.fs.joinpath(root, "nested", "two.txt"))

  local files = listed(root)
  MiniTest.expect.equality(files, {
    nvim.fs.joinpath(root, "nested", "two.txt"),
    nvim.fs.joinpath(root, "one.txt"),
  })

  local original_select = nvim.ui.select
  local original_stopinsert = nvim.cmd.stopinsert
  local mode = "i"
  local mode_at_select
  local selected
  nvim.cmd.stopinsert = function()
    mode = "n"
  end
  nvim.ui.select = function(items, _, callback)
    mode_at_select = mode
    MiniTest.expect.equality(items, files)
    callback(items[1])
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
    nvim.cmd.stopinsert = original_stopinsert
    nvim.fn.delete(root, "rf")
  end)
  assert(Context.files.pick(root, function(path)
    selected = path
  end))
  assert(nvim.wait(3000, function()
    return selected ~= nil
  end, 5))

  MiniTest.expect.equality(mode_at_select, "n")
  MiniTest.expect.equality(selected, files[1])
end

T["skills"] = MiniTest.new_set()

T["skills"]["returns the selected skill and turns captured content into an exact context"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local path = nvim.fs.joinpath(root, "SKILL.md")
  assert(nvim.fn.writefile({ "old instructions" }, path) == 0)
  local skills = { { name = "grill-me", description = "Stress test", path = path, content = "stale" } }
  local original_select = nvim.ui.select
  local selected
  local kind_at_select
  nvim.ui.select = function(items, opts, callback)
    kind_at_select = opts.kind
    MiniTest.expect.equality(#items, 1)
    MiniTest.expect.equality(items[1].file, path)
    callback(items[1])
  end
  assert(Context.skills.pick(skills, function(skill)
    selected = skill
  end))
  nvim.ui.select = original_select

  MiniTest.expect.equality(kind_at_select, "louiselm_skill")
  MiniTest.expect.equality(selected.name, "grill-me")
  MiniTest.expect.equality(selected.file, path)
  selected.content = "fresh instructions\n"
  MiniTest.expect.equality(Context.skills.context(selected), {
    label = "skill: grill-me",
    text = "fresh instructions\n",
  })
  nvim.fn.delete(root, "rf")
end

T["skills"]["does not read a selected skill before the chat owns the selection"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local path = nvim.fs.joinpath(root, "SKILL.md")
  assert(nvim.fn.writefile({ "instructions" }, path) == 0)
  local original_select = nvim.ui.select
  local selected
  nvim.ui.select = function(items, _, callback)
    assert(nvim.fn.delete(path) == 0)
    callback(items[1])
  end
  assert(Context.skills.pick({ { name = "gone", description = "Gone", path = path } }, function(skill)
    selected = skill
  end))
  nvim.ui.select = original_select

  MiniTest.expect.equality(selected.name, "gone")
  nvim.fn.delete(root, "rf")
end

return T
