local MiniTest = require("mini.test")
local T = MiniTest.new_set()
---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim
local api = n.api

---@param agents? table<string, table>
---@param roots? string[][] Retained folders as path and ID pairs.
---@param control? boolean
local function open(agents, roots, control)
  local dir = n.fn.tempname()
  assert(n.fn.mkdir(dir, "p", 448) == 1)
  local cmd = require("louiselm.capture.command")
  local previous = api.nvim_get_current_win()
  MiniTest.finally(function()
    if api.nvim_get_current_win() ~= previous then
      api.nvim_set_current_win(previous)
    end
    cmd.configure()
    cmd.register()
    n.fn.delete(dir, "rf")
  end)
  assert(cmd.configure({
    agents = agents or { codex = {} },
    phone_control = control ~= nil and { enabled = control } or nil,
    capture = { service = { "python3", n.fn.fnamemodify("tests/fixtures/setup_phone.py", ":p"), dir } },
  }))
  assert(cmd.register())
  if roots then
    n.fn.writefile({ n.json.encode(roots) }, dir .. "/roots.json")
  end
  n.cmd("LouiselmPhone")
  return dir
end

local function press(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function see(label)
  assert(
    n.wait(4000, function()
      return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(label, 1, true) ~= nil
    end),
    label
  )
end

local function begin(mode)
  local dir = open()
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("jjj<CR>")
  see("Start approval now")
  if mode then
    n.fn.writefile({}, dir .. "/" .. mode)
  end
  press("s")
  return dir
end

local function text()
  return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

local function compare()
  local dir = begin()
  see("Compare codes")
  return dir
end

local function cell(needle)
  n.cmd("redraw!")
  for row = 1, n.o.lines do
    local cells = {}
    for col = 1, n.o.columns do
      cells[col] = n.fn.screenstring(row, col)
    end
    local line = table.concat(cells)
    local col = line:find(needle, 1, true)
    if col then
      return n.fn.screenattr(row, n.fn.strdisplaywidth(line:sub(1, col - 1)) + 1)
    end
  end
  error("missing " .. needle)
end

T["approval keys stand out on the highlighted instruction"] = function()
  compare()
  local normal = cell("If the codes match")
  assert(cell("approve and") ~= normal)
  assert(cell("Enter.") ~= normal)
end

T["long folder choices show distinguishing suffixes and toggle separately"] = function()
  local prefix = "/srv/" .. string.rep("a-folder/", 12)
  open(nil, { { prefix .. "atlas", string.rep("ab", 16) }, { prefix .. "trails", string.rep("cd", 16) } })
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("<CR>")
  see("atlas")
  cell("atlas")
  cell("trails")
  press("jj<Space><CR>jj<CR>")
  see("Start approval now")
  local review = text():gsub("\n%s*↳ ", "")
  assert(review:find(prefix .. "trails", 1, true) and not review:find("atlas", 1, true))
end

T["exact approval, verified disable, and forget"] = function()
  local dir = compare()
  assert(not n.bo.swapfile and not n.bo.modifiable)
  assert(not table.concat(api.nvim_buf_get_lines(0, 0, -1, false)):find("0471"))
  -- What to type stands out, and only the exact words do.
  assert(text():find("If the codes match, type approve and press Enter.", 1, true))
  assert(not text():find("`", 1, true))
  local ns = api.nvim_get_namespaces().louiselm_phone
  local words = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    if mark[4].hl_group == "LouiselmPhoneKey" then
      words[#words + 1] = api.nvim_buf_get_text(0, mark[2], mark[3], mark[2], mark[4].end_col, {})[1]
    end
  end
  assert(n.deep_equal(words, { "approve", "Enter", "refuse", "Esc" }), n.inspect(words))
  press("<CR>")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
  press("approve<CR>")
  see("Ready")
  cell("Read only")
  cell("phone_control = { enabled = true },")
  press("<CR>")
  see("Pocket")
  press("j<CR>")
  see("Turn off Session access")
  press("j<CR>off<CR>")
  see("Session access is off")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
  press("<Esc>")
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("jjjj<CR>forget<CR>")
  see("Phone forgotten")
  cell("new QR code")
  assert(n.fn.filereadable(dir .. "/forgotten") == 1)
end

for _, enabled in ipairs({ false, true }) do
  T["Operate Sessions shows the opt-in only when needed, enabled = " .. tostring(enabled)] = function()
    open(nil, nil, enabled)
    see("Pocket")
    press("j<CR>")
    see("Review choices")
    press("jj<CR>j<Space>")
    see("[x] Operate Sessions")
    local hint = "phone_control = { enabled = true },"
    MiniTest.expect.equality(text():find(hint, 1, true) ~= nil, not enabled)
  end
end

local function replace_approval()
  local dir = compare()
  press("approve<CR>")
  see("Ready")
  press("<CR>")
  see("Pocket")
  press("j<CR>")
  see("Set up access again")
  press("<CR>")
  see("Review choices")
  press("jjj<CR>")
  see("Start approval now")
  press("s")
  see("Compare codes")
  assert(n.fn.filereadable(dir .. "/grant") == 1)
  assert(n.fn.count(n.fn.readfile(dir .. "/calls"), "approve") == 1)
  return dir
end

T["set up again keeps approval until the laptop confirms a fresh comparison"] = function()
  local dir = replace_approval()
  press("approve<CR>")
  see("Ready")
  local calls = n.fn.readfile(dir .. "/calls")
  assert(n.fn.count(calls, "approve") == 2)
  assert(not n.tbl_contains(calls, "disable") and not n.tbl_contains(calls, "forget"))
end

T["an unchanged grant cannot confirm a failed replacement with the same keys"] = function()
  local dir = replace_approval()
  n.fn.writefile({}, dir .. "/reject")
  press("approve<CR>")
  see("Approval not confirmed")
  cell("Pocket")
  cell("Do not start a second approval")
  assert(n.fn.filereadable(dir .. "/grant") == 1)
end

T["refusing a replacement preserves the previous grant"] = function()
  local dir = replace_approval()
  press("refuse<CR>")
  see("Approval refused")
  cell("Pocket")
  cell("previous approval is still in place")
  assert(n.fn.filereadable(dir .. "/grant") == 1)
  assert(n.fn.count(n.fn.readfile(dir .. "/calls"), "approve") == 1)
end

T["a long scope is shown in full, keeps folder identities and can be approved"] = function()
  local agents, names = {}, {}
  for name in ("antigravity claude codex copilot deepseek glm grok groq opencode"):gmatch("%S+") do
    agents[name], names[#names + 1] = {}, name
  end
  local here = assert(n.uv.fs_realpath(n.fn.getcwd()))
  local parent = n.fs.dirname(here)
  -- Leave room for the retained parent in addition to the synthetic long folder.
  local height = n.o.lines
  MiniTest.finally(function()
    n.o.lines = height
  end)
  n.o.lines = height + math.floor(n.fn.strdisplaywidth(parent) / 56)
  local long = "/srv/" .. string.rep("a-long-folder-name/", 8) .. "end"
  local dir = open(agents, {
    { parent, string.rep("ab", 16) },
    { long, string.rep("cd", 16) },
    { "/srv/other", string.rep("ef", 16) },
  })
  see("Pocket")
  press("j<CR>")
  -- Long labels show a count. Check the exact suggestion in the picker.
  see("Folders       " .. (n.fn.strdisplaywidth(parent) > 56 and "1 selected" or parent))
  assert(text():find("9 selected", 1, true))
  press("<CR>")
  see("[ ] /srv/other")
  -- Paths: current folder, then retained folders in order.
  local lines = n.split(text(), "\n")
  local position = 0
  local suggested = {}
  for _, line in ipairs(lines) do
    local selected = line:match("%[x%] (.+)$")
    if selected then
      suggested[#suggested + 1] = selected
    end
    if line:find("%[[x ]%] ") then
      position = position + 1
      if line:find("/srv/", 1, true) then
        press(string.rep("k", 9) .. string.rep("j", position - 1) .. "<Space>")
      end
    end
  end
  MiniTest.expect.equality(suggested, { parent })
  press("<CR>")
  see("3 selected")
  -- Each finished choice leads to the next row, then to the review.
  press("<CR>")
  see("[x] antigravity")
  press("<CR>")
  see("Choose access")
  press("<CR>j<Space>")
  see("[x] Operate Sessions")
  press("<CR>")
  see("Choose access")
  press("<CR>")
  see("Start approval now")
  local shown = text():gsub("\n%s*↳ ", ""):gsub("%s+", " ")
  for _, value in ipairs(n.list_extend({ parent, long, "/srv/other", "Operate Sessions" }, names)) do
    assert(shown:find(value, 1, true), value)
  end
  for _, line in ipairs(n.split(text(), "\n")) do
    assert(n.fn.strdisplaywidth(line) <= api.nvim_win_get_width(0), line)
  end
  assert(api.nvim_buf_line_count(0) <= api.nvim_win_get_height(0))
  press("s")
  see("Compare codes")
  assert(api.nvim_buf_line_count(0) <= api.nvim_win_get_height(0))
  press("approve<CR>")
  see("Ready")
  cell("Read only")
  cell("phone_control = { enabled = true },")
  local grant = n.json.decode(table.concat(n.fn.readfile(dir .. "/grant")))
  assert(#grant.projects == 3 and #grant.agents == 9 and #grant.groups == 2)
  assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "register-root"))
  -- Turning access off keeps the choices for the next approval.
  press("<CR>")
  see("Pocket")
  press("j<CR>")
  see("Turn off Session access")
  press("j<CR>off<CR>")
  see("Session access is off")
  press("<CR>")
  see("3 selected")
  assert(text():find("Operate Sessions", 1, true))
end

T["Turn off names the next key and reviews only the previous choices"] = function()
  local dir = open({ codex = {}, other = {} }, { { "/srv/kept", string.rep("ab", 16) } })
  local scope = { projects = { "/srv/kept" }, agents = { "codex" }, groups = { "read", "operate_sessions" } }
  n.fn.writefile({ "1" }, dir .. "/revision")
  n.fn.writefile({ n.json.encode(scope) }, dir .. "/grant")
  see("Pocket")
  press("j<CR>")
  see("Turn off Session access")
  press("j<CR>off<CR>")
  see("Session access is off")
  assert(text():match("New approval%s+Not started"))
  assert(text():match("Enter%s+Continue to a new approval"))
  press("<CR>")
  see("Review choices")
  press("jjj<CR>")
  see("Start approval now")
  for _, choice in ipairs({ "/srv/kept", "codex", "Operate Sessions" }) do
    assert(text():find(choice, 1, true), choice)
  end
  assert(not text():find("other", 1, true))
  assert(n.fn.filereadable(dir .. "/grant") == 0)
end

T["a scope that cannot be shown in full cannot be approved"] = function()
  local agents = {}
  for i = 1, 200 do
    agents["agent-with-a-long-name-" .. i] = {}
  end
  local dir = open(agents)
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("jjj<CR>")
  see("Enlarge Neovim to show every folder and Agent")
  press("s")
  press("approve<CR>")
  assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "start"))
end

T["focus loss wipes a comparison, never approves"] = function()
  local dir = compare()
  local buf = api.nvim_get_current_buf()
  press("approve")
  api.nvim_exec_autocmds("FocusLost", {})
  assert(n.wait(2000, function()
    return not api.nvim_buf_is_valid(buf)
  end))
  assert(n.fn.filereadable(dir .. "/grant") == 0)
end

T["refusal ends only this offer"] = function()
  local dir = compare()
  press("refuse<CR>")
  see("Approval refused")
  cell("Pocket")
  cell("Back to phones")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
end

T["QR lives only in the private view"] = function()
  open()
  see("Pocket")
  press("<CR>")
  see("Scan QR code")
  local buf = api.nvim_get_current_buf()
  assert(not n.bo.swapfile and n.bo.bufhidden == "wipe")
  assert(not table.concat(api.nvim_buf_get_lines(buf, 0, -1, false)):find("█"))
  press("<Esc>")
  assert(n.wait(2000, function()
    return not api.nvim_buf_is_valid(buf)
  end))
end
T["Esc cancels and late callbacks cannot restore the window"] = function()
  local dir = begin("waiting")
  see("Waiting for both")
  assert(n.fn.count(text(), "Esc") == 1)
  local buf = api.nvim_get_current_buf()
  press("<Esc>")
  assert(n.wait(3000, function()
    return not api.nvim_buf_is_valid(buf) and n.tbl_contains(n.fn.readfile(dir .. "/calls"), "cancel")
  end))
  assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "approve"))
end

T["expired and foreign offers cannot be approved"] = function()
  for mode, label in pairs({ expired = "Time is up", foreign = "Approval not confirmed" }) do
    local dir = begin(mode)
    see(label)
    cell("Pocket")
    cell(mode == "expired" and "Start again" or "Do not start a second approval")
    press("approve<CR>")
    assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "approve"))
    local buf = api.nvim_get_current_buf()
    press("<Esc>")
    assert(n.wait(2000, function()
      return not api.nvim_buf_is_valid(buf)
    end))
  end
end

T["lost approval reply inspects the exact grant without a retry"] = function()
  local dir = begin("lost")
  see("Compare codes")
  press("approv<CR>")
  assert(not table.concat(api.nvim_buf_get_lines(0, 0, -1, false)):find("› approv"))
  press("approve<CR>")
  see("Ready")
  local calls = n.fn.readfile(dir .. "/calls")
  assert(calls[#calls] == "inspect-grant" and n.fn.count(calls, "approve") == 1)
end

local function review_project(title)
  n.cmd("LouiselmPhoneProject")
  see(title)
  local review = text():gsub("\n%s*↳ ", "")
  MiniTest.expect.equality(review:match("\n  Project +([^\n]+)\n"), n.fn.getcwd())
end

T["project review wraps only beyond the last available display cell"] = function()
  local cwd, columns = n.fn.getcwd(), n.o.columns
  -- The picker displays the physical cwd, including /private on macOS.
  local tmp = assert(n.uv.fs_realpath("/tmp"))
  local root = assert(n.uv.fs_mkdtemp(tmp .. "/louiselm-project-XXXXXX"))
  MiniTest.finally(function()
    n.fn.chdir(cwd)
    n.o.columns = columns
    assert(n.fn.delete(root, "rf") == 0)
  end)
  n.o.columns = 80
  local dir = open()
  see("Pocket")
  press("<Esc>")
  -- At 80 columns, the first 58 cells fit. Only the last path has a continuation.
  local prefix = root .. "/" .. string.rep("a", 56 - #root)
  for _, suffix in ipairs({ "", "b", "bc" }) do
    local project = prefix .. suffix
    assert(n.fn.mkdir(project) == 1)
    n.fn.chdir(project)
    review_project("Offer this project?")
    local continuation = text():match("\n +↳ ([^\n]+)")
    MiniTest.expect.equality(continuation, suffix == "bc" and "c" or nil)
    press("<Esc>")
  end
  assert(n.fn.count(n.fn.readfile(dir .. "/calls"), "project-offer") == 3)
  assert(n.fn.filereadable(dir .. "/offered") == 0)
end

T["offer and withdraw only the reviewed working directory without IDs"] = function()
  local dir = open()
  see("Pocket")
  press("<Esc>")
  review_project("Offer this project?")
  press("<Esc>")
  assert(n.fn.filereadable(dir .. "/offered") == 0)
  review_project("Offer this project?")
  press("<CR>")
  see("Project offered")
  cell("phone_control = { enabled = true },")
  assert(n.fn.readfile(dir .. "/offered")[1] == n.fn.getcwd())
  press("<Esc>")
  review_project("Withdraw this project?")
  press("<CR>")
  see("Project withdrawn")
  assert(n.fn.filereadable(dir .. "/offered") == 0)
end

T["foreign project review cannot reach confirmation"] = function()
  local dir = open()
  see("Pocket")
  press("<Esc>")
  n.fn.writefile({}, dir .. "/foreign-review")
  n.cmd("LouiselmPhoneProject")
  see("Cannot review this project")
  press("<CR>")
  assert(n.fn.count(n.fn.readfile(dir .. "/calls"), "project-offer") == 1)
end

T["unsupported and malformed project reviews never submit"] = function()
  local dir = open()
  see("Pocket")
  press("<Esc>")
  for index, name in ipairs({ "unsupported-review", "invalid-review" }) do
    local marker = dir .. "/" .. name
    n.fn.writefile({}, marker)
    n.cmd("LouiselmPhoneProject")
    see("Cannot review this project")
    press("<CR><Esc>")
    assert(n.fn.count(n.fn.readfile(dir .. "/calls"), "project-offer") == index)
    assert(n.fn.filereadable(dir .. "/offered") == 0)
    n.fn.delete(marker)
  end
end

return T
