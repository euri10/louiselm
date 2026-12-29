-- A separate editor exits without Disposal after a committed waiting entry.
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local root = nvim.fn.getcwd()
local directory = assert(nvim.env.LOUISELM_QUEUE_TEST_DIR)
nvim.fn.mkdir(directory, "p", 448)
local settled_mode = nvim.env.LOUISELM_QUEUE_TEST_SETTLED == "1"
local replacement_phase = nvim.env.LOUISELM_QUEUE_TEST_REPLACEMENT
-- Synthetic order using the sessionActivity shape in tests/session/api_spec.lua
-- (claude/f995461f-3871-4cd4-81d9-330b5a697424). Leave background activity
-- running across an acknowledged cancellation of a client prompt.
local background = replacement_phase == "background" or replacement_phase == "overlap"
local api = assert(require("louiselm.session").new({
  mock = {
    provider = "test",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      background
          and [[lua require('louiselm.dev.mock_agent').run({prompt_updates={{sessionUpdate="session_info_update",_meta={["io.github.euri10.louiselm.sessionActivity"]={version=1,state="running"}}}}})]]
        or "lua require('louiselm.dev.mock_agent').run()",
      -- The mock owns a separate group. Exit on EOF if the test kills its editor.
      "-c",
      "qa!",
    },
    env = {
      LOUISELM_MOCK_MODE = replacement_phase == "drained" and "echo"
        or (replacement_phase ~= nil and replacement_phase ~= "" and "hold" or "permission"),
    },
  },
}, nil, { usage_directory = directory }))
local session = assert(api:create_session("mock", { cwd = root }, function(value, err)
  assert(value, err)
  if background then
    assert(value:enqueue("interrupt before exit", function(id, enqueue_error)
      assert(id, enqueue_error)
    end))
  elseif replacement_phase == "recording_failure" then
    assert(nvim.uv.fs_chmod(directory, 511))
    assert(nvim.uv.fs_stat(directory).mode % 512 == 511)
    local prompt = { { type = "text", text = "selection" }, { type = "text", text = "review" } }
    assert(value:enqueue(prompt, function(id, enqueue_error)
      assert(id, enqueue_error)
    end, nil, "review", { { label = "selection", text = "selection" } }))
  elseif replacement_phase == "drained" then
    assert(value:enqueue("finished before exit", function(id, enqueue_error)
      assert(id, enqueue_error)
    end))
  elseif replacement_phase == "disposed_active" or replacement_phase == "power_loss" then
    assert(value:enqueue("interrupted instruction", function(id, enqueue_error)
      assert(id, enqueue_error)
    end))
  else
    assert(value:prompt("held before restart"))
  end
end))
local saved = false
local function publish_ready()
  if saved then
    return
  end
  if
    settled_mode
    and (
      session:inspect().status ~= "ready"
      or session.queue == nil
      or session.queue.busy
      or not session:queue_inspect().paused
    )
  then
    return
  end
  saved = true
  api:flush_recording(function(recording_error)
    assert(recording_error == nil)
    nvim.fn.writefile({ session:inspect().acp_session_id }, directory .. "/ready")
    if nvim.env.LOUISELM_QUEUE_TEST_GRACEFUL == "1" then
      nvim.schedule(function()
        if replacement_phase == "overlap" then
          assert(nvim.wait(15000, function()
            return nvim.uv.fs_stat(directory .. "/quit") ~= nil
          end))
        end
        nvim.cmd("qa!")
      end)
    end
  end)
end

-- Leave a DELETE journal hot when the parent kills the editor's process group.
-- Spill the changed queue page before signalling, without racing COMMIT.
local function interrupt_write(path)
  local output = ""
  local writer = nvim.system({ "sqlite3", "-batch", "-bail", "-init", "/dev/null", path }, {
    stdin = true,
    stdout = function(err, data)
      assert(err == nil, err)
      output = output .. (data or "")
      if output:find("spilled", 1, true) then
        nvim.schedule(publish_ready)
      end
    end,
  })
  writer:write([[
PRAGMA cache_size=1;
BEGIN IMMEDIATE;
UPDATE queues SET revision=revision+1, payload='uncommitted';
INSERT INTO phone_outbox(payload) VALUES(hex(zeroblob(131072)));
.print spilled
]])
end

session:on(function(event)
  if replacement_phase == "recording_failure" then
    if
      event.type == "queue_changed"
      and event.data.active_status == "not_sent"
      and event.data.paused
      and not event.data.pending
    then
      assert(event.data.reason:find("0700", 1, true))
      nvim.fn.writefile({ session:inspect().acp_session_id }, directory .. "/ready")
    end
    return
  end
  if background then
    if event.type == "prompt_dispatched" then
      nvim.schedule(function()
        assert(session:cancel())
      end)
    elseif
      event.type == "queue_changed"
      and event.data.stop
      and event.data.stop.status == "acknowledged"
      and not event.data.pending
      and session:inspect().status == "running"
    then
      publish_ready()
    end
    return
  end
  if
    replacement_phase == "drained"
    and event.type == "queue_changed"
    and event.data.revision > 0
    and event.data.active == nil
    and #event.data.entries == 0
    and not event.data.pending
    and not saved
  then
    -- The editor drained its queue, then quits with the Session still open,
    -- as VimLeavePre's abandon_all does (ui/chat/command.lua).
    saved = true
    nvim.schedule(function()
      assert(session:abandon())
      api:flush_recording(function(recording_error)
        assert(recording_error == nil)
        nvim.fn.writefile({ session:inspect().acp_session_id }, directory .. "/ready")
        nvim.schedule(function()
          nvim.cmd("qa!")
        end)
      end)
    end)
  elseif
    (replacement_phase == "disposed_active" or replacement_phase == "power_loss")
    and event.type == "queue_changed"
    and event.data.active_status == "dispatched"
    and event.data.active_turn_id ~= nil
    and not event.data.pending
    and not saved
  then
    if replacement_phase == "power_loss" then
      -- The parent kills this editor after both dispatch records are durable.
      publish_ready()
      return
    end
    saved = true
    nvim.schedule(function()
      assert(session:abandon())
      api:flush_recording(function(recording_error)
        assert(recording_error == nil)
        nvim.fn.writefile({ session:inspect().acp_session_id }, directory .. "/ready")
      end)
    end)
  elseif
    replacement_phase ~= nil
    and replacement_phase ~= ""
    and event.type == "prompt_dispatched"
    and event.data.display_text == "held before restart"
  then
    assert(session:enqueue("saved for review", function(id, err)
      assert(id, err)
      if replacement_phase == "plain_stop" then
        session.client.cancel = function()
          return true
        end
        assert(session:stop(event.data.turn_id))
        return
      elseif replacement_phase == "cancelling" or replacement_phase:match("^interrupt_") then
        session.client.cancel = function()
          return true
        end
      end
      if replacement_phase:match("^interrupt_") then
        local store = session.owner.queue_store
        local save = store.save
        store.save = function(owner, queue_id, revision, snapshot, callback)
          if replacement_phase == "interrupt_" .. snapshot.state.revision then
            interrupt_write(owner.path)
          else
            save(owner, queue_id, revision, snapshot, callback)
          end
        end
      elseif replacement_phase == "admitting" then
        local store = session.owner.queue_store
        local save = store.save
        store.save = function(owner, queue_id, revision, snapshot, callback)
          if snapshot.state.replacement ~= nil and snapshot.state.replacement.status == "admitting" then
            save(owner, queue_id, revision, snapshot, function(save_error)
              assert(save_error == nil)
              publish_ready()
            end)
          else
            save(owner, queue_id, revision, snapshot, callback)
          end
        end
      end
      assert(session:stop_and_send(event.data.turn_id, "saved replacement", function(replacement_id, replacement_error)
        assert(replacement_id, replacement_error)
      end))
    end))
  elseif
    replacement_phase == "cancelling"
    and event.type == "queue_changed"
    and event.data.replacement ~= nil
    and event.data.replacement.status == "cancelling"
    and event.data.replacement.cancellation == "requested"
    and not event.data.pending
  then
    -- The reservation callback precedes the Stop and cancellation writes.
    -- Crash while waiting for the Agent, after those writes have committed.
    publish_ready()
  elseif
    (replacement_phase == "dispatched" or replacement_phase == "plain_stop")
    and event.type == "queue_changed"
    and ((event.data.replacement ~= nil and event.data.replacement.status == "dispatched") or (event.data.stop ~= nil and event.data.stop.status == "requested"))
    and not event.data.pending
  then
    publish_ready()
  elseif event.type == "permission_requested" then
    assert(session:enqueue("saved for review", function(id, err)
      assert(id, err)
      if settled_mode then
        assert(session:cancel())
      else
        publish_ready()
      end
    end))
  elseif settled_mode and (event.type == "queue_changed" or event.type == "state_changed") then
    nvim.defer_fn(publish_ready, 10)
  end
end)
