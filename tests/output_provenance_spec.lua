local MiniTest = require("mini.test")
local Provenance = require("louiselm.output_provenance")

---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local T = MiniTest.new_set()

T["only explicit non-management is known"] = function()
  MiniTest.expect.equality(Provenance.initial({ kind = "not_managed" }).code, "not_managed")
  MiniTest.expect.equality(Provenance.initial(nil).code, "unknown")
end

T["detached or malformed Markdown metadata never reads as clean"] = function()
  local body = "# Session transcript\n\n## User\n\nunchanged words\n"
  local marked = Provenance.markdown(body, Provenance.initial({ kind = "not_managed" }))
  MiniTest.expect.equality(marked:sub(-#body), body)
  MiniTest.expect.equality(Provenance.inspect_markdown(marked).code, "not_managed")
  local clean = Provenance.markdown(body, {
    schema = "louiselm.session.output-provenance/1",
    code = "untainted",
    taint_digest = nvim.NIL,
    clean_review_refs = {},
  })
  MiniTest.expect.equality(Provenance.inspect_markdown(clean).code, "unknown")
  MiniTest.expect.equality(Provenance.inspect_markdown(body).code, "unknown")
  MiniTest.expect.equality(Provenance.inspect_markdown("<!-- louiselm-provenance: {} -->\n" .. body).code, "unknown")
end

T["exported taint stays visible only for the matching transcript"] = function()
  local observed = {
    schema = "louiselm.session.output-provenance/1",
    code = "session_output_tainted",
    taint_digest = "sha256:" .. string.rep("a", 64),
    clean_review_refs = {},
  }
  local marked = Provenance.markdown("saved transcript", observed)
  MiniTest.expect.equality(Provenance.inspect_markdown(marked), observed)
  MiniTest.expect.equality(Provenance.inspect_markdown(marked .. "changed").code, "unknown")
end

T["cancelled reads complete once with unknown provenance"] = function()
  local values = {}
  local cancel = Provenance.read({ kind = "not_managed" }, function(value)
    values[#values + 1] = value
  end)
  cancel()
  assert(nvim.wait(1000, function()
    return #values == 1
  end))
  MiniTest.expect.equality(values[1].code, "unknown")
end

return T
