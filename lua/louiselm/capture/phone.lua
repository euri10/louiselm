---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim
local M = {}

local function hex(s, len)
  return type(s) == "string" and #s == len and s:match("^[0-9a-f]+$") ~= nil
end

local function safe(s)
  return type(s) == "string" and #s > 0 and #s <= 8192 and not s:find("%c") and n.fn.strtrans(s) == s
end

local function valid_list(t)
  if type(t) ~= "table" or not n.islist(t) then
    return false
  end
  for _, s in ipairs(t) do
    if not safe(s) then
      return false
    end
  end
  return true
end

local function paired(device)
  return device.device_name
    .. "  ·  Paired "
    .. os.date("%d %b %Y at %H:%M:%S", math.floor(device.paired_at_ms / 1000))
end

local function devices(result)
  if
    not result
    or type(result.network) ~= "table"
    or type(result.devices) ~= "table"
    or not n.islist(result.devices)
    or #result.devices ~= result.paired_device_count
  then
    return false
  end
  local seen = {}
  for _, dev in ipairs(result.devices) do
    if
      type(dev) ~= "table"
      or not safe(dev.device_name)
      or not safe(dev.device_id)
      or not dev.device_id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$")
      or type(dev.paired_at_ms) ~= "number"
      or dev.paired_at_ms < 1
      or dev.paired_at_ms > 253402300799999
      or seen[dev.device_id]
      or seen[paired(dev)]
    then
      return false
    end
    seen[dev.device_id], seen[paired(dev)] = true, true
  end
  return true
end

local function keys(reply)
  return hex(reply.enrolled_key, 130)
    and hex(reply.read_key, 130)
    and reply.read_key ~= reply.enrolled_key
    and reply.read_key:sub(1, 2) == "04"
    and reply.enrolled_key:sub(1, 2) == "04"
end

local function remaining(deadline)
  local left = math.max(0, math.ceil((deadline - n.uv.hrtime() / 1e6) / 1000))
  return string.format("%d:%02d left", math.floor(left / 60), left % 60)
end

---Register local phone setup. Each invocation owns its view, timer and command callbacks.
---@param command? string[] Configured local capture executable and fixed arguments.
---@param agents string[] Names of configured Agents.
---@return fun() dispose Close the current view before replacing this configuration.
function M.register(command, agents)
  local service = command or { "louiselm-capture" }
  table.sort(agents)
  local retire
  local function open()
    if retire then
      retire()
    end
    if n.o.lines < 20 or n.o.columns < 62 then
      n.notify("Enlarge Neovim for phone setup.", n.log.levels.WARN)
      return
    end
    local live = true
    local timer, deadline
    local phone, offer, comparison
    local folders, allowed, operate
    local home, choose, review, manage, verify, start, compare
    local function stop()
      if timer and not timer:is_closing() then
        timer:close()
      end
      timer = nil
    end
    local function run(args, done)
      if not live and args[2] ~= "cancel" then
        return
      end
      local argv = n.list_extend(n.deepcopy(service), { "--require-interface=1" })
      n.list_extend(argv, args)
      local ok, job = pcall(n.system, argv, { text = true, timeout = 8000, cwd = n.fn.getcwd() }, function(r)
        n.schedule(function()
          if r.code ~= 0 or r.signal ~= 0 or not r.stdout or #r.stdout > 262144 then
            local refused = r.stderr == "louiselm-capture: invalid command: phone-control request refused: revoked\n"
            done(nil, refused)
          elseif args[1] == "pair" then
            done(r.stdout)
          else
            local decoded, value = pcall(n.json.decode, r.stdout)
            done(decoded and type(value) == "table" and value or nil)
          end
        end)
      end)
      if not ok or not job then
        done(nil)
      end
    end
    local function admin(action, args, done)
      run(n.list_extend({ "phone-control", action, "--device-id", phone.device_id }, args), done)
    end
    local function matches(r, kind, v)
      return r and r.v == v and r.type == kind and r.device_id == phone.device_id
    end
    local function cancel(refuse, done)
      stop()
      local previous = offer
      offer, comparison = nil, nil
      if not previous then
        return
      end
      local args = { "--enrollment-id", previous.enrollment_id }
      if refuse then
        args[#args + 1] = "--refuse"
      end
      admin("cancel", args, function(r)
        if live and done then
          done(
            matches(r, "enrollment_cancelled", 2) and r.enrollment_id == previous.enrollment_id and r.refuse == refuse
          )
        end
      end)
    end
    local draw, close = require("louiselm.capture.phone_view").open(function()
      live = false
      stop()
      cancel(false)
    end)
    retire = close
    local function wait_for(title)
      draw({ title = title, footer = "Please wait…" })
    end
    local function failed(message)
      stop()
      draw({
        title = message or "Cannot reach the receiver",
        note = "Check the capture service on this laptop.",
        footer = "Enter   Check status",
        enter = home,
      })
    end
    local function later(callback)
      stop()
      timer = n.defer_fn(function()
        if live then
          callback()
        end
      end, 1900)
    end
    local function paired_again()
      draw({
        title = "Start approval",
        step = 2,
        note = "Check that the phone no longer shows live Sessions.",
        rows = { paired(phone), "Pairing             Kept", "Session access is off" },
        footer = "Enter   Review access",
        enter = choose,
        back = home,
      })
    end
    local function end_access(forget)
      local action = forget and "forget" or "off"
      draw({
        title = forget and "Forget this phone?" or "Turn off Session access?",
        typing = true,
        note = forget and "This ends pairing, uploads and Session access."
          or "This ends reading and acting on this phone.",
        rows = {
          paired(phone),
          forget and "Original recordings stay on the phone." or "Pairing and recordings are kept.",
          forget and "You will need a new QR code to pair again."
            or "Offline Session copies clear on confirmed revocation.",
        },
        footer = "Type " .. action .. " and press Enter.",
        back = manage,
        enter = function(_, text)
          if text ~= action then
            return
          end
          wait_for("Checking phone access")
          admin(forget and "forget" or "disable", {}, function()
            if not live then
              return
            end
            if forget then
              run({ "status" }, function(r)
                if not devices(r) then
                  return failed("Forget not confirmed")
                end
                for _, d in ipairs(r.devices) do
                  if d.device_id == phone.device_id then
                    return failed("Forget not confirmed")
                  end
                end
                draw({ title = "Phone forgotten", enter = home })
              end)
            else
              admin("inspect-grant", {}, function(_, absent)
                if absent then
                  paired_again()
                else
                  failed("Turn off not confirmed")
                end
              end)
            end
          end)
        end,
      })
    end
    local function summary(scope)
      return {
        "Phone         " .. paired(phone),
        "Folders       " .. table.concat(scope.projects, ", "),
        "Agents        " .. table.concat(scope.agents, ", "),
        "Permissions   Read content"
          .. (n.tbl_contains(scope.groups, "operate_sessions") and ", Operate Sessions" or ""),
      }
    end
    local function scope()
      return { projects = folders, agents = allowed, groups = operate and { "read", "operate_sessions" } or { "read" } }
    end
    local function approved(r)
      return matches(r, "grant_inspection", 2)
        and r.scope_approved == true
        and keys(r)
        and hex(r.grant_id, 32)
        and type(r.grant_revision) == "number"
        and r.grant_revision > 0
        and type(r.scope) == "table"
        and valid_list(r.scope.projects)
        and valid_list(r.scope.agents)
        and valid_list(r.scope.groups)
        and #r.scope.projects > 0
        and #r.scope.agents > 0
        and n.tbl_contains(r.scope.groups, "read")
    end
    verify = function()
      admin("inspect-grant", {}, function(r)
        if not live then
          return
        end
        if
          not approved(r)
          or not comparison
          or r.enrolled_key ~= comparison.enrolled_key
          or r.read_key ~= comparison.read_key
          or not n.deep_equal(r.scope, scope())
        then
          return failed("Approval not confirmed")
        end
        comparison = nil
        draw({
          step = 4,
          title = "Ready",
          note = "Open Sessions on the phone.",
          rows = summary(r.scope),
          footer = "Enter   Done",
          enter = home,
        })
      end)
    end
    local function decide(_, text)
      if not offer or not comparison or n.uv.hrtime() / 1e6 >= deadline then
        return
      end
      if text == "refuse" then
        wait_for("Refusing approval")
        cancel(true, function(ok)
          if not ok then
            return failed("Refusal not confirmed")
          end
          draw({ step = 3, title = "Approval refused", note = "The phone can still upload notes.", enter = home })
        end)
      elseif text == "approve" then
        stop()
        local args = {
          "--enrollment-id",
          offer.enrollment_id,
          "--enrolled-key",
          comparison.enrolled_key,
          "--read-key",
          comparison.read_key,
        }
        for _, list in ipairs({ { "--project", folders }, { "--agent", allowed }, { "--group", scope().groups } }) do
          for _, value in ipairs(list[2]) do
            n.list_extend(args, { list[1], value })
          end
        end
        offer = nil
        wait_for("Checking approval")
        admin("approve", args, function()
          if live then
            verify()
          end
        end)
      end
    end
    local function expire()
      -- The receiver owns expiry. A conservative local deadline is not a cancellation.
      stop()
      offer, comparison = nil, nil
      draw({
        step = 3,
        title = "Time is up",
        note = "Start a new approval for this phone.",
        footer = "s   Start again",
        start = review,
      })
    end
    compare = function()
      if not offer then
        return
      end
      if n.uv.hrtime() / 1e6 >= deadline then
        return expire()
      end
      admin("inspect", {}, function(r)
        if not live or not offer then
          return
        end
        if n.uv.hrtime() / 1e6 >= deadline then
          return expire()
        end
        if
          not matches(r, "enrollment_inspection", 2)
          or r.enrollment_id ~= offer.enrollment_id
          or r.expires_at_ms ~= offer.expires_at_ms
        then
          cancel(false)
          return failed("Approval not confirmed")
        end
        if
          keys(r)
          and type(r.matching_code) == "string"
          and r.matching_code:match("^%d%d%d%d%d%d%d%d$")
          and (not comparison or n.deep_equal(r, comparison))
        then
          comparison = r
          draw({
            title = "Compare codes",
            step = 3,
            note = "Check all eight digits on the unlocked phone.    " .. remaining(deadline),
            secret = { "  " .. r.matching_code:sub(1, 4) .. " " .. r.matching_code:sub(5) .. "  " },
            rows = summary(scope()),
            typing = true,
            footer = "If the codes match, type approve and press Enter.",
            hint = "Type refuse to decline.   Esc   Cancel",
            enter = decide,
          })
        elseif not comparison and r.enrolled_key == "" and r.read_key == "" and r.matching_code == n.NIL then
          draw({
            title = "Start approval",
            step = 2,
            note = "On the phone, tap Continue.",
            rows = { paired(phone), remaining(deadline), "Waiting for both public keys…" },
            footer = "Esc   Cancel approval",
          })
        else
          cancel(false)
          return failed("Approval not confirmed")
        end
        later(compare)
      end)
    end
    start = function()
      wait_for("Starting approval")
      deadline = n.uv.hrtime() / 1e6 + 120000
      admin("start", {}, function(r)
        if
          not matches(r, "enrollment_started", 2)
          or not hex(r.enrollment_id, 32)
          or type(r.expires_at_ms) ~= "number"
        then
          return failed("Approval not confirmed")
        end
        local seconds, micros = n.uv.gettimeofday()
        local left = r.expires_at_ms - seconds * 1000 - micros / 1000
        deadline = math.min(deadline, n.uv.hrtime() / 1e6 + math.max(left, 0))
        offer = r
        if not live then
          return cancel(false)
        end
        compare()
      end)
    end
    review = function()
      local rows = summary(scope())
      for _, row in ipairs(rows) do
        if n.fn.strdisplaywidth(row) > n.api.nvim_win_get_width(0) - 4 then
          return failed("Scope too wide to review safely")
        end
      end
      draw({
        title = "Start approval",
        step = 2,
        note = "Check the folders, Agents and permissions before you start.",
        rows = rows,
        footer = "s   Start approval now   ·   You have 2 minutes.",
        hint = "Esc   Edit choices",
        back = choose,
        start = start,
      })
    end
    local function select_many(title, options, selection)
      local function edit(i)
        local option = options[i]
        if option then
          local selected = n.tbl_contains(selection, option)
          if selected then
            for j, item in ipairs(selection) do
              if option == item then
                table.remove(selection, j)
                break
              end
            end
          else
            selection[#selection + 1] = option
          end
        end
        local rows = {}
        for _, s in ipairs(options) do
          rows[#rows + 1] = (n.tbl_contains(selection, s) and "[x] " or "[ ] ") .. s
        end
        draw({
          title = title,
          step = 2,
          choices = rows,
          footer = "Space   Toggle selection     Enter   Done",
          hint = "Esc   Back",
          back = choose,
          enter = choose,
          toggle = edit,
        })
      end
      edit(0)
    end
    local function access(i)
      if i == 2 then
        operate = not operate
      end
      draw({
        title = "Access",
        step = 2,
        note = "Actions also need a fingerprint or the phone PIN.",
        choices = { "[x] Read content", (operate and "[x]" or "[ ]") .. " Operate Sessions" },
        footer = "Space   Toggle selection     Enter   Review access",
        back = choose,
        enter = choose,
        toggle = access,
      })
    end
    local function roots()
      local choices = { n.fn.getcwd() }
      local function page(after)
        local args = { "phone-control", "project-roots" }
        if after ~= "" then
          n.list_extend(args, { "--after", after })
        end
        run(args, function(r)
          if not live then
            return
          end
          if
            not r
            or r.v ~= 1
            or r.type ~= "project_roots"
            or type(r.roots) ~= "table"
            or not n.islist(r.roots)
            or #r.roots > 4
          then
            return failed()
          end
          for _, root in ipairs(r.roots) do
            if type(root) ~= "table" or not safe(root.path) or root.path:sub(1, 1) ~= "/" then
              return failed()
            end
            if not n.tbl_contains(choices, root.path) then
              choices[#choices + 1] = root.path
            end
          end
          if r.next_after == "" then
            select_many("Folders", choices, folders)
          elseif hex(r.next_after, 32) and r.next_after > after then
            page(r.next_after)
          else
            failed()
          end
        end)
      end
      wait_for("Loading folders")
      page("")
    end
    choose = function()
      draw({
        title = "Start approval",
        step = 2,
        note = paired(phone),
        choices = {
          "Folders       " .. table.concat(folders, ", "),
          "Agents        " .. table.concat(allowed, ", "),
          "Access        Read content" .. (operate and ", Operate Sessions" or ""),
          "Continue      Review choices",
          "Forget phone",
        },
        footer = "Enter   Edit selected row",
        back = home,
        enter = function(i)
          if i == 1 then
            roots()
          elseif i == 2 then
            select_many("Agents", agents, allowed)
          elseif i == 3 then
            access(0)
          elseif i == 5 then
            end_access(true)
          elseif #allowed > 0 and #folders > 0 then
            review()
          else
            failed("Choose at least one folder and Agent")
          end
        end,
      })
    end
    manage = function()
      wait_for("Checking phone access")
      admin("inspect-grant", {}, function(r, absent)
        if not live then
          return
        end
        if absent then
          return choose()
        end
        if not approved(r) then
          return failed()
        end
        draw({
          title = phone.device_name,
          note = "Confirm the pairing time on this laptop.",
          rows = summary(r.scope),
          choices = { "Turn off Session access", "Forget phone" },
          footer = "Enter   Review selected action",
          back = home,
          enter = function(i)
            end_access(i == 2)
          end,
        })
      end)
    end
    local function pair(status)
      local url = status.network.receiver_url
      if status.network.phone_reachable ~= true or not safe(url) or not url:match("^https://[^/%s]+/?$") then
        return failed()
      end
      wait_for("Pair phone")
      deadline = n.uv.hrtime() / 1e6 + 600000
      run({ "pair" }, function(raw)
        if not live then
          return
        end
        if not raw or raw:gsub("▀", ""):gsub("▄", ""):gsub("█", ""):find("[^ \n]") then
          return failed()
        end
        local qr = n.split(raw:gsub("\n$", ""), "\n", { plain = true })
        local function check()
          if n.uv.hrtime() / 1e6 >= deadline then
            return home()
          end
          draw({
            step = 1,
            title = "Pair phone",
            note = "Tap Scan QR code.  " .. url:sub(9) .. "   " .. remaining(deadline),
            secret = qr,
            footer = "Esc   Close QR code",
            hint = "Pairing grants no Session access. A closed QR may still work until expiry.",
          })
          later(function()
            run({ "status" }, function(r)
              if not live then
                return
              end
              if not devices(r) or r.network.receiver_url ~= url then
                return failed()
              end
              if not n.deep_equal(status.devices, r.devices) then
                return home()
              end
              check()
            end)
          end)
        end
        check()
      end)
    end
    home = function()
      stop()
      wait_for("Phones")
      run({ "status" }, function(r)
        if not live then
          return
        end
        if not devices(r) then
          return failed()
        end
        local choices = { "Pair phone" }
        for _, dev in ipairs(r.devices) do
          choices[#choices + 1] = paired(dev)
        end
        draw({
          title = "Phones",
          note = "Choose a paired phone or add one.",
          choices = choices,
          enter = function(i)
            if i == 1 then
              return pair(r)
            end
            phone = r.devices[i - 1]
            folders, allowed, operate = { n.fn.getcwd() }, n.deepcopy(agents), false
            manage()
          end,
        })
      end)
    end
    home()
  end
  n.api.nvim_create_user_command(
    "LouiselmPhone",
    open,
    { desc = "Pair a phone and review Session access", force = true }
  )
  return function()
    if retire then
      retire()
    end
  end
end
return M
