-- Runtime controller: service notifications, event routing, active runs,
-- pin persistence and the choice-form queue.

local api = vim.api

local agents = require("companion.opencode.agents")
local config = require("companion.config")
local errors = require("companion.errors")
local events = require("companion.opencode.events")
local float = require("companion.ui.float")
local forms = require("companion.opencode.forms")
local form_ui = require("companion.ui.form")
local messages = require("companion.opencode.messages")
local notify = require("companion.ui.notify")
local pinboard = require("companion.ui.pinboard")
local pins = require("companion.opencode.pins")
local pins_file = require("companion.pins_file")
local root_mod = require("companion.root")
local service = require("companion.opencode.service")
local sessions = require("companion.opencode.sessions")
local spinner = require("companion.ui.spinner")
local util = require("companion.util")

local M = {}

local runs = {}
local last_failed = nil
local connected_once = false
local wired = false
local missing_notified = false
local mismatch_warned = {}
local form_queue = {}
local active_form = nil -- { form, session_id }

local finish_success
local finish_failure
local finish_interrupted
local resync_after_reconnect
local open_next_form

-- ------------------------------------------------------------ service + errors

function M.report_error(err)
  if err == nil then
    return
  end
  if errors.is(err, "missing_binary") then
    if missing_notified then
      return
    end
    missing_notified = true
  end
  notify.error(errors.message(err))
end

-- Resolve the service, warn once on a version mismatch, report errors centrally,
-- then call cb(svc). on_error(err) runs after central reporting when provided.
function M.with_service(cb, on_error)
  service.ensure(function(err, svc)
    if err then
      M.report_error(err)
      if on_error then
        on_error(err)
      end
      return
    end
    if svc.cli_version and svc.cli_version ~= svc.version then
      local key = svc.cli_version .. "|" .. svc.version
      if not mismatch_warned[key] then
        mismatch_warned[key] = true
        notify.warn(string.format(
          "OpenCode service %s differs from CLI %s; using the running service.",
          svc.version,
          svc.cli_version
        ))
      end
    end
    cb(svc)
  end)
end

local function ensure_events(svc)
  events.ensure(svc, {
    refresh = function(cb)
      service.ensure(cb)
    end,
  })
end

-- ------------------------------------------------------------ pins

local function persist_active_pins(svc, active, cb)
  pins.write(svc, active.id, function()
    return active.pins
  end, function(err, merged)
    if not err and merged and active.session then
      active.session.metadata = merged
    end
    if cb then
      cb(err)
    end
  end)
end

function M.add_pin(svc, opts, focus)
  local active = sessions.current()
  if not active then
    return nil, false
  end
  for i, existing in ipairs(active.pins) do
    if existing.messageID == opts.messageID then
      existing.question = opts.question or existing.question
      if opts.answer then
        existing.answer = opts.answer
        existing.loaded = true
      end
      active.pin_index = i
      pinboard.show(focus ~= false)
      return existing, true
    end
  end
  local pin = {
    pinID = pins.next_id(active.pins),
    messageID = opts.messageID,
    question = opts.question or "",
    saved = false,
    addedAt = os.time(),
    answer = opts.answer,
    loaded = opts.answer ~= nil,
  }
  active.pins[#active.pins + 1] = pin
  active.pin_index = #active.pins
  pinboard.show(focus ~= false)
  local function persist(svc)
    persist_active_pins(svc, active, function(err)
      if err then
        notify.warn("Pin metadata not updated: " .. errors.message(err))
      end
    end)
  end
  if svc then
    persist(svc)
  else
    M.with_service(persist)
  end
  return pin, false
end

function M.load_pin_answer(pin, cb)
  if pin.answer then
    cb(nil, pin.answer)
    return
  end
  local active = sessions.current()
  if not active or not active.id then
    cb(errors.new("no_session", "No active session"))
    return
  end
  M.with_service(function(svc)
    pins.answer(svc, active.id, pin, cb)
  end, function(err)
    cb(err)
  end)
end

local function remove_pin_from_active(pin)
  local active = sessions.current()
  if not active then
    return nil
  end
  for i, p in ipairs(active.pins) do
    if p == pin then
      table.remove(active.pins, i)
      break
    end
  end
  local remaining = #active.pins
  if remaining == 0 then
    active.pin_index = 1
  else
    active.pin_index = math.max(1, math.min(active.pin_index or 1, remaining))
  end
  return active
end

function M.unpin_pin(pin)
  local active = remove_pin_from_active(pin)
  if not active then
    return 0
  end
  local remaining = #active.pins
  M.with_service(function(svc)
    persist_active_pins(svc, active, function(err)
      if err then
        notify.warn("Pin metadata not updated.")
      end
    end)
  end)
  return remaining
end

function M.drop_pin(pin)
  local active = remove_pin_from_active(pin)
  if not active then
    return
  end
  M.with_service(function(svc)
    persist_active_pins(svc, active, function(err)
      if err then
        notify.warn("Pin metadata not updated.")
      end
    end)
  end)
end

function M.save_entry(root, question, answer)
  local ok, err, path = pins_file.append(root, question, answer)
  if not ok then
    notify.error("Could not write PINS.md: " .. errors.message(err))
    return false
  end
  local reloaded = float.reload_if_loaded(path)
  if reloaded then
    notify.info("Saved to PINS.md")
  else
    notify.warn("Saved to PINS.md. The open buffer has unsaved edits, so it was not reloaded.")
  end
  return true
end

function M.save_pin(pin)
  local active = sessions.current()
  if not active or not pin then
    return
  end
  if pin.saved and util.file_readable(pins_file.path(active.root)) then
    notify.info("Already saved to PINS.md")
    return
  end
  local function write(answer)
    if not M.save_entry(active.root, pin.question, answer) then
      return
    end
    pin.saved = true
    pinboard.refresh()
    M.with_service(function(svc)
      persist_active_pins(svc, active, function(err)
        if err then
          notify.warn("Saved to PINS.md, but the pin metadata was not updated.")
        end
      end)
    end)
  end
  if pin.answer ~= nil then
    write(pin.answer)
    return
  end
  M.load_pin_answer(pin, function(err, answer)
    if err then
      return
    end
    write(answer)
  end)
end

function M.toggle_pinboard()
  local win = pinboard.window()
  if win then
    if api.nvim_get_current_win() == win then
      pinboard.leave()
    else
      pinboard.focus()
    end
    return
  end
  local active = sessions.current()
  if active and #active.pins > 0 then
    pinboard.show(true)
    return
  end
  local main = float.get_main_win()
  local root = main and root_mod.for_buf(api.nvim_win_get_buf(main)) or root_mod.detect()
  M.with_service(function(svc)
    sessions.load_existing(svc, root, function(err, loaded)
      if err then
        M.report_error(err)
        return
      end
      if loaded and #(loaded.pins or {}) > 0 then
        pinboard.show(true)
      else
        notify.info("Nothing pinned yet. Answers auto-pin to the board.")
      end
    end)
  end)
end

-- ------------------------------------------------------------ choice forms

local function matches_active_form(form_id)
  return active_form and active_form.form.id == form_id
end

open_next_form = function()
  if active_form or #form_queue == 0 then
    return
  end
  local item = table.remove(form_queue, 1)
  active_form = item
  form_ui.open(item.form, {
    on_reply = function(form, answers, done)
      M.reply_form(form, answers, done)
    end,
    on_interrupt = function(form)
      M.interrupt_form(form)
    end,
  })
end

local function enqueue_form(form)
  if matches_active_form(form.id) then
    return
  end
  for _, item in ipairs(form_queue) do
    if item.form.id == form.id then
      return
    end
  end
  form_queue[#form_queue + 1] = { form = form, session_id = form.sessionID }
  open_next_form()
end

function M.reply_form(form, answers, done)
  M.with_service(function(svc)
    forms.reply(svc, form.sessionID, form.id, answers, function(err)
      if err then
        notify.error("Could not send the answer: " .. errors.message(err))
        done(err)
        return
      end
      if matches_active_form(form.id) then
        form_ui.close()
        active_form = nil
        open_next_form()
      end
      done(nil)
    end)
  end, function(err)
    done(err)
  end)
end

function M.interrupt_form(form)
  if matches_active_form(form.id) then
    form_ui.close()
    active_form = nil
  end
  form_queue = {}
  local sid = form.sessionID
  if runs[sid] then
    finish_interrupted(runs[sid])
  end
  local function send_interrupt(svc)
    forms.cancel(svc, sid, form.id, "Interrupted by user", function(err)
      forms.interrupt(svc, sid, function(ierr)
        if err then
          M.report_error(err)
        end
        if ierr then
          M.report_error(ierr)
        end
      end)
    end)
  end
  local cached = service.current()
  if cached then
    send_interrupt(cached)
  else
    M.with_service(send_interrupt)
  end
end

function M.sync_pending_forms(svc, sid)
  if not svc or not sid then
    return
  end
  forms.list(svc, sid, function(err, pending)
    if err then
      return
    end
    local active = sessions.current()
    if not active or active.id ~= sid then
      return
    end
    local seen = {}
    for _, form in ipairs(pending or {}) do
      seen[form.id] = true
      if not matches_active_form(form.id) then
        local queued = false
        for _, item in ipairs(form_queue) do
          if item.form.id == form.id then
            queued = true
            break
          end
        end
        if not queued then
          form_queue[#form_queue + 1] = { form = form, session_id = sid }
        end
      end
    end
    local function prune_queue()
      for i = #form_queue, 1, -1 do
        if not seen[form_queue[i].form.id] then
          table.remove(form_queue, i)
        end
      end
    end
    if active_form and active_form.form.sessionID ~= sid then
      form_ui.close()
      active_form = nil
      prune_queue()
    elseif active_form and not seen[active_form.form.id] then
      local open_id = active_form.form.id
      forms.get(svc, sid, open_id, function(gerr, detail)
        local still_pending = not gerr and detail and detail.state and detail.state.status == "pending"
        if matches_active_form(open_id) and not still_pending then
          form_ui.close()
          active_form = nil
        end
        prune_queue()
        open_next_form()
      end)
      return
    else
      prune_queue()
    end
    open_next_form()
  end)
end

function M.session_changed(kind, svc)
  if active_form or #form_queue > 0 then
    form_ui.close()
    active_form = nil
    form_queue = {}
  end
  if kind == "new" then
    pinboard.close()
    return
  end
  pinboard.refresh()
  local active = sessions.current()
  local s = svc or service.current()
  if s and active then
    M.sync_pending_forms(s, active.id)
  end
end

-- ------------------------------------------------------------ runs

finish_success = function(run, svc_param, messages_list)
  local sid = run.session_id
  if runs[sid] ~= run then
    return
  end
  runs[sid] = nil
  run.stop()
  local svc = svc_param or run.service
  local function done(list)
    local final = messages.final_answer(list)
    local current = sessions.current()
    if final and final.answer ~= "" then
      messages.cache_answer(sid, final.messageID, final.answer)
      if current and current.id == sid then
        M.add_pin(svc, {
          messageID = final.messageID,
          question = run.question,
          answer = final.answer,
        }, true)
      else
        pins.append(svc, sid, {
          messageID = final.messageID,
          question = run.question,
          answer = final.answer,
        }, function(err)
          if err then
            notify.warn("Could not save a pin to the old session: " .. errors.message(err))
          end
        end)
      end
    elseif current and current.id == sid then
      notify.info("Done. Nothing to pin.")
    end
  end
  if messages_list then
    done(messages_list)
  else
    messages.list(svc, sid, function(err, list)
      if err then
        notify.error("Could not load the answer: " .. errors.message(err))
        return
      end
      done(list)
    end)
  end
end

finish_failure = function(run, err)
  local sid = run.session_id
  if runs[sid] ~= run then
    return
  end
  runs[sid] = nil
  run.stop()
  last_failed = {
    text = run.question,
    question_mode = run.question_mode,
    ctx = run.ctx,
    skills = run.skills,
  }
  local message = "OpenCode run failed"
  local detail = nil
  if type(err) == "table" then
    detail = err.message or err.type
  elseif err then
    detail = tostring(err)
  end
  if detail and detail ~= "" then
    message = message .. ": " .. tostring(detail)
  end
  notify.error(message)
end

finish_interrupted = function(run)
  local sid = run.session_id
  if runs[sid] ~= run then
    return
  end
  runs[sid] = nil
  run.stop()
end

local function reconcile_run(svc, session_id)
  local run = runs[session_id]
  if not run then
    return
  end
  messages.list(svc, session_id, function(err, list)
    if err or runs[session_id] ~= run then
      return
    end
    local start = 0
    if run.user_message_id then
      for i = #list, 1, -1 do
        if list[i].id == run.user_message_id then
          start = i
          break
        end
      end
    end
    local idle = nil
    for i = start + 1, #list do
      if list[i].type == "idle" then
        idle = list[i]
      end
    end
    if not idle then
      return
    end
    if idle.outcome == "succeeded" then
      finish_success(run, svc, list)
    elseif idle.outcome == "failed" then
      finish_failure(run, idle.error)
    else
      finish_interrupted(run)
    end
  end)
end

function M.submit(text, question_mode, ctx, opts)
  opts = opts or {}
  local stop = spinner.start()
  M.with_service(function(svc)
    ensure_events(svc)
    sessions.ensure_session(svc, ctx.root, function(serr, active)
      if serr then
        stop()
        notify.error(errors.message(serr))
        return
      end
      if runs[active.id] then
        stop()
        notify.warn("OpenCode is still working on the last request in this session.")
        return
      end
      local cfg = config.get()
      local agent = question_mode and cfg.agents.question or cfg.agents.action
      local function do_prompt()
        local body = { text = text }
        if ctx.file then
          body.files = { { uri = ctx.file } }
        end
        if opts.skills and #opts.skills > 0 then
          local skills = {}
          for _, id in ipairs(opts.skills) do
            skills[#skills + 1] = { id = id }
          end
          body.skills = skills
        end
        local run = {
          service = svc,
          session_id = active.id,
          root = ctx.root,
          question = text,
          question_mode = question_mode,
          skills = opts.skills or {},
          ctx = ctx,
          stop = stop,
        }
        runs[active.id] = run
        sessions.prompt(svc, active.id, body, function(perr, admitted)
          if perr then
            if runs[active.id] == run then
              runs[active.id] = nil
            end
            stop()
            last_failed = {
              text = text,
              question_mode = question_mode,
              ctx = ctx,
              skills = opts.skills or {},
            }
            notify.error("Prompt failed: " .. errors.message(perr))
            return
          end
          if admitted and admitted.id then
            run.user_message_id = admitted.id
          end
        end)
      end
      if active.session and active.session.agent == agent then
        do_prompt()
      else
        sessions.set_agent(svc, active.id, agent, function(aerr)
          if aerr then
            stop()
            notify.error("Could not switch agent: " .. errors.message(aerr))
            return
          end
          do_prompt()
        end)
      end
    end)
  end, function()
    stop()
  end)
end

function M.is_running(session_id)
  if session_id then
    return runs[session_id] ~= nil
  end
  return next(runs) ~= nil
end

function M.last_failed()
  return last_failed
end

-- ------------------------------------------------------------ events

local function on_form_event(ev)
  local data = ev.data or {}
  if ev.type == "form.created" and data.form then
    local active = sessions.current()
    if active and data.form.sessionID == active.id then
      enqueue_form(data.form)
    end
  elseif ev.type == "form.replied" or ev.type == "form.cancelled" then
    local id = data.id
    if id then
      if matches_active_form(id) then
        form_ui.close()
        active_form = nil
      end
      for i = #form_queue, 1, -1 do
        if form_queue[i].form.id == id then
          table.remove(form_queue, i)
        end
      end
      open_next_form()
    end
  elseif ev.type == "session.execution.interrupted" or ev.type == "session.execution.failed" then
    local sid = data.sessionID
    if active_form and active_form.form.sessionID == sid then
      form_ui.close()
      active_form = nil
    end
    for i = #form_queue, 1, -1 do
      if form_queue[i].session_id == sid then
        table.remove(form_queue, i)
      end
    end
  end
end

resync_after_reconnect = function(svc)
  sessions.resync(svc, function(err, active)
    if err then
      if errors.status(err) == 404 then
        local current = sessions.current()
        if current and runs[current.id] then
          finish_interrupted(runs[current.id])
        end
        pinboard.refresh()
      end
      return
    end
    if active == nil then
      local current = sessions.current()
      if current and runs[current.id] then
        finish_interrupted(runs[current.id])
      end
      pinboard.refresh()
      return
    end
    pinboard.refresh()
    reconcile_run(svc, active.id)
    M.sync_pending_forms(svc, active.id)
  end)
end

local function handle_event(ev)
  if ev.type == "server.connected" then
    if not connected_once then
      connected_once = true
      return
    end
    local svc = service.current()
    if svc then
      resync_after_reconnect(svc)
    end
    return
  end
  local data = ev.data or {}
  local sid = data.sessionID
  if ev.type == "form.created" and data.form and data.form.sessionID then
    sid = data.form.sessionID
  elseif ev.type == "form.replied" or ev.type == "form.cancelled" then
    sid = data.sessionID or sid
  end
  if sid and runs[sid] then
    if ev.type == "session.execution.succeeded" then
      finish_success(runs[sid])
    elseif ev.type == "session.execution.failed" then
      finish_failure(runs[sid], data.error)
    elseif ev.type == "session.execution.interrupted" then
      finish_interrupted(runs[sid])
    end
  end
  on_form_event(ev)
  if ev.type == "skill.updated" or ev.type == "agent.updated" then
    agents.invalidate()
  end
end

function M.setup()
  if wired then
    return
  end
  wired = true
  pinboard.configure({
    load_answer = function(pin, cb)
      M.load_pin_answer(pin, cb)
    end,
    save = function(pin)
      M.save_pin(pin)
    end,
    unpin = function(pin)
      return M.unpin_pin(pin)
    end,
    drop = function(pin)
      M.drop_pin(pin)
    end,
  })
  events.subscribe(handle_event)
end

return M
