local MiniTest = require("mini.test")
local T = MiniTest.new_set()
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local function request()
  return {
    action = "start",
    id = "op",
    agent = "mock",
    cwd = "/tmp",
    prompt = "private",
    task_phase = "implementation",
    comparison = { task = "issue", kind = "tested_coding", check = "lua-suite" },
  }
end

T["comparison requires opt-in and an explicit tested coding declaration without manual options"] = function()
  local control = require("louiselm.ui.session_control")
  local r = request()
  MiniTest.expect.equality(control.validate(r), nil)
  local study = require("louiselm.routing.comparison")
  MiniTest.expect.equality(study.eligible(r, { model = "normal" }), false)
  local defaults = { model = "normal", trial_model = "cheap" }
  MiniTest.expect.equality(study.eligible(r, defaults), true)
  r.options = { { id = "custom-model", value = "chosen" } }
  MiniTest.expect.equality(study.eligible(r, defaults), false)
  r.options = nil
  for _, kind in ipairs({ "security", "design", "release", "deployment", "coding" }) do
    r.comparison.kind = kind
    assert(control.validate(r):find("tested_coding", 1, true))
  end
  r.comparison.kind = "tested_coding"
  r.comparison.check = nil
  assert(control.validate(r):find("check", 1, true))
  r = request()
  r.task_phase = "design"
  assert(control.validate(r):find("implementation", 1, true))
  r = request()
  r.comparison = nil
  MiniTest.expect.equality(study.eligible(r, defaults), false)
end

T["only implementation may compare an explicitly different Model"] = function()
  local agent = require("louiselm.agent.config")
  local def = { command = "agent", provider = "test", delegation_defaults = {} }
  for _, defaults in ipairs({
    { trial_model = "other" },
    { model = "same", trial_model = "same" },
    { model = "same", trial_model = "" },
  }) do
    def.delegation_defaults.implementation = defaults
    local ok, errors = agent.normalize({ test = def })
    assert(not ok and errors[1].path:find("implementation", 1, true))
  end
  def.delegation_defaults.implementation = { model = "normal", trial_model = "cheap" }
  assert(agent.normalize({ test = def }))
  def.delegation_defaults.design = def.delegation_defaults.implementation
  local ok, errors = agent.normalize({ test = def })
  assert(not ok and errors[1].path:find("design", 1, true))
end

local function recorder()
  local directory = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(directory, "rf")
  end)
  return assert(require("louiselm.session.recording").new(directory, function() end))
end

local function await(run)
  local done, result, failure
  run(function(data, err)
    done, result, failure = true, data, err
  end)
  assert(nvim.wait(6000, function()
    return done
  end, 1))
  return result, failure and failure.message
end

local function enroll(store, n, draw, day, retry, model)
  return await(function(callback)
    store:reserve_comparison({
      id = "op" .. n,
      agent = "mock",
      provider = "service",
      normal = "normal",
      cheaper = model or "cheap",
      task = "task" .. (retry or n),
      check = "spec",
      retry_of = retry and "op" .. retry or nil,
      day = day or "2027-02-27",
      draw = draw,
    }, callback)
  end)
end

local function execute(store, sql)
  local result = nvim.system({ "sqlite3", "-bail", store.path }, { stdin = sql, text = true }):wait()
  assert(result.code == 0, result.stderr)
end

local function dispatch(store, i)
  execute(
    store,
    ([[
INSERT INTO turns(id,agent,provider,acp_session_id,prepared_at,options,model,cost_baseline)
VALUES('t%1','mock','service','session%1','2027-01-01T00:00:00Z','{"model":"normal"}','"normal"','{"currency":"USD","amount":0}');
INSERT INTO turn_events VALUES('t%1',1,'dispatch','2027-01-01T00:00:00Z','{}');
UPDATE coding_trials SET turn_id='t%1' WHERE id='op%1';
]]):gsub("%%1", tostring(i))
  )
end

T["serialized draws cap every four, each arm, repeated IDs and the UTC cutoff"] = function()
  local store = recorder()
  local stopped = assert(enroll(store, 101, 0, "2027-02-28"))
  MiniTest.expect.equality(stopped.arm, "ended")
  local count, last = { baseline = 0, candidate = 0, ordinary = 0 }, 0
  for i = 1, 81 do
    local row = assert(enroll(store, i, i == 4 and 1 or 0))
    dispatch(store, i)
    if row.arm == "candidate" then
      assert(i - last >= 4 and i ~= 4)
      last = i
    end
    count[row.arm] = count[row.arm] + 1
    assert(count.candidate <= math.floor(i / 4))
    if i == 1 then
      local duplicate, err = enroll(store, i, 0)
      assert(not duplicate and err:find("conflict", 1, true))
      local changed, reason = enroll(store, 103, 0, nil, nil, "different")
      assert(not changed and reason:find("conflict", 1, true))
    end
  end
  MiniTest.expect.equality(count, { baseline = 20, candidate = 20, ordinary = 41 })
  MiniTest.expect.equality(assert(enroll(store, 82, 0)).arm, "ended")
  execute(
    store,
    [[
UPDATE turns SET model='"cheap"',options='{"model":"cheap"}' WHERE id IN (SELECT turn_id FROM coding_trials WHERE arm='candidate');
UPDATE coding_trials SET grade='pass',graded=started WHERE arm<>'ordinary';
INSERT INTO turn_events SELECT turn_id,2,'cost',started,json_object('cost',json_object('currency','USD',
  'amount',CASE arm WHEN 'candidate' THEN 1 ELSE 2 END)) FROM coding_trials;
INSERT INTO turn_events SELECT turn_id,3,'outcome',started,'{"outcome":"completed","peer_response":true}' FROM coding_trials;
]]
  )
  local report = assert(await(function(cb)
    store:comparison_report(cb)
  end))
  MiniTest.expect.equality(report.result, "lower observed API cost per accepted task on candidate")
  MiniTest.expect.equality(report.candidate.cost_per_accepted_task, { currency = "USD", amount = 1 })
  local refused, err = enroll(store, 83, 0, nil, 5)
  assert(not refused and err:find("conflict", 1, true))
end

T["unconfirmed work and changed Providers cannot enable more candidate draws"] = function()
  local store = recorder()
  for i = 1, 5 do
    MiniTest.expect.equality(assert(enroll(store, i, 0)).arm, "baseline")
  end
  local switched, reason = await(function(cb)
    store:reserve_comparison({
      id = "other",
      task = "another",
      check = "spec",
      normal = "normal",
      cheaper = "cheap",
      agent = "mock",
      provider = "other",
      day = "2027-01-02",
      draw = 0,
    }, cb)
  end)
  assert(not switched and reason:find("conflict", 1, true))
  local report = assert(await(function(cb)
    store:comparison_report(cb)
  end))
  MiniTest.expect.equality(
    { report.baseline.unobserved, report.baseline.pending, report.baseline.unknown_cost },
    { 5, 5, 5 }
  )
end

T["failed candidate, linked helper and normal rescue charge the same arm with gaps visible"] = function()
  local store = recorder()
  for i = 1, 4 do
    assert(enroll(store, i, 0))
    dispatch(store, i)
  end
  local function grade(i, value)
    return await(function(callback)
      store:grade_comparison("op" .. i, value, callback)
    end)
  end
  local unverified, reason = grade(4, "fail")
  assert(not unverified and reason:find("conflict", 1, true))
  execute(
    store,
    [[
UPDATE turns SET model='"cheap"',options='{"model":"cheap"}' WHERE id='t4';
INSERT INTO turn_events VALUES('t4',2,'cost','2027-01-01T00:00:01Z','{"cost":{"amount":0,"currency":"USD"}}');
INSERT INTO turn_events VALUES('t4',3,'outcome','2027-01-01T00:00:02Z','{"outcome":"completed","peer_response":true,"usage":{"total_tokens":12,"cached_read_tokens":0}}');
]]
  )
  assert(grade(4, "fail"))
  assert(grade(4, "fail"))
  assert(not grade(4, "pass"))
  local retry = assert(enroll(store, 5, 0, "2027-03-01", 4))
  MiniTest.expect.equality({ retry.arm, retry.model }, { "candidate", "normal" })
  dispatch(store, 5)
  execute(
    store,
    [[
UPDATE turns SET cost_baseline='{"amount":1,"currency":"EUR"}' WHERE id='t5';
INSERT INTO turn_events VALUES('t5',2,'cost','2027-01-01T00:01:01Z','{"cost":{"amount":3,"currency":"EUR"}}');
INSERT INTO turn_events VALUES('t5',3,'outcome','2027-01-01T00:01:02Z','{"outcome":"completed","peer_response":true,"usage":{"total_tokens":5}}');
INSERT INTO turns SELECT 'helper',agent,provider,'other',prepared_at,options,model,NULL FROM turns WHERE id='t5';
INSERT INTO admission_events VALUES('helper','decision','mock','other','2027-01-01T00:01:00Z','{"parent_turn_id":"t4"}');
INSERT INTO turn_events VALUES('helper',1,'dispatch','2027-01-01T00:01:00Z','{}');
INSERT INTO turn_events VALUES('helper',2,'outcome','2027-01-01T00:01:01Z','{"outcome":"cancelled","peer_response":false}');
INSERT INTO option_events VALUES('change','observer',1,'mock','session4','2027-01-01T00:00:01Z','{}','{}','notification',NULL,'t4');
]]
  )
  assert(grade(5, "pass"))
  local report = assert(await(function(cb)
    store:comparison_report(cb)
  end))
  local tested = report.candidate
  MiniTest.expect.equality(
    { tested.tasks, tested.retries, tested.failures, tested.passes, tested.mixed },
    { 1, 1, 1, 1, 1 }
  )
  MiniTest.expect.equality(tested.accepted_tasks, 1)
  MiniTest.expect.equality(tested.first_passes, 0)
  MiniTest.expect.equality(tested.usage.turns, 3)
  MiniTest.expect.equality(tested.usage.outcomes.cancelled, 1)
  MiniTest.expect.equality(tested.usage.tokens.total_tokens.total, 17)
  MiniTest.expect.equality(tested.usage.tokens.total_tokens.samples, 2)
  MiniTest.expect.equality(tested.usage.tokens.cached_read_tokens.total, 0)
  MiniTest.expect.equality(tested.usage.costs[1].currency, "EUR")
  MiniTest.expect.equality(tested.usage.costs[1].total, 2)
  MiniTest.expect.equality(tested.usage.costs[2].total, 0)
  MiniTest.expect.equality(tested.unknown_cost, 1)
  MiniTest.expect.equality(report.baseline.unknown_cost, 3)
  MiniTest.expect.equality(report.result, "no clear result")
end

local function rate(input)
  return { currency = "USD", unit = 10, source = "invented", uncached_input = input, cached_input = 1, output = 5 }
end

local function read_report(store, prices)
  return assert(await(function(cb)
    store:comparison_report(cb, prices)
  end))
end

-- Synthetic counts following recorded turns.sqlite3 shapes, Bead 2yqts.1 #9963.
-- Only counts were inspected. No peer frame or event order is assumed.
T["a complete study reprices existing turns, but never mixes currencies or bases"] = function()
  local store = recorder()
  assert(enroll(store, 1, 0))
  execute(
    store,
    [[
DELETE FROM coding_trials;
INSERT INTO coding_trials(id,agent,provider,normal,cheaper,task,check_id,arm,turn_id,grade)
 WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<40)
 SELECT 'op'||i,'mock','service','normal','cheap','task'||i,'spec',
 CASE WHEN i<=20 THEN 'baseline' ELSE 'candidate' END,'t'||i,'pass' FROM n;
INSERT INTO turns SELECT turn_id,agent,provider,id,started,json_object('model',m),json_quote(m),
 '{"currency":"USD","amount":0}' FROM (SELECT *,CASE arm WHEN 'baseline' THEN normal ELSE cheaper END m FROM coding_trials);
INSERT INTO turn_events SELECT turn_id,1,'dispatch',started,'{}' FROM coding_trials;
INSERT INTO turn_events SELECT turn_id,3,'outcome',started,json_object('outcome','completed','peer_response',json('true'),
 'usage',json_object('input_tokens',2,'cached_read_tokens',8,'output_tokens',2,'thought_tokens',1,'total_tokens',12))
 FROM coding_trials;
]]
  )
  local prices = { mock = { normal = rate(6), cheap = rate(1) } }
  MiniTest.expect.equality(read_report(store).candidate.unknown_cost, 20)
  local report = read_report(store, prices)
  MiniTest.expect.equality(report.result, "lower estimated cost per accepted task on candidate")
  MiniTest.expect.equality(report.candidate.cost_basis, "computed")
  MiniTest.expect.equality(report.candidate.tokens, { uncached_input = 40, cached_input = 160, output = 40 })
  MiniTest.expect.equality(report.candidate.charges[1].price, prices.mock.cheap)
  MiniTest.expect.equality(report.candidate.cost_per_accepted_task, { currency = "USD", amount = 2 })
  prices.mock.cheap.uncached_input = 11
  MiniTest.expect.equality(read_report(store, prices).result, "lower estimated cost per accepted task on baseline")
  prices.mock.cheap.currency = "EUR"
  MiniTest.expect.equality(read_report(store, prices).result, "no clear result")
  prices.mock.cheap = nil
  MiniTest.expect.equality(read_report(store, prices).result, "no clear result")
  MiniTest.expect.equality(read_report(store).baseline.unknown_cost, 20)
  prices.mock.cheap = rate(1)
  execute(
    store,
    [[INSERT INTO turn_events SELECT turn_id,2,'cost',started,'{"cost":{"currency":"USD","amount":0}}'
 FROM coding_trials WHERE arm='candidate';]]
  )
  report = read_report(store, prices)
  MiniTest.expect.equality(report.candidate.cost_basis, "reported")
  MiniTest.expect.equality(report.candidate.cost_per_accepted_task.amount, 0)
  MiniTest.expect.equality(report.candidate.charges[1].price, nil)
  MiniTest.expect.equality(report.result, "no clear result")
  execute(store, "DELETE FROM turn_events WHERE turn_id='t21' AND kind='cost';")
  report = read_report(store, prices)
  MiniTest.expect.equality(report.candidate.cost_basis, "mixed")
  MiniTest.expect.equality(report.candidate.cost_per_accepted_task, nil)
  MiniTest.expect.equality(report.result, "no clear result")

  -- Twenty charges of 0.2 and ten each of 0.4 and 0 must tie.
  execute(
    store,
    [[
DELETE FROM turn_events WHERE kind='cost';
UPDATE turn_events SET data=json_set(data,'$.usage',json_object('input_tokens',n,'total_tokens',n,
 'cached_read_tokens',0,'output_tokens',0)) FROM (
 SELECT turn_id AS ref,CASE WHEN arm='baseline' THEN 2 WHEN rowid<=30 THEN 4 ELSE 0 END AS n FROM coding_trials
) WHERE turn_id=ref AND kind='outcome';
]]
  )
  prices.mock.normal = rate(1)
  MiniTest.expect.equality(read_report(store, prices).result, "no clear result")
end

T["cache writes, inclusive input, linked helpers and rescues charge only once"] = function()
  local store = recorder()
  assert(enroll(store, 1, 0))
  dispatch(store, 1)
  execute(
    store,
    [[
UPDATE coding_trials SET arm='candidate',grade='fail';
UPDATE turns SET model='"cheap"',options='{"model":"cheap"}';
INSERT INTO turn_events VALUES('t1',2,'outcome','2027-01-01T00:01:02Z','{"outcome":"completed","peer_response":true,"usage":{"input_tokens":2,"cached_read_tokens":8,"cached_write_tokens":4,"output_tokens":2,"total_tokens":16}}');
]]
  )
  assert(enroll(store, 2, 0, nil, 1))
  dispatch(store, 2)
  execute(
    store,
    [[
UPDATE coding_trials SET grade='pass' WHERE id='op2';
INSERT INTO turns SELECT 'helper','other',provider,'other',prepared_at,options,model,NULL FROM turns WHERE id='t2';
INSERT INTO admission_events VALUES('helper','decision','other','other','2027-01-01T00:01:00Z','{"parent_turn_id":"t1"}');
INSERT INTO turn_events VALUES('helper',1,'dispatch','2027-01-01T00:01:00Z','{}');
INSERT INTO turn_events VALUES('helper',2,'outcome','2027-01-01T00:01:02Z','{"outcome":"completed","peer_response":true,"usage":{"input_tokens":14,"cached_read_tokens":8,"cached_write_tokens":4,"output_tokens":2,"total_tokens":16}}');
INSERT INTO turn_events VALUES('t2',2,'outcome','2027-01-01T00:01:02Z','{"outcome":"completed","peer_response":true,"usage":{"input_tokens":10,"cached_read_tokens":0,"output_tokens":0,"total_tokens":10}}');
]]
  )
  local prices = { mock = { normal = rate(0), cheap = rate(2) } }
  MiniTest.expect.equality(read_report(store, prices).candidate.unknown_cost, 1)
  prices.other = { normal = rate(7) }
  local arm = read_report(store, prices).candidate
  MiniTest.expect.equality(arm.tokens, { uncached_input = 22, cached_input = 16, output = 4 })
  MiniTest.expect.equality(arm.cost_per_accepted_task, { currency = "USD", amount = 9 })
  prices.other.normal.currency = "EUR"
  MiniTest.expect.equality(read_report(store, prices).candidate.cost_per_accepted_task, nil)
end

T["unreconciled, incomplete, unconfirmed or conflicting measurements cannot supply an estimate"] = function()
  local store = recorder()
  assert(enroll(store, 1, 0))
  dispatch(store, 1)
  execute(
    store,
    [[
UPDATE coding_trials SET grade='pass';
INSERT INTO turn_events VALUES('t1',3,'outcome','2027-01-01T00:01:02Z','{"outcome":"completed","peer_response":true,"usage":{"input_tokens":2,"cached_read_tokens":8,"output_tokens":2,"total_tokens":12}}');
]]
  )
  local prices = { mock = { normal = rate(2) } }
  for _, sql in ipairs({
    "json_remove(data,'$.usage.cached_read_tokens')",
    "json_remove(data,'$.usage.total_tokens')",
    "json_remove(data,'$.usage.output_tokens')",
    "json_remove(data,'$.usage.input_tokens')",
    "json_set(data,'$.usage.total_tokens',4)",
    "json_set(data,'$.usage.total_tokens',13)",
    "json_set(data,'$.usage.thought_tokens',3)",
    "json_set(data,'$.peer_response',json('false'))",
  }) do
    execute(store, "UPDATE turn_events SET data=" .. sql .. " WHERE sequence=3")
    local arm = read_report(store, prices).baseline
    MiniTest.expect.equality(arm.unknown_cost, 1)
    MiniTest.expect.equality(arm.cost_per_accepted_task, nil)
    execute(
      store,
      [[UPDATE turn_events SET data='{"outcome":"completed","peer_response":true,"usage":{"input_tokens":2,"cached_read_tokens":8,"output_tokens":2,"total_tokens":12}}' WHERE sequence=3]]
    )
  end
  execute(
    store,
    [[INSERT INTO turn_events VALUES('t1',2,'cost','2027-01-01T00:01:01Z','{"cost":{"amount":1,"currency":"EUR"}}');]]
  )
  MiniTest.expect.equality(read_report(store, prices).baseline.unknown_cost, 1)
  execute(
    store,
    [[DELETE FROM turn_events WHERE sequence=2;
INSERT INTO option_events VALUES('change','observer',1,'mock','session1','2027-01-01T00:00:01Z','{}','{}','notification',NULL,'t1');]]
  )
  MiniTest.expect.equality(read_report(store, prices).baseline.unknown_cost, 1)
end

return T
