local MiniTest = require("mini.test")
local Chat = require("louiselm.ui.chat")
local Session = require("louiselm.session")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality
local function wait_for(check)
  assert(nvim.wait(6000, check), "Chat did not settle")
end

local function fixture(mode)
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir, "p", 448) == 1)
  local api = assert(Session.new({
    garden = { provider = "test", command = "python3", args = { "tests/fixtures/rewind.py", dir, mode } },
  }, nil, { usage_directory = dir .. "/usage" }))
  local chat = assert(Chat.new(api, { agents = { "garden" }, start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
    local done
    assert(api:dispose(function()
      api:flush_recording(function()
        done = true
      end)
    end))
    wait_for(function()
      return done
    end)
    nvim.fn.delete(dir, "rf")
  end)
  local s = assert(api:load_session("garden", "garden"))
  assert(chat:attach(s))
  local view = chat.views[s:inspect().id]
  wait_for(function()
    return s:inspect().status == "ready" and not view.replay_active
  end)
  return chat, view, dir
end

local function has_command()
  return nvim.fn.exists(":LouiselmEditResend") == 2
end

local function pick()
  eq(has_command(), true)
  nvim.api.nvim_feedkeys("1\r", "nt", false)
  nvim.cmd("LouiselmEditResend")
  local buffer = nvim.api.nvim_get_current_buf()
  eq(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), { "Plant pears" })
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "Plant plums" })
  return buffer
end

local function keys(text)
  nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes(text, true, false, true), "xt", false)
end

T["fork only never offers the command"] = function()
  fixture("fork")
  eq(has_command(), false)
end

T["cancelling and confirming preserve unrelated input and trim only cut rows and folds"] = function()
  local chat, v, dir = fixture("normal")
  local r = v.renderer
  r:replace_prompt("Other work")
  assert(chat:queue_context({ label = "Notes", uri = "file:///notes", text = "invented" }))
  local before = r:prompt_text()
  local staged = chat:staged_context()[v.session]
  local function rows()
    return table.concat(nvim.api.nvim_buf_get_lines(r.buffer, 0, -1, false), "\n")
  end
  local original = rows()
  local review = pick()
  keys("<C-s>1<CR>")
  eq(rows(), original)
  eq(nvim.fn.filereadable(dir .. "/requests"), 0)
  keys("q")
  eq(nvim.api.nvim_buf_is_valid(review), false)
  eq(rows(), original)
  eq(chat:staged_context()[v.session], staged)
  review = pick()
  keys("<C-s>2<CR>")
  wait_for(function()
    return not nvim.api.nvim_buf_is_valid(review)
  end)
  eq(nvim.api.nvim_get_current_buf(), r.buffer)
  eq(r:prompt_text(), before)
  eq(chat:staged_context()[v.session], staged)
  eq(rows():find("Plant pears", 1, true), nil)
  eq(rows():find("Count trees", 1, true), nil)
  assert(rows():find("Keep the orchard", 1, true))
  assert(rows():find("Done — Plant plums", 1, true))
  eq(r.tool_lines["tool-2-1"], nil)
  assert(r.tool_lines["tool-0-1"])
  eq(#r.tool_folds, 2)
  eq(nvim.fn.readfile(dir .. "/requests"), { "rewind opaque 1", "prompt Plant plums" })
end

T["failed replacement keeps the draft for copying and locks out another rewind"] = function()
  local _, v, dir = fixture("resend_error")
  local review = pick()
  keys("<C-s>2<CR>")
  wait_for(function()
    return v.session:inspect().session_failure ~= nil and nvim.bo[review].modifiable
  end)
  eq(nvim.api.nvim_buf_get_lines(review, 0, -1, false), { "Plant plums" })
  keys("<C-s>")
  eq(nvim.fn.readfile(dir .. "/requests"), { "rewind opaque 1", "prompt Plant plums" })
end

T["a new turn while editing invalidates confirmation but retains the text"] = function()
  local _, v, dir = fixture("normal")
  local review = pick()
  assert(v.session:prompt("Another turn"))
  wait_for(function()
    return v.session:inspect().status == "ready"
  end)
  keys("<C-s>2<CR>")
  eq(nvim.api.nvim_buf_get_lines(review, 0, -1, false), { "Plant plums" })
  eq(nvim.fn.readfile(dir .. "/requests"), { "prompt Another turn" })
end

T["the draft shows the consequences independently of picker title support"] = function()
  fixture("normal")
  local review = pick()
  local marks = nvim.api.nvim_buf_get_extmarks(review, -1, 0, -1, { details = true })
  local hint = nvim.inspect(marks)
  assert(hint:find("File changes stay", 1, true))
  assert(hint:find("Background work", 1, true))
  assert(hint:find("2–3", 1, true))
end

T["adjacent replayed prompts remain separate after editing the last one"] = function()
  local _, v = fixture("adjacent")
  nvim.api.nvim_feedkeys("2\r", "nt", false)
  nvim.cmd("LouiselmEditResend")
  local review = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_buf_set_lines(review, 0, -1, false, { "Count leaves" })
  keys("<C-s>2<CR>")
  wait_for(function()
    return not nvim.api.nvim_buf_is_valid(review)
  end)
  local rows = table.concat(nvim.api.nvim_buf_get_lines(v.renderer.buffer, 0, -1, false), "\n")
  assert(rows:find("Plant pears", 1, true), rows)
  assert(rows:find("Count leaves", 1, true))
end

return T
