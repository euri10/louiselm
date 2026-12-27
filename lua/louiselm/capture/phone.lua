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

---Show every item in full. A summary that hides part of a scope cannot be approved.
---@param label string
---@param items string[]
---@param width integer Available display columns.
---@param separate? boolean One item per line, for paths that may contain commas.
---@return string[]
local function wrapped(label, items, width, separate)
  local lines, line = {}, ""
  local room = width - 14
  local function flush()
    if line ~= "" then
      lines[#lines + 1] = (#lines == 0 and n.fn.printf("%-14s", label) or string.rep(" ", 14)) .. line
      line = ""
    end
  end
  for i, item in ipairs(items) do
    local text = item .. (not separate and i < #items and "," or "")
    if line ~= "" and (separate or n.fn.strdisplaywidth(line .. " " .. text) > room) then
      flush()
    end
    line = line == "" and text or line .. " " .. text
    while n.fn.strdisplaywidth(line) > room do
      local count = n.fn.strchars(line)
      while n.fn.strdisplaywidth(n.fn.strcharpart(line, 0, count)) > room do
        count = count - 1
      end
      local rest = "↳ " .. n.fn.strcharpart(line, count)
      line = n.fn.strcharpart(line, 0, count)
      flush()
      line = rest
    end
  end
  flush()
  return lines
end

local function remaining(deadline)
  local left = math.max(0, math.ceil((deadline - n.uv.hrtime() / 1e6) / 1000))
  return string.format("%d:%02d left", math.floor(left / 60), left % 60)
end

---Register local phone setup. Each invocation owns its view, timer and command callbacks.
---@param command? string[] Configured local capture executable and fixed arguments.
---@param agents string[] Names of configured Agents.
---@param actions? boolean Whether this editor allows phone actions.
---@return fun() dispose Close the current view before replacing this configuration.
function M.register(command, agents, actions)
  local action_hint = not actions and "For actions, add to setup()   phone_control = { enabled = true }," or nil
  local back_hint = action_hint and "`Esc` Back  " .. action_hint or nil
  local service = command or { "louiselm-capture" }
  table.sort(agents)
  local retire
  local function open(project)
    if retire then
      retire()
    end
    if n.o.lines < 20 or n.o.columns < 62 then
      n.notify("Enlarge Neovim for phone setup.", n.log.levels.WARN)
      return
    end
    local live = true
    local timer, deadline
    local phone, offer, comparison, replacing
    local folders, allowed, operate
    local known, row = {}, 1
    local home, choose, prepare, review, manage, verify, start, compare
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
    if project then
      local function finish(title, note, hint)
        draw({ title = title, note = note, hint = hint, footer = "`Esc`   Close" })
      end
      local function review(choice)
        local width = math.min(88, n.o.columns - 4) - 4
        local rows = wrapped("Project", { project }, width)
        n.list_extend(rows, wrapped("Folder", { choice.folder }, width))
        draw({
          title = choice.offered and "Withdraw this project?" or "Offer this project?",
          note = "For all phones allowed to operate under this folder.",
          rows = rows,
          fit = true,
          hint = "Only New Session changes. Existing Sessions stay.",
          footer = "`Enter`   Confirm     `Esc`   Cancel",
          enter = function()
            wait_for("Updating New Session")
            run({ "phone-control", "project-offer", "--path", project, "--confirm", choice.review }, function(r)
              if not live then
                return
              end
              if
                not r
                or r.v ~= 1
                or r.type ~= "project_offer"
                or r.path ~= project
                or r.confirmed ~= choice.review
                or not n.deep_equal(r.choices, {})
              then
                return finish("Change not confirmed", "Run :LouiselmPhoneProject to check again.")
              end
              finish(
                choice.offered and "Project withdrawn" or "Project offered",
                actions and "Reopen New Session on the phone." or "Phone actions are off in this editor.",
                action_hint
              )
            end)
          end,
        })
      end
      local function invalid()
        finish("Cannot review this project", "Check the folder and update the capture service.")
      end
      if not safe(project) or #project > 512 then
        return invalid()
      end
      wait_for("Checking approved folders")
      run({ "phone-control", "project-offer", "--path", project }, function(r)
        if not live then
          return
        end
        if
          not r
          or r.v ~= 1
          or r.type ~= "project_offer"
          or r.path ~= project
          or r.confirmed ~= ""
          or type(r.choices) ~= "table"
          or not n.islist(r.choices)
        then
          return invalid()
        end
        local labels = {}
        for i, choice in ipairs(r.choices) do
          if
            type(choice) ~= "table"
            or not safe(choice.folder)
            or choice.folder:sub(1, 1) ~= "/"
            or not (choice.folder == "/" or choice.folder == project or n.startswith(project, choice.folder .. "/"))
            or type(choice.offered) ~= "boolean"
            or not hex(choice.review, 64)
          then
            return invalid()
          end
          labels[i] = (choice.offered and "Withdraw from " or "Offer under ") .. choice.folder
        end
        if #labels == 0 then
          finish("No approved folder covers this project", "Use :LouiselmPhone to review Operate Sessions.")
        elseif #labels == 1 then
          review(r.choices[1])
        else
          draw({
            title = "Choose an approved folder",
            choices = labels,
            enter = function(i)
              review(r.choices[i])
            end,
          })
        end
      end)
      return
    end
    local function failed(message)
      stop()
      draw({
        title = message or "Cannot reach the receiver",
        note = "Check the capture service on this laptop.",
        rows = not message and { "No phone status is available." } or nil,
        footer = "`Enter`   Check status",
        enter = home,
      })
    end
    local function unconfirmed()
      stop()
      comparison = nil
      draw({
        title = "Approval not confirmed",
        note = "Check the last approval on this laptop.",
        rows = { paired(phone), "Do not start a second approval." },
        footer = "`Enter`   Check status",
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
        title = "Session access is off",
        step = 2,
        note = "To see Sessions on the phone again, continue with a new approval.",
        rows = { paired(phone), "Pairing             Kept", "New approval        Not started" },
        footer = "`Enter`   Continue to a new approval",
        enter = prepare,
        back = home,
      })
    end
    local function suggest(scope)
      folders = n.deepcopy(scope.projects)
      allowed = n.tbl_filter(function(name)
        return n.tbl_contains(agents, name)
      end, scope.agents)
      operate = n.tbl_contains(scope.groups, "operate_sessions")
    end
    local function end_access(forget, previous)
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
        footer = "Type `" .. action .. "` and press `Enter`.",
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
                draw({
                  title = "Phone forgotten",
                  note = "You will need a new QR code to pair again.",
                  footer = "`Enter`   Back to phones",
                  enter = home,
                })
              end)
            else
              admin("inspect-grant", {}, function(_, absent)
                if absent then
                  if previous then
                    suggest(previous)
                  end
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
      local width = math.min(88, n.o.columns - 4) - 4
      local rows = wrapped("Phone", { paired(phone) }, width, true)
      n.list_extend(rows, wrapped("Folders", scope.projects, width, true))
      n.list_extend(rows, wrapped("Agents", scope.agents, width))
      local permissions = { "Read content" }
      if n.tbl_contains(scope.groups, "operate_sessions") then
        permissions[2] = "Operate Sessions"
      end
      return n.list_extend(rows, wrapped("Permissions", permissions, width))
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
          -- A lost reply can leave an identical old scope and keys in place.
          or (replacing and (r.grant_id == replacing.grant_id or r.grant_revision <= replacing.grant_revision))
          or r.enrolled_key ~= comparison.enrolled_key
          or r.read_key ~= comparison.read_key
          or not n.deep_equal(r.scope, scope())
        then
          return unconfirmed()
        end
        comparison = nil
        draw({
          step = 4,
          title = "Ready",
          note = not operate and "Read only. To act, also approve Operate Sessions."
            or not actions and "Read only. Phone actions are off in this editor."
            or "Open Sessions on the phone.",
          rows = summary(r.scope),
          footer = "`Enter`   Done",
          hint = action_hint,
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
          draw({
            step = 3,
            title = "Approval refused",
            note = replacing and "The previous approval is still in place." or "The phone can still upload notes.",
            rows = { paired(phone), "Check that you chose the right phone." },
            footer = "`Enter`   Back to phones",
            enter = home,
          })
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
        -- A folder keeps its known identity. A fresh one would hide its registered projects.
        for _, path in ipairs(folders) do
          n.list_extend(args, { "--project", path, "--project-root-id", known[path] })
        end
        for _, list in ipairs({ { "--agent", allowed }, { "--group", scope().groups } }) do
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
        rows = { paired(phone) },
        footer = "`s`   Start again",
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
          return unconfirmed()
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
            fit = true,
            secret = { "  " .. r.matching_code:sub(1, 4) .. " " .. r.matching_code:sub(5) .. "  " },
            rows = summary(scope()),
            typing = true,
            footer = "If the codes match, type `approve` and press `Enter`.",
            hint = "Type `refuse` to decline.   `Esc`   Cancel",
            enter = decide,
          })
        elseif not comparison and r.enrolled_key == "" and r.read_key == "" and r.matching_code == n.NIL then
          draw({
            title = "Start approval",
            step = 2,
            note = "On the phone, tap Continue.",
            rows = { paired(phone), remaining(deadline), "Waiting for both public keys…" },
            footer = "`Esc`   Cancel approval",
            hint = "Compare the codes when both keys arrive.",
          })
        else
          cancel(false)
          return unconfirmed()
        end
        later(compare)
      end)
    end
    -- Recording a folder's identity grants nothing. Do it before the two minutes begin.
    local function identify(i)
      local path = folders[i]
      if not path then
        return start(true)
      elseif known[path] then
        return identify(i + 1)
      end
      run({ "phone-control", "register-root", "--path", path }, function(r)
        if not live then
          return
        end
        if not r or r.v ~= 1 or r.type ~= "root_registered" or not hex(r.root_id, 32) then
          return failed("Folder not available: " .. path)
        end
        known[path] = r.root_id
        identify(i + 1)
      end)
    end
    start = function(identified)
      wait_for("Starting approval")
      if identified ~= true then
        return identify(1)
      end
      deadline = n.uv.hrtime() / 1e6 + 120000
      admin("start", {}, function(r)
        if
          not matches(r, "enrollment_started", 2)
          or not hex(r.enrollment_id, 32)
          or type(r.expires_at_ms) ~= "number"
        then
          return unconfirmed()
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
      draw({
        title = "Start approval",
        step = 2,
        fit = true,
        note = "Check the folders, Agents and permissions before you start.",
        rows = rows,
        footer = "`s`   Start approval now   ·   You have 2 minutes.",
        hint = "`Esc`   Edit choices",
        back = choose,
        start = start,
      })
    end
    -- Return to the choices on the next row, so Enter leads to the review.
    local function done()
      row = row + 1
      choose()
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
          footer = "`Space`   Toggle selection     `Enter`   Done",
          hint = "`Esc`   Back",
          back = choose,
          enter = done,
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
        hint = back_hint,
        choices = { "[x] Read content", (operate and "[x]" or "[ ]") .. " Operate Sessions" },
        footer = "`Space`   Toggle selection     `Enter`   Done",
        back = choose,
        enter = done,
        toggle = access,
      })
    end
    local function load_roots(callback)
      local paths = {}
      known = {}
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
            if type(root) ~= "table" or not safe(root.path) or root.path:sub(1, 1) ~= "/" or not hex(root.id, 32) then
              return failed()
            end
            if not known[root.path] then
              known[root.path] = root.id
              paths[#paths + 1] = root.path
            end
          end
          if r.next_after == "" then
            table.sort(paths)
            callback(paths)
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
    local function current_folder()
      return n.uv.fs_realpath(n.fn.getcwd()) or n.fn.getcwd()
    end
    local function roots()
      load_roots(function(paths)
        local here = current_folder()
        if not known[here] then
          table.insert(paths, 1, here)
        end
        for _, path in ipairs(folders) do
          if not n.tbl_contains(paths, path) then
            paths[#paths + 1] = path
          end
        end
        select_many("Folders", paths, folders)
      end)
    end
    prepare = function()
      row = 1
      load_roots(function(paths)
        if not folders then
          -- Suggest folders approved before that contain the current one. The review shows them.
          local here = current_folder()
          folders = n.tbl_filter(function(path)
            return n.startswith(here .. "/", (path:gsub("/+$", "")) .. "/")
          end, paths)
          if #folders == 0 then
            folders = { here }
          end
        end
        choose()
      end)
    end
    local function brief(label, items)
      local text = label .. table.concat(items, ", ")
      if n.fn.strdisplaywidth(text) > math.min(88, n.o.columns - 4) - 6 then
        return label .. #items .. " selected"
      end
      return text
    end
    choose = function()
      draw({
        title = "Choose access",
        index = row,
        step = 2,
        note = paired(phone),
        choices = {
          brief("Folders       ", folders),
          brief("Agents        ", allowed),
          "Access        Read content" .. (operate and ", Operate Sessions" or ""),
          "Continue      Review choices",
          "Forget phone",
        },
        footer = "`Enter`   Open selected row     Then choose Continue",
        hint = back_hint,
        back = home,
        enter = function(i)
          row = i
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
            draw({
              title = "Choose at least one folder and Agent",
              step = 2,
              footer = "`Enter`   Back to your choices",
              enter = choose,
              back = choose,
            })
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
          return prepare()
        end
        if not approved(r) then
          return failed()
        end
        draw({
          title = phone.device_name,
          note = "Confirm the pairing time on this laptop.",
          rows = summary(r.scope),
          choices = { "Set up access again", "Turn off Session access", "Forget phone" },
          footer = "`Enter`   Review selected action",
          hint = back_hint,
          back = home,
          enter = function(i)
            if i == 1 then
              replacing = r
              suggest(r.scope)
              prepare()
            else
              end_access(i == 3, r.scope)
            end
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
            footer = "`Esc`   Close QR code",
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
            replacing = nil
            phone = r.devices[i - 1]
            folders, allowed, operate = nil, n.deepcopy(agents), false
            manage()
          end,
        })
      end)
    end
    home()
  end
  n.api.nvim_create_user_command("LouiselmPhone", function()
    open()
  end, { desc = "Pair a phone and review Session access", force = true })
  n.api.nvim_create_user_command("LouiselmPhoneProject", function()
    open(n.uv.fs_realpath(n.fn.getcwd()) or n.fn.getcwd())
  end, { desc = "Offer or withdraw the current folder for New Session on the phone", force = true })
  return function()
    if retire then
      retire()
    end
  end
end
return M
