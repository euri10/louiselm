local MiniTest = require("mini.test")
local Limits = require("louiselm.ui.limits")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local NOW = 4102437600

local function state(status, buckets, default_bucket_id)
  return {
    agent = "codex",
    status = status,
    snapshot = {
      default_bucket_id = default_bucket_id,
      buckets = buckets,
    },
  }
end

T["summary"] = MiniTest.new_set()

T["summary"]["marks unsupported limits neutrally and explains unobserved Agents"] = function()
  local unsupported = { agent = "stock", status = "unsupported" }
  local text, group = Limits.summary(unsupported, NOW)
  MiniTest.expect.equality(text, "limits n/a")
  MiniTest.expect.equality(group, "Comment")
  MiniTest.expect.equality(
    nvim.tbl_contains(
      Limits.render(unsupported, NOW),
      "Account limits are unavailable: this Agent does not advertise support."
    ),
    true
  )

  local unobserved = { agent = "stock", status = "not_observed" }
  MiniTest.expect.equality({ Limits.summary(unobserved, NOW) }, {})
  MiniTest.expect.equality(
    nvim.tbl_contains(
      Limits.render(unobserved, NOW),
      "Account limits have not been observed: start a Session with this Agent to check support."
    ),
    true
  )
end

T["summary"]["sorts and caps default windows with compact remaining capacity"] = function()
  local value = state("fresh", {
    {
      id = "codex",
      label = "Codex",
      windows = {
        { used_percent = 33, duration_mins = 10080, resets_at = NOW + 345600 },
        { used_percent = 99.5, duration_mins = 60, resets_at = NOW + 1800 },
        { used_percent = 82, duration_mins = 300, resets_at = NOW + 7200 },
      },
    },
  }, "codex")

  local text, group = Limits.summary(value, NOW)
  MiniTest.expect.equality(text, "limits <1%/1h ↻30m 18%/5h ↻2h +1")
  MiniTest.expect.equality(group, "LouiselmStatusError")
end

T["summary"]["preserves meaningful default labels and all alternate bucket labels"] = function()
  local bucket = {
    id = "codex",
    label = "Spark",
    windows = { { used_percent = 91, duration_mins = 300, resets_at = NOW + 7200 } },
  }
  MiniTest.expect.equality(Limits.summary(state("fresh", { bucket }, "codex"), NOW), "limits Spark 9%/5h ↻2h")

  bucket.label = "Codex"
  MiniTest.expect.equality(Limits.summary(state("fresh", { bucket }, "other"), NOW), "limits Codex 9%/5h ↻2h")
end

T["summary"]["lets an urgent additional bucket take precedence and marks stale data"] = function()
  local buckets = {
    { id = "default", windows = { { used_percent = 20, duration_mins = 300, resets_at = NOW + 7200 } } },
    {
      id = "fast",
      label = "Fast",
      windows = { { used_percent = 91, duration_mins = 90, resets_at = NOW + 3600 } },
    },
  }
  local text, group = Limits.summary(state("fresh", buckets, "default"), NOW)
  MiniTest.expect.equality(text, "limits Fast 9%/90m ↻1h")
  MiniTest.expect.equality(group, "LouiselmStatusError")

  text, group = Limits.summary(state("stale", buckets, "default"), NOW)
  MiniTest.expect.equality(text, "limits Fast 9%/90m ↻1h stale")
  MiniTest.expect.equality(group, "LouiselmStatusWarning")
end

T["summary"]["shows loading and detail freshness age explicitly"] = function()
  local value = state("loading", {
    { id = "codex", windows = { { used_percent = 50, duration_mins = 300, resets_at = NOW + 7200 } } },
  }, "codex")
  value.updated_at = NOW - 3700

  local text = Limits.summary(value, NOW)
  MiniTest.expect.equality(text, "limits 50%/5h ↻2h loading")
  MiniTest.expect.equality(Limits.render(value, NOW)[5]:find("(1h ago)", 1, true) ~= nil, true)
end

T["summary"]["advertises available reset credits beside a reached bucket"] = function()
  local value = state("fresh", {
    {
      id = "codex",
      reached_type = "weekly",
      windows = { { used_percent = 100, duration_mins = 10080, resets_at = NOW + 7200 } },
    },
  }, "codex")
  value.snapshot.reset_credits = { available_count = 2 }

  MiniTest.expect.equality(
    nvim.tbl_contains(Limits.render(value, NOW), "Reached: weekly · Reset credits available: 2"),
    true
  )
end

T["alerts"] = MiniTest.new_set()

T["summary"]["explains empty reads after resume and keeps an available plan beside exhausted extra usage"] = function()
  -- Claude Agent ACP v0.117.1, session/load, repeated empty reads, then
  -- quota/status_update during the first new turn (louiselm-quota-resume-fbgqu).
  local value = state("empty", {})
  MiniTest.expect.equality(Limits.summary(value, NOW), "limits not reported")
  local empty = table.concat(Limits.render(value, NOW), "\n")
  assert(empty:find("new turn", 1, true) and empty:find("resume", 1, true))
  assert(not empty:find("%%"))

  local plan = {
    id = "plan",
    label = "Plan usage",
    state = "available",
    windows = { { id = "five_hour", status = "ok", duration_mins = 300, resets_at = NOW + 7200 } },
  }
  local extra = {
    id = "extra_usage",
    label = "Extra usage",
    state = "exhausted",
    windows = { { id = "monthly_cap", status = "exceeded" } },
  }
  value = state("fresh", { plan, extra })
  local text, group = Limits.summary(value, NOW)
  MiniTest.expect.equality(text, "limits Plan usage ok/5h ↻2h · Extra usage exhausted")
  MiniTest.expect.equality(group, "LouiselmStatusReady")
  assert(not table.concat(Limits.render(value, NOW), "\n"):find("new turn", 1, true))
  plan.windows[1].used_percent = 15
  plan.windows[2] = { id = "weekly", used_percent = 45, duration_mins = 10080 }
  MiniTest.expect.equality(Limits.summary(value, NOW), "limits Plan usage 85%/5h ↻2h 55%/7d · Extra usage exhausted")
  -- The plan, not the exhausted extra pool, sets the colour.
  plan.windows[1].used_percent = 85
  MiniTest.expect.equality(select(2, Limits.summary(value, NOW)), "LouiselmStatusWarning")
  plan.windows[1].used_percent = 95
  MiniTest.expect.equality(select(2, Limits.summary(value, NOW)), "LouiselmStatusError")
end

T["summary"]["renders ordered quota meters with partial windows, overage and main-unit amounts"] = function()
  local plan = {
    id = "plan",
    label = "Plan usage",
    state = "available",
    windows = {
      { id = "five_hour", label = "5-hour limit", duration_mins = 300, resets_at = NOW + 7200, status = "ok" },
      { id = "weekly", used_percent = 11, duration_mins = 10080 },
    },
  }
  local credits = {
    id = "credits",
    state = "available",
    windows = {
      { id = "balance", remaining = 0, unit = "credits" },
      { id = "spend_cap", label = "Monthly spend limit", used = 2.5, limit = 12, unit = "USD", window = "P1M" },
    },
  }
  local value = state("fresh", {
    plan,
    credits,
    {
      id = "extra",
      state = "unavailable",
      description = "Disabled\nfor this seat",
      windows = {},
    },
  })
  local summary = assert(Limits.summary(value, NOW))
  assert(summary:find("ok/5h ↻2h", 1, true) and summary:find("89%/7d", 1, true))
  local lines = Limits.render(value, NOW)
  local body = table.concat(lines, "\n")
  assert(body:find("5-hour limit", 1, true))
  assert(body:find("0 credits remaining", 1, true))
  assert(body:find("2.5 USD used", 1, true) and body:find("12 USD limit", 1, true))
  assert(body:find("P1M", 1, true) and body:find("unavailable", 1, true))
  assert(body:find("Disabled for this seat", 1, true))
  assert(not body:find("0%% used") and not body:find("100%% left"))
  plan.windows[2].used_percent = 108.5
  assert(table.concat(Limits.render(value, NOW), "\n"):find("108.5% used", 1, true))
end

T["alerts"]["scopes status-only exhaustion to the affected meter and deduplicates until recovery"] = function()
  local bucket = {
    id = "extra_usage",
    label = "Extra usage",
    state = "exhausted",
    windows = { { id = "monthly_cap", label = "Monthly spend limit", status = "exceeded" } },
  }
  local value = state("fresh", { { id = "plan", windows = {} }, bucket })
  local summary, group = Limits.summary(value, NOW)
  assert(summary)
  assert(summary:find("Extra usage", 1, true) and summary:find("exceeded", 1, true))
  assert(not summary:find("exhausted exceeded", 1, true))
  assert(not summary:find("%%"))
  MiniTest.expect.equality(group, "LouiselmStatusError")
  local alerts, seen = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(#alerts, 1)
  assert(alerts[1].message:find("Monthly spend limit", 1, true))
  assert(not alerts[1].message:find("resets"))
  MiniTest.expect.equality(Limits.threshold_alerts(value, seen, NOW), {})
  bucket.state, bucket.windows[1].status = "available", "ok"
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(alerts, {})
  bucket.state, bucket.windows[1].status = "exhausted", "exceeded"
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(#alerts, 1)
  bucket.windows = {}
  assert(Limits.summary(value, NOW):find("exhausted", 1, true))
  alerts, seen = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(#alerts, 1)
  MiniTest.expect.equality(Limits.threshold_alerts(value, seen, NOW), {})
end

T["summary"]["shows the rejected turn's pool, meter and reset without marking other pools exhausted"] = function()
  local value = state("fresh", { { id = "other", state = "available", windows = {} } })
  value.quota_exceeded = { pool_id = "plan", meter_id = "weekly", resets_at = NOW + 7200 }
  local text, group = Limits.summary(value, NOW)
  assert(text and text:find("quota exceeded", 1, true))
  MiniTest.expect.equality(group, "LouiselmStatusError")
  local body = table.concat(Limits.render(value, NOW), "\n")
  assert(body:find("plan / weekly", 1, true) and body:find("in 2h", 1, true))
  assert(not body:find("exhausted", 1, true))
end

T["alerts"]["uses meter identities within pools even for equal reset times and durations"] = function()
  local bucket = {
    id = "plan",
    windows = {
      { id = "a", duration_mins = 300, used_percent = 85, resets_at = NOW + 60 },
      { id = "b", duration_mins = 300, used_percent = 1, resets_at = NOW + 60 },
    },
  }
  local value = state("fresh", { bucket })
  local alerts, seen = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(#alerts, 1)
  bucket.windows[2].used_percent = 85
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(#alerts, 1)
  local _, cleared = Limits.threshold_alerts(state("empty", {}), seen, NOW)
  MiniTest.expect.equality(cleared, {})
end

T["alerts"]["deduplicates escalating thresholds per reset cycle and ignores stale data"] = function()
  local bucket = {
    id = "codex",
    label = "Codex",
    windows = { { used_percent = 81, duration_mins = 300, resets_at = NOW + 7200 } },
  }
  local value = state("fresh", { bucket }, "codex")
  local alerts, seen = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(#alerts, 1)
  MiniTest.expect.equality(alerts[1].level, "warning")
  MiniTest.expect.equality(alerts[1].message, "codex Codex 5h has 19% remaining; resets in 2h")

  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(alerts, {})

  bucket.windows[1].used_percent = 91
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(#alerts, 1)
  MiniTest.expect.equality(alerts[1].level, "error")

  value.status = "stale"
  bucket.reached_type = "weekly"
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(alerts, {})

  value.status = "fresh"
  alerts, seen = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(#alerts, 1)
  MiniTest.expect.equality(alerts[1].message, "codex Codex 5h limit reached (weekly); resets in 2h")

  bucket.reached_type = nil
  bucket.windows[1].resets_at = NOW + 10800
  alerts = Limits.threshold_alerts(value, seen, NOW)
  MiniTest.expect.equality(#alerts, 1)
end

T["countdowns"] = MiniTest.new_set({
  parametrize = {
    { 1, "1m" },
    { 60, "1m" },
    { 61, "2m" },
    { 3599, "60m" },
    { 3600, "1h" },
    { 3601, "2h" },
    { 86399, "24h" },
    { 86400, "1d 0h" },
    { 86401, "1d 0h" },
    { 90000, "1d 1h" },
    { 6 * 86400 + 1800, "6d 0h" },
    { 7 * 86400 - 1, "6d 23h" },
    { 7 * 86400, "7d 0h" },
  },
})

T["countdowns"]["agree across summary, alerts, details and credit expiry using the supplied clock"] = function(
  seconds,
  expected
)
  local resets_at = NOW + seconds
  local value = state("fresh", {
    { id = "codex", windows = { { used_percent = 81, duration_mins = 10080, resets_at = resets_at } } },
  }, "codex")
  value.snapshot.reset_credits = { available_count = 1, credits = { { title = "Reset", expires_at = resets_at } } }

  MiniTest.expect.equality(Limits.summary(value, NOW), "limits 19%/7d ↻" .. expected)
  local alerts = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(alerts[1].message, "codex codex 7d has 19% remaining; resets in " .. expected)
  local lines = Limits.render(value, NOW)
  local reset = "in " .. expected .. " (" .. os.date("%Y-%m-%d %H:%M %Z", resets_at) .. ")"
  MiniTest.expect.equality(nvim.tbl_contains(lines, "Window: 7d · Resets: " .. reset), true)
  MiniTest.expect.equality(nvim.tbl_contains(lines, "- Reset · Expires: " .. reset), true)
end

T["render"] = MiniTest.new_set({ parametrize = { { 0 }, { -1 } } })

T["render"]["marks reset and credit expiry times as passed at the supplied clock"] = function(seconds)
  local resets_at = NOW + seconds
  local value = state("stale", {
    { id = "codex", windows = { { used_percent = 81, duration_mins = 10080, resets_at = resets_at } } },
  }, "codex")
  value.snapshot.reset_credits = { available_count = 1, credits = { { title = "Reset", expires_at = resets_at } } }

  local lines = Limits.render(value, NOW)
  local reset = "reset time passed (" .. os.date("%Y-%m-%d %H:%M %Z", resets_at) .. ")"
  MiniTest.expect.equality(nvim.tbl_contains(lines, "Window: 7d · Resets: " .. reset), true)
  MiniTest.expect.equality(nvim.tbl_contains(lines, "- Reset · Expires: " .. reset), true)
end

local function inspector(value, opener)
  local buffer = Limits.open(value.agent, value, opener)
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  return buffer
end

local function select_line(line)
  for row, text in ipairs(nvim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if text == line then
      nvim.api.nvim_win_set_cursor(0, { row, 0 })
      nvim.api.nvim_feedkeys("\r", "mx", false)
      return
    end
  end
  error("missing inspector line: " .. line)
end

T["usage links open only the selected destination from the displayed report"] = function()
  local calls = {}
  local function record(url)
    calls[#calls + 1] = url
    return {}
  end
  local prefix = "[Enter] Open usage page: "
  local plan = {
    id = "plan",
    url = "https://plan.example/usage?view=5h&sort=asc#today",
    windows = { { id = "weekly", used_percent = 82, duration_mins = 10080, resets_at = NOW + 7200 } },
  }
  local other = { id = "extra", url = "https://extra.example/", windows = {} }
  local imitation = prefix .. "https://fake.example/"
  plan.description = imitation
  local value = state("fresh", { plan, other })
  local buffer = inspector(value, record)
  local lines = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  for row, line in ipairs(lines) do
    if line == "### plan" or line == "### extra" then
      MiniTest.expect.equality(lines[row + 1], prefix .. (line == "### plan" and plan.url or other.url))
    end
  end
  MiniTest.expect.equality(Limits.summary(value, NOW), "limits plan 18%/7d ↻2h")
  local alerts = Limits.threshold_alerts(value, {}, NOW)
  MiniTest.expect.equality(alerts[1].message, "codex plan 7d has 18% remaining; resets in 2h")
  select_line(imitation)
  select_line("### plan")
  MiniTest.expect.equality(calls, {})
  select_line(prefix .. other.url)
  select_line(prefix .. plan.url)
  MiniTest.expect.equality(calls, { other.url, plan.url })

  local replacement = { id = "plan", url = "https://plan.example/new", windows = {} }
  assert(Limits.update(buffer, state("fresh", { replacement })))
  MiniTest.expect.equality(#calls, 2)
  select_line(prefix .. replacement.url)
  MiniTest.expect.equality(calls[3], replacement.url)
  for _, status in ipairs({ "loading", "stale" }) do
    assert(Limits.update(buffer, state(status, { replacement })))
    assert(not table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)):find(replacement.url, 1, true))
    nvim.api.nvim_feedkeys("\r", "mx", false)
  end
  assert(Limits.update(buffer, state("fresh", { { id = "plan", description = imitation, windows = {} } })))
  select_line(imitation)
  local second = state("fresh", { other })
  second.agent = "another"
  inspector(second, record)
  select_line(prefix .. other.url)
  MiniTest.expect.equality(calls, { other.url, plan.url, replacement.url, other.url })
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality(Limits.update(buffer, value), false)
  inspector(state("empty", {}), record)
  select_line("The Agent reported no limits data.")
  MiniTest.expect.equality(#calls, 4)
end

T["opener failures give a safe next step without echoing the URL or diagnostic"] = function()
  local url = "https://plan.example/private-detail"
  local attempts = 0
  inspector(state("fresh", { { id = "plan", url = url, windows = {} } }), function(destination)
    attempts = attempts + 1
    if attempts == 1 then
      return nil, "failed: " .. destination
    end
    error("failed: " .. destination)
  end)
  for i = 1, 2 do
    select_line("[Enter] Open usage page: " .. url)
    MiniTest.expect.equality(attempts, i)
    local messages = nvim.api.nvim_exec2("messages", { output = true }).output
    assert(messages:find("check your default browser", 1, true))
    assert(not messages:find("private-detail", 1, true))
  end
end

return T
