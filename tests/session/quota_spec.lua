local MiniTest = require("mini.test")
local Limits = require("louiselm.session.limits")

---@diagnostic disable-next-line: undefined-global -- Neovim provides vim.
local nvim = vim
local T = MiniTest.new_set()

local function snapshot(pools)
  return Limits.snapshot({ pools = pools }, assert(Limits.capability({ quota = nvim.empty_dict() })))
end

T["only an object advertises quota and null permits the advertised extension"] = function()
  local caps = {
    quota = nvim.NIL,
    _meta = { [Limits.META_KEY] = { accountLimits = { version = 1, readMethod = "_read", updatedMethod = "_push" } } },
  }
  MiniTest.expect.equality(assert(Limits.capability(caps)).read_method, "_read")
  for _, invalid in ipairs({ true, {}, "quota" }) do
    caps.quota = invalid
    MiniTest.expect.equality(Limits.capability(caps), nil)
  end
end

T["preserves opaque scoped identifiers, excess usage, partial values and calendar periods"] = function()
  local result = assert(snapshot({
    { poolId = "alpha", state = "future", description = "Disabled", meters = {}, future = 1 },
    {
      poolId = "beta",
      state = nvim.NIL,
      meters = {
        { meterId = "weekly", usedPercent = 105.5, window = "PT1H30M", resetsAt = "2099-12-31T19:00:00.5-05:00" },
        { meterId = "cap", limit = nvim.NIL, used = 0, status = "future", window = "P1M" },
      },
    },
    { poolId = "gamma", meters = { { meterId = "weekly", window = "PT15M" } } },
  }))
  MiniTest.expect.equality(result.buckets[1].state, "unavailable")
  MiniTest.expect.equality(result.buckets[1].description, "Disabled")
  MiniTest.expect.equality(result.buckets[2].state, nil)
  MiniTest.expect.equality(result.buckets[2].windows, {
    { id = "weekly", used_percent = 105.5, duration_mins = 90, resets_at = 4102444800.5 },
    { id = "cap", used = 0, window = "P1M" },
  })
  MiniTest.expect.equality(result.buckets[3].windows[1].duration_mins, 15)
end

T["keeps each quota pool's HTTPS destination verbatim and ignores v1 lookalikes"] = function()
  local url = "https://Plan.example:8443/usage%20report?period=week&view=1#total"
  local result = assert(snapshot({
    { poolId = "plan", url = url, meters = {} },
    { poolId = "extra", url = "https://extra.example", meters = {} },
    { poolId = "credits", meters = {} },
  }))
  MiniTest.expect.equality(result.buckets[1].url, url)
  MiniTest.expect.equality(result.buckets[2].url, "https://extra.example")
  MiniTest.expect.equality(result.buckets[3].url, nil)
  local legacy = assert(Limits.snapshot({
    defaultBucketId = "plan",
    buckets = { { id = "plan", url = url, windows = {} } },
  }, { read_method = "_read", updated_method = "_push" }))
  MiniTest.expect.equality(legacy.buckets[1].url, nil)
end

T["discards unusable pool URLs without losing a warning, usage or reset"] = function()
  local meter = { meterId = "weekly", usedPercent = 82, status = "warning", resetsAt = "2100-01-01T00:00:00Z" }
  for _, url in ipairs({
    nvim.NIL,
    false,
    1,
    {},
    "",
    "usage",
    "http://plan.example",
    "file:///tmp/usage",
    "javascript:alert(1)",
    "https:///usage",
    "https://?plan",
    "https://.example",
    "https://bad..example",
    "https://-bad.example",
    "https://" .. ("part."):rep(52) .. "example",
    "https://999.1.1.1",
    "https://0x7f000001",
    "https://plan.example:0",
    "https://plan.example/#one#two",
    "https://plan.example:65536",
    "https://plan.example:bad",
    "https://plan.example:",
    "https://user@plan.example",
    "https://user:pass@plan.example",
    "https://@plan.example",
    "https://plan.example%40other.example",
    "https://plan.example\\@other.example/",
    "https://plan.example/a b",
    "https://plan.example/\n",
    "https://plan.example/\0",
    "https://plan.example/%0d%0A",
    "https://plan.example/%zz",
    "https://plan.example/\127",
  }) do
    local bucket = assert(snapshot({ { poolId = "plan", meters = { meter }, url = url } })).buckets[1]
    MiniTest.expect.equality(bucket.url, nil)
    MiniTest.expect.equality(bucket.windows, {
      { id = "weekly", used_percent = 82, status = "warning", resets_at = 4102444800 },
    })
  end
end

T["rejects malformed or duplicate entries as one snapshot"] = function()
  local first = { poolId = "alpha", meters = {} }
  for _, invalid in ipairs({
    nvim.empty_dict(),
    { first, first },
    { { poolId = "missing" } },
    { { poolId = "beta", meters = nvim.empty_dict() } },
    { { poolId = "beta", meters = { { meterId = "x" }, { meterId = "x" } } } },
  }) do
    MiniTest.expect.equality(snapshot(invalid), nil)
  end
  for _, bad in ipairs({
    { meterId = "" },
    { usedPercent = -1 },
    { usedPercent = "5" },
    { remaining = false },
    { used = math.huge },
    { limit = "0" },
    { unit = 3 },
    { status = false },
    { label = true },
    { window = "300" },
    { window = "P1MT" },
    { resetsAt = "2100-02-29T00:00:00Z" },
    { resetsAt = "2100-01-01T00:00:00+24:00" },
    { resetsAt = 123 },
  }) do
    bad.meterId = bad.meterId or "x"
    local result, err = snapshot({ first, { poolId = "beta", meters = { bad } } })
    MiniTest.expect.equality(result, nil)
    assert(err:find("meter"))
  end
end

return T
