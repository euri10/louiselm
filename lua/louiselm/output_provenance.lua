---Bounded export provenance derived from Session records, never from Agent content.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local M = {}

---@alias louiselm.OutputProvenanceCode "session_output_tainted"|"untainted"|"not_managed"|"unknown"

---@class louiselm.OutputProvenance
---@field schema "louiselm.session.output-provenance/1"
---@field code louiselm.OutputProvenanceCode
---@field taint_digest string|userdata JSON null unless tainted.
---@field clean_review_refs string[] Empty until exact-use acceptance exists.

---@class louiselm.ProvenanceBinding
---@field kind "not_managed"

local SCHEMA = "louiselm.session.output-provenance/1"
local MARKDOWN_SCHEMA = "louiselm.transcript-provenance/1"

---@param value unknown
---@return boolean
local function digest(value)
  return type(value) == "string" and value:match("^sha256:[0-9a-f]+$") ~= nil and #value == 71
end

---@param value unknown
---@param keys table<string, boolean>
---@return boolean
local function exact(value, keys)
  if type(value) ~= "table" then
    return false
  end
  for key in pairs(keys) do
    if value[key] == nil then
      return false
    end
  end
  for key in pairs(value) do
    if not keys[key] then
      return false
    end
  end
  return true
end

local PROJECTION_KEYS = { schema = true, code = true, taint_digest = true, clean_review_refs = true }

---@param code louiselm.OutputProvenanceCode
---@param taint_digest? string
---@return louiselm.OutputProvenance
local function projection(code, taint_digest)
  return {
    schema = SCHEMA,
    code = code,
    taint_digest = taint_digest or nvim.NIL,
    clean_review_refs = {},
  }
end

---Return the fail-closed portable state.
---@return louiselm.OutputProvenance
function M.unknown()
  return projection("unknown")
end

---Only ordinary Session bindings can establish non-management.
---@param binding unknown
---@return boolean valid
function M.valid_binding(binding)
  return exact(binding, { kind = true }) and binding.kind == "not_managed"
end

---Only explicit non-management is known.
---@param binding unknown
---@return louiselm.OutputProvenance
function M.initial(binding)
  if M.valid_binding(binding) then
    return projection("not_managed")
  end
  return M.unknown()
end

---Reject unknown fields, contradictory digests and unsupported acceptance refs.
---@param value unknown
---@return boolean valid
function M.valid(value)
  if not exact(value, PROJECTION_KEYS) or value.schema ~= SCHEMA then
    return false
  end
  if type(value.clean_review_refs) ~= "table" or next(value.clean_review_refs) ~= nil then
    return false
  end
  if value.code == "session_output_tainted" then
    return digest(value.taint_digest)
  end
  return (value.code == "untainted" or value.code == "not_managed" or value.code == "unknown")
    and value.taint_digest == nvim.NIL
end

---Normalize untrusted or stale portable metadata without granting clean status.
---@param value unknown
---@return louiselm.OutputProvenance
function M.normalize(value)
  if not M.valid(value) then
    return M.unknown()
  end
  return projection(value.code, value.code == "session_output_tainted" and value.taint_digest or nil)
end

---Resolve saved provenance on the editor loop. Unverifiable bindings stay unknown.
---@param binding unknown Private binding from a Forensics record or Session owner.
---@param callback fun(value: louiselm.OutputProvenance) Scheduled once.
---@return fun() cancel Deliver unknown instead if cancelled before dispatch.
function M.read(binding, callback)
  local value = M.initial(binding)
  nvim.schedule(function()
    callback(value)
  end)
  return function()
    value = M.unknown()
  end
end

---Prefix export metadata without changing the rendered transcript body.
---@param markdown string Transcript rendered by `louiselm.session.transcript`.
---@param value louiselm.OutputProvenance Current export-time projection.
---@return string marked
function M.markdown(markdown, value)
  local manifest = {
    schema = MARKDOWN_SCHEMA,
    body_digest = "sha256:" .. nvim.fn.sha256(markdown),
    output_provenance = M.normalize(value),
  }
  return "<!-- louiselm-provenance: " .. nvim.json.encode(manifest) .. " -->\n\n" .. markdown
end

---Inspect a Markdown export; detached, changed or malformed metadata is unknown.
---@param marked string Full exported Markdown bytes.
---@return louiselm.OutputProvenance
function M.inspect_markdown(marked)
  if type(marked) ~= "string" then
    return M.unknown()
  end
  local encoded, body = marked:match("^<!%-%- louiselm%-provenance: ([^\n]+) %-%->\n\n(.*)$")
  if encoded == nil or #encoded > 4096 then
    return M.unknown()
  end
  local ok, manifest = pcall(nvim.json.decode, encoded)
  if
    not ok
    or not exact(manifest, { schema = true, body_digest = true, output_provenance = true })
    or manifest.schema ~= MARKDOWN_SCHEMA
    or manifest.body_digest ~= "sha256:" .. nvim.fn.sha256(body)
  then
    return M.unknown()
  end
  local observed = M.normalize(manifest.output_provenance)
  -- An export cannot prove that a past clean observation is still current.
  if observed.code == "untainted" then
    return M.unknown()
  end
  return observed
end

return M
