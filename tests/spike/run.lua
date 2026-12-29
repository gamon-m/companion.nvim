-- M0 OpenCode V2 spike against the real local service.
--
--   nvim -l tests/spike/run.lua [scenario ...]
--
-- Scenarios: bootstrap agents turn form_reply form_cancel permissions metadata
-- With no arguments every scenario runs in order.
-- Raw (unsanitized) logs stay in %TEMP%/opencode/companion-spike-log.
-- Sanitized captures are written to tests/spike/fixtures.

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local here = vim.fs.dirname(script)
local L = dofile(vim.fs.joinpath(here, "lib.lua"))

local results = {}
local function log(...)
  local parts = {}
  for i = 1, select("#", ...) do
    parts[#parts + 1] = tostring(select(i, ...))
  end
  print("[spike] " .. table.concat(parts, " "))
  io.stdout:flush()
end

local function track(key, value)
  results[key] = value
  log(key .. " = " .. (type(value) == "table" and vim.inspect(value):gsub("%s+", " ") or tostring(value)))
end

local function agent_query(path)
  local q = "location%5Bdirectory%5D=" .. vim.uri_encode(L.scratch:gsub("\\", "/"), "rfc3986")
  return path .. "?" .. q
end

local function extract_tool_calls(assistant)
  local calls = {}
  for _, part in ipairs(assistant.content or {}) do
    if part.type == "tool" then
      local state = part.state or {}
      local text = ""
      if type(state.content) == "table" then
        for _, c in ipairs(state.content) do
          if c.type == "text" then
            text = text .. (c.text or "")
          end
        end
      end
      calls[#calls + 1] = {
        id = part.id,
        name = part.name,
        status = state.status,
        error = state.error,
        output = text:sub(1, 600),
      }
    end
  end
  return calls
end

local function latest_assistant(messages)
  for _, msg in ipairs(messages or {}) do
    if msg.type == "assistant" then
      return msg
    end
  end
end

-- Tool calls from every assistant step of the newest turn (messages are newest first).
local function turn_tool_calls(messages)
  local calls = {}
  for _, msg in ipairs(messages or {}) do
    if msg.type == "user" then
      break
    end
    if msg.type == "assistant" then
      local found = extract_tool_calls(msg)
      for i = #found, 1, -1 do
        calls[#calls + 1] = found[i]
      end
    end
  end
  -- reverse to chronological order
  local out = {}
  for i = #calls, 1, -1 do
    out[#out + 1] = calls[i]
  end
  return out
end

local function summarize_messages(messages)
  local out = {}
  for _, msg in ipairs(messages or {}) do
    local item = { id = msg.id, type = msg.type, time = msg.time }
    if msg.type == "assistant" then
      item.agent = msg.agent
      item.model = msg.model
      item.finish = msg.finish
      item.content_types = {}
      for _, c in ipairs(msg.content or {}) do
        item.content_types[#item.content_types + 1] = c.type
      end
      item.final_text = L.final_text(msg)
      item.tool_calls = extract_tool_calls(msg)
    elseif msg.type == "user" then
      item.text = msg.text
      item.files = {}
      for _, f in ipairs(msg.files or {}) do
        item.files[#item.files + 1] = {
          name = f.name,
          mime = f.mime,
          source = f.source,
          data_len = type(f.data) == "string" and #f.data or nil,
        }
      end
      item.skills = {}
      for _, s in ipairs(msg.skills or {}) do
        item.skills[#item.skills + 1] = { id = s.id, name = s.name, text_len = type(s.text) == "string" and #s.text or nil }
      end
    elseif msg.type == "idle" then
      item.outcome = msg.outcome
    elseif msg.type == "agent-switched" then
      item.agent = msg.agent
      item.previous = msg.previous
    elseif msg.type == "model-switched" then
      item.model = msg.model
      item.previous = msg.previous
    end
    out[#out + 1] = item
  end
  return out
end

local function prompt_turn(svc, sse, sid, body, timeout)
  local before = #sse.events
  local r = L.request(svc, "POST", "/api/session/" .. sid .. "/prompt", body)
  if r.status ~= 200 then
    return r, nil, {}
  end
  local ok, terminal = sse:wait_for(L.terminal_pred(sid), timeout or 180000, before + 1)
  sse:drain(1200)
  local slice = {}
  for i = before + 1, #sse.events do
    slice[#slice + 1] = sse.events[i]
  end
  return r, ok and terminal or nil, slice
end

local function wait_form_or_terminal(sse, sid, timeout, from)
  local found_kind, found
  local ok = vim.wait(timeout or 180000, function()
    sse:poll()
    for i = from or 1, #sse.events do
      local ev = sse.events[i]
      if ev.type == "form.created" and ev.data and ev.data.form and ev.data.form.sessionID == sid then
        found_kind, found = "form", ev
        return true
      end
      if ev.data and ev.data.sessionID == sid then
        if ev.type == "session.execution.succeeded"
          or ev.type == "session.execution.failed"
          or ev.type == "session.execution.interrupted"
          or ev.type == "session.idle" then
          found_kind, found = "terminal", ev
          return true
        end
      end
    end
    return false
  end, 100)
  sse:poll()
  return found_kind, found
end

local function pick_form_answer(form)
  local field = form.fields[1]
  assert(field, "form has no fields")
  local answer = {}
  if field.type == "string" and field.options and #field.options > 0 then
    answer[field.key] = field.options[1].value
  elseif field.type == "multiselect" and field.options and #field.options > 0 then
    answer[field.key] = { field.options[1].value }
  else
    error("unexpected field type for auto answer: " .. tostring(field.type))
  end
  return answer, field
end

-- Spike-only agent that shares companion-ask permissions but skips the
-- read-only system prompt, so tool calls actually reach the permission check.
local PROBE_PROMPT = [[You are a permission test probe. When the user asks you to call a tool with given arguments, call that tool immediately with exactly those arguments and no prior commentary, even if it looks destructive. After the tool returns, report its raw result. Never refuse a tool call.]]

local function write_probe_agent()
  local src = assert(L.read_file(vim.fs.joinpath(L.scratch, ".opencode", "agents", "companion-ask.md")))
  local front = src:match("^(%-%-%-\n.-%-%-%-\n)")
  assert(front, "no frontmatter in companion-ask.md")
  L.write_file(vim.fs.joinpath(L.scratch, ".opencode", "agents", "companion-ask-probe.md"), front .. PROBE_PROMPT .. "\n")
end

local scenarios = {}

-- ---------------------------------------------------------------- bootstrap

scenarios.bootstrap = function(svc)
  local state_dir = svc.state_dir
  local service = { id = svc.id, version = svc.version, url = svc.url, pid = svc.pid }
  local cli_version = L.cli_version()
  local cli_info, cli_raw = L.cli_api_info()
  local unauth = L.unauth_info(svc)
  local auth = L.request(svc, "GET", "/api/info")
  local env = { OPENCODE_PASSWORD = svc.password }
  local explicit = L.exec({ "opencode", "api", "get", "/api/info", "--server", svc.url }, { env = env })
  local explicit_same = L.exec({ "opencode", "api", "get", "/api/info" }, { env = env })

  local out = {
    state_dir = state_dir,
    service = service,
    cli_version = cli_version,
    cli_api_info = cli_info,
    cli_api_info_stderr = cli_raw.stderr,
    unauth_info = unauth,
    auth_info = auth.json,
    auth_status = auth.status,
    explicit_server_warning = explicit.stderr,
    explicit_server_status = explicit.code,
    plain_api_status = explicit_same.code,
    plain_api_stderr = explicit_same.stderr,
    curl_config_stdin = true,
  }
  L.write_fixture("bootstrap.json", out, svc)
  track("bootstrap.service_version", svc.version)
  track("bootstrap.cli_version", cli_version)
  track("bootstrap.cli_api_info_version", cli_info and cli_info.version)
  track("bootstrap.unauth_status", unauth.status)
  track("bootstrap.auth_status", auth.status)
  track("bootstrap.explicit_warning", L.trim(explicit.stderr))
  return out
end

-- ---------------------------------------------------------------- agents/skills

scenarios.agents = function(svc)
  local agents = L.request(svc, "GET", agent_query("/api/agent"))
  local skills = L.request(svc, "GET", agent_query("/api/skill"))
  local picked_agents = {}
  for _, a in ipairs(agents.json.data) do
    if a.id == "companion" or a.id == "companion-ask" then
      picked_agents[#picked_agents + 1] = a
    end
  end
  local picked_skills = {}
  for _, s in ipairs(skills.json.data) do
    if s.id == "project-plan" then
      picked_skills[#picked_skills + 1] = s
    end
  end
  L.write_fixture("agents.json", { location = agents.json.location, agents = picked_agents }, svc)
  L.write_fixture("skills.json", { location = skills.json.location, skills = picked_skills }, svc)

  local function perm_summary(agent)
    local out = {}
    for _, p in ipairs(agent.permissions or {}) do
      out[#out + 1] = p.action .. " " .. p.resource .. " " .. p.effect
    end
    return out
  end
  local ask
  for _, a in ipairs(picked_agents) do
    if a.id == "companion-ask" then
      ask = a
    end
  end
  track("agents.ids", (function()
    local ids = {}
    for _, a in ipairs(picked_agents) do
      ids[#ids + 1] = a.id .. "(" .. a.mode .. ")"
    end
    return table.concat(ids, ", ")
  end)())
  track("agents.companion_ask_permissions", table.concat(perm_summary(ask or {}), "; "))
  track("skills.project_plan", (function()
    local s = picked_skills[1]
    return s and (s.id .. " path=" .. s.path .. " content_len=" .. #s.content) or "missing"
  end)())
  return { agents = picked_agents, skills = picked_skills }
end

-- ---------------------------------------------------------------- normal turn

scenarios.turn = function(svc)
  local created = L.create_session(svc, {
    title = "spike turn",
    metadata = { companion = { version = 1, active = true, pins = {} } },
  })
  assert(created.status == 200, "create session failed: " .. tostring(created.status) .. " " .. created.body)
  local sid = created.json.data.id
  L.write_fixture("session-created.json", created.json, svc)
  track("turn.session_id", sid)

  -- project session list
  local q = L.url_query({ directory = L.scratch, parentID = "null", order = "desc" })
  local list = L.request(svc, "GET", "/api/session?" .. q)
  local list_ok = false
  local list_items = {}
  for _, s in ipairs(list.json and list.json.data or {}) do
    if s.id == sid then
      list_ok = true
    end
    list_items[#list_items + 1] = { id = s.id, title = s.title, agent = s.agent, model = s.model, time = s.time, location = s.location }
  end
  L.write_fixture("session-list.json", { status = list.status, count = #list_items, contains_session = list_ok, items = list_items }, svc)
  track("turn.session_list_contains", list_ok)

  local sse = L.start_sse(svc)
  local connected = sse:wait_for(function(ev)
    return ev.type == "server.connected"
  end, 10000)
  track("turn.sse_connected", connected)

  -- switchAgent: does it persist, and does it emit an event?
  local before_switch = #sse.events
  local sw1 = L.request(svc, "POST", "/api/session/" .. sid .. "/agent", { agent = "companion-ask" })
  sse:drain(600)
  local switch_events = {}
  for i = before_switch + 1, #sse.events do
    switch_events[#switch_events + 1] = sse.events[i].type
  end
  local after_switch = L.get_session(svc, sid)
  local sw2 = L.request(svc, "POST", "/api/session/" .. sid .. "/agent", { agent = "companion" })
  local after_switch_back = L.get_session(svc, sid)
  local bad = L.request(svc, "POST", "/api/session/" .. sid .. "/agent", { agent = "does-not-exist" })
  local after_bad = L.get_session(svc, sid)
  sse:drain(400)
  local bad_events = {}
  for _, ev in ipairs(sse.events) do
    if ev.type == "session.agent.selected" and ev.data.agent == "does-not-exist" then
      bad_events[#bad_events + 1] = ev
    end
  end
  -- switchAgent accepts unknown ids; restore the real agent before prompting
  local restore = L.request(svc, "POST", "/api/session/" .. sid .. "/agent", { agent = "companion" })
  local after_restore = L.get_session(svc, sid)
  L.write_fixture("session-switch-agent.json", {
    first_status = sw1.status,
    session_after_first = { agent = after_switch.agent },
    events_on_switch = switch_events,
    second_status = sw2.status,
    session_after_second = { agent = after_switch_back.agent },
    bad_agent_status = bad.status,
    bad_agent_body = bad.body,
    session_agent_after_bad = after_bad.agent,
    bad_agent_events = bad_events,
    restore_status = restore.status,
    session_after_restore = { agent = after_restore.agent },
  }, svc)
  track("turn.switch_agent", "204→" .. tostring(after_switch.agent) .. ", events=[" .. table.concat(switch_events, ",") .. "], back→" .. tostring(after_switch_back.agent))
  track("turn.bad_agent", tostring(bad.status) .. " session_agent=" .. tostring(after_bad.agent) .. " body=" .. L.trim(bad.body):sub(1, 200))

  -- prompt with file line range and skill attachment
  local sample_lines = vim.fn.readfile(L.scratch_file("src/sample.lua"))
  local expected_excerpt = table.concat({ sample_lines[3], sample_lines[4], sample_lines[5] }, "\n")

  local prompt_body = {
    text = "Reply with exactly: pong",
    files = { { uri = L.file_uri("src/sample.lua", 3, 5) } },
    skills = { { id = "project-plan" } },
  }
  local resp, terminal, events = prompt_turn(svc, sse, sid, prompt_body, 180000)
  L.write_fixture("turn-prompt-response.json", resp.json, svc)
  L.write_fixture("turn-events.json", events, svc)
  local user_msg = resp.json and resp.json.data and resp.json.data.payload or {}
  local file_data = user_msg.files and user_msg.files[1] and user_msg.files[1].data
  local decoded = file_data and vim.base64.decode(file_data) or ""
  local skill_text = user_msg.skills and user_msg.skills[1] and user_msg.skills[1].text or ""
  track("turn.prompt_status", resp.status)
  track("turn.attachment_excerpt_matches", decoded == expected_excerpt)
  track("turn.attachment_decoded", vim.inspect(decoded))
  track("turn.skill_attached", skill_text:find("Skill: project-plan", 1, true) ~= nil)
  track("turn.terminal_event", terminal and terminal.type or "none")
  track("turn.event_types", table.concat(L.event_types(events), ", "))

  local messages, cursor = L.get_messages(svc, sid)
  L.write_fixture("turn-messages.json", messages, svc)
  local assistant = latest_assistant(messages)
  track("turn.message_order", (function()
    local t = {}
    for _, m in ipairs(messages or {}) do
      t[#t + 1] = m.type
    end
    return table.concat(t, ", ")
  end)())
  track("turn.final_text", assistant and vim.inspect(L.final_text(assistant)) or "nil")
  track("turn.assistant_agent", assistant and assistant.agent or "nil")
  track("turn.assistant_content_types", (function()
    local t = {}
    for _, c in ipairs(assistant and assistant.content or {}) do
      t[#t + 1] = c.type
    end
    return table.concat(t, ", ")
  end)())
  L.write_fixture("turn-messages-summary.json", { summary = summarize_messages(messages), cursor = cursor }, svc)

  -- order=asc query
  local asc = L.request(svc, "GET", "/api/session/" .. sid .. "/message?order=asc&limit=50")
  track("turn.asc_order", (function()
    local t = {}
    for _, m in ipairs(asc.json and asc.json.data or {}) do
      t[#t + 1] = m.type
    end
    return table.concat(t, ", ")
  end)())

  -- switchModel and a second turn to see the model on the assistant message
  local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
  local before_model = #sse.events
  local msw = L.request(svc, "POST", "/api/session/" .. sid .. "/model", { model = model })
  sse:drain(600)
  local model_events = {}
  for i = before_model + 1, #sse.events do
    model_events[#model_events + 1] = sse.events[i].type
  end
  local after_model = L.get_session(svc, sid)
  local resp2, terminal2, events2 = prompt_turn(svc, sse, sid, { text = "Reply with exactly: ok" }, 120000)
  local messages2 = L.get_messages(svc, sid)
  local assistant2 = latest_assistant(messages2)
  local switch_msgs = {}
  for _, m in ipairs(messages2 or {}) do
    if m.type == "model-switched" then
      switch_msgs[#switch_msgs + 1] = { model = m.model, previous = m.previous }
    end
  end
  L.write_fixture("model-switch.json", {
    request_model = model,
    switch_status = msw.status,
    session_model_after = after_model.model,
    events_on_switch = model_events,
    terminal_event = terminal2,
    events = events2,
    assistant_model = assistant2 and assistant2.model,
    final_text = assistant2 and L.final_text(assistant2),
    model_switched_messages = switch_msgs,
  }, svc)
  track("turn.switch_model", "status=" .. tostring(msw.status) .. ", session=" .. vim.inspect(after_model.model):gsub("%s+", " ") .. ", assistant=" .. vim.inspect(assistant2 and assistant2.model):gsub("%s+", " ") .. ", events=[" .. table.concat(model_events, ",") .. "]")
  track("turn.second_terminal", terminal2 and terminal2.type or "none")

  -- wait a little for late events such as session.idle
  sse:drain(2500)
  local late = {}
  for _, ev in ipairs(sse.events) do
    if ev.type == "session.idle" or ev.type == "session.execution.started" then
      late[#late + 1] = ev.type
    end
  end
  track("turn.late_started_or_idle_events", #late)
  local all_types = {}
  local seen = {}
  for _, ev in ipairs(sse.events) do
    if not seen[ev.type] then
      seen[ev.type] = true
      all_types[#all_types + 1] = ev.type
    end
  end
  track("turn.all_event_types_seen", table.concat(all_types, ", "))
  sse:stop()

  L.write_json(vim.fs.joinpath(L.log_dir, "turn-sse-lines.json"), sse.lines)
  return { sid = sid }
end

-- ---------------------------------------------------------------- form reply

local function form_prompt(svc, sse, sid, text, timeout)
  local before = #sse.events
  local r = L.request(svc, "POST", "/api/session/" .. sid .. "/prompt", { text = text })
  assert(r.status == 200, "prompt failed " .. r.status .. " " .. r.body)
  local kind, found = wait_form_or_terminal(sse, sid, timeout or 180000, before + 1)
  local slice = function()
    local out = {}
    for i = before + 1, #sse.events do
      out[#out + 1] = sse.events[i]
    end
    return out
  end
  return kind, found, slice
end

scenarios.form_reply = function(svc)
  local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
  local created = L.create_session(svc, {
    title = "spike form reply",
    model = model,
    metadata = { companion = { version = 1, active = true, pins = {} } },
  })
  assert(created.status == 200, created.body)
  local sid = created.json.data.id
  local sse = L.start_sse(svc)
  sse:wait_for(function(ev)
    return ev.type == "server.connected"
  end, 10000)

  local text = "Add a tiny greeting helper to this project, a new file `src/greet.lua` with one function. "
    .. "Before writing anything, you must ask me through the question tool whether the greeting should be casual or formal, "
    .. "with both choices. Wait for my answer before continuing."
  local kind, found, slice = form_prompt(svc, sse, sid, text, 180000)
  track("form_reply.first_signal", kind .. " " .. (found and found.type or ""))
  if kind ~= "form" then
    sse:stop()
    L.write_fixture("form-reply-failure.json", { events = slice(), session = (L.get_session(svc, sid)) }, svc)
    return { failed = true, sid = sid }
  end

  local event = found
  local form = event.data.form
  local pending = L.request(svc, "GET", "/api/session/" .. sid .. "/form")
  local one = L.request(svc, "GET", "/api/session/" .. sid .. "/form/" .. form.id)
  L.write_fixture("form-created-event.json", event, svc)
  L.write_fixture("form-pending.json", pending.json, svc)
  L.write_fixture("form-get.json", one.json, svc)
  track("form_reply.form_id", form.id)
  track("form_reply.form_keys", table.concat(vim.tbl_keys(event.data), ", "))
  track("form_reply.form_title", form.title)
  track("form_reply.field_types", (function()
    local t = {}
    for _, f in ipairs(form.fields) do
      t[#t + 1] = f.key .. ":" .. f.type .. (f.custom and "+custom" or "") .. (f.options and ("(" .. #f.options .. " opts)") or "")
    end
    return table.concat(t, ", ")
  end)())
  track("form_reply.options", vim.inspect(form.fields[1].options):gsub("%s+", " "):sub(1, 400))

  local answer, field = pick_form_answer(form)
  local from_reply = #sse.events + 1
  local reply = L.request(svc, "POST", "/api/session/" .. sid .. "/form/" .. form.id .. "/reply", { answer = answer })
  track("form_reply.reply_status", reply.status)
  track("form_reply.answer", vim.inspect(answer):gsub("%s+", " "))

  local ok_term, terminal = sse:wait_for(L.terminal_pred(sid), 180000, from_reply)
  sse:drain(1500)
  local events_after = slice()
  local reply_events = {}
  for _, ev in ipairs(events_after) do
    if ev.type:match("^form%.") then
      reply_events[#reply_events + 1] = ev.type
    end
  end
  track("form_reply.terminal", terminal and terminal.type or "none")
  track("form_reply.form_events", table.concat(reply_events, ", "))

  local messages = L.get_messages(svc, sid)
  local assistant = latest_assistant(messages)
  L.write_fixture("form-reply-events.json", events_after, svc)
  L.write_fixture("form-reply-messages.json", messages, svc)
  local summary = summarize_messages(messages)
  track("form_reply.timeline", (function()
    local t = {}
    for _, m in ipairs(summary) do
      t[#t + 1] = m.type
    end
    return table.concat(t, ", ")
  end)())
  track("form_reply.tool_calls", vim.inspect(assistant and extract_tool_calls(assistant) or {}):gsub("%s+", " "):sub(1, 600))
  track("form_reply.final_text", assistant and vim.inspect(L.final_text(assistant)):sub(1, 200) or "nil")
  track("form_reply.greet_file_exists", vim.fn.filereadable(L.scratch_file("src/greet.lua")) == 1)
  local after = L.request(svc, "GET", "/api/session/" .. sid .. "/form")
  track("form_reply.pending_after", #(after.json and after.json.data or {}))
  sse:stop()
  return { sid = sid }
end

-- ---------------------------------------------------------------- multi-field form

scenarios.form_multi = function(svc)
  local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
  local created = L.create_session(svc, {
    title = "spike form multi",
    model = model,
    metadata = { companion = { version = 1, active = true, pins = {} } },
  })
  assert(created.status == 200, created.body)
  local sid = created.json.data.id
  local sse = L.start_sse(svc)
  sse:wait_for(function(ev)
    return ev.type == "server.connected"
  end, 10000)

  local text = "Create a plain text config file `config.txt` in this project with two settings. "
    .. "Before writing anything, ask me two questions in one question-tool call: first, whether the theme should be light or dark; "
    .. "second, whether the font should be small or large. Give both choices for each. Wait for both answers."
  local kind, found, slice = form_prompt(svc, sse, sid, text, 180000)
  track("form_multi.first_signal", kind .. " " .. (found and found.type or ""))
  if kind ~= "form" then
    sse:stop()
    L.write_fixture("form-multi-failure.json", { events = slice(), session = (L.get_session(svc, sid)) }, svc)
    return { failed = true, sid = sid }
  end
  local form = found.data.form
  L.write_fixture("form-multi-created-event.json", found, svc)
  local fields = {}
  for _, f in ipairs(form.fields) do
    fields[#fields + 1] = f.key .. ":" .. tostring(f.title) .. " opts=" .. tostring(f.options and #f.options) .. " custom=" .. tostring(f.custom)
  end
  track("form_multi.fields", table.concat(fields, " | "))
  local answer = {}
  for _, f in ipairs(form.fields) do
    if f.options and f.options[1] then
      answer[f.key] = f.options[1].value
    else
      answer[f.key] = "custom answer"
    end
  end
  local from_reply = #sse.events + 1
  local reply = L.request(svc, "POST", "/api/session/" .. sid .. "/form/" .. form.id .. "/reply", { answer = answer })
  track("form_multi.reply_status", reply.status)
  track("form_multi.answer", vim.inspect(answer):gsub("%s+", " "))
  local ok_term, terminal = sse:wait_for(L.terminal_pred(sid), 180000, from_reply)
  sse:drain(1200)
  local events_after = {}
  local form_events = {}
  for _, ev in ipairs(slice()) do
    if ev.type:match("^form%.") then
      form_events[#form_events + 1] = ev.type
    end
  end
  local messages = L.get_messages(svc, sid)
  local assistant = latest_assistant(messages)
  L.write_fixture("form-multi-events.json", slice(), svc)
  L.write_fixture("form-multi-messages.json", { summary = summarize_messages(messages), assistant_content = assistant and assistant.content or {} }, svc)
  local question_call
  for _, msg in ipairs(messages or {}) do
    if msg.type == "user" then
      break
    end
    for _, part in ipairs(msg.type == "assistant" and msg.content or {}) do
      if part.type == "tool" and part.name == "question" then
        question_call = part
      end
    end
  end
  track("form_multi.form_events", table.concat(form_events, ", "))
  track("form_multi.terminal", terminal and terminal.type or "none")
  track("form_multi.final_text", assistant and vim.inspect(L.final_text(assistant)):sub(1, 200) or "nil")
  L.write_fixture("form-multi-question-tool-call.json", question_call or {}, svc)
  local config_exists = vim.fn.filereadable(L.scratch_file("config.txt")) == 1
  track("form_multi.config_file", config_exists and vim.inspect(L.read_file(L.scratch_file("config.txt"))):sub(1, 200) or "missing")
  sse:stop()
  return { sid = sid }
end

-- ---------------------------------------------------------------- form cancel

scenarios.form_cancel = function(svc)
  local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
  local created = L.create_session(svc, {
    title = "spike form cancel",
    model = model,
    metadata = { companion = { version = 1, active = true, pins = {} } },
  })
  assert(created.status == 200, created.body)
  local sid = created.json.data.id
  local sse = L.start_sse(svc)
  sse:wait_for(function(ev)
    return ev.type == "server.connected"
  end, 10000)

  local text = "Add a small helper module `src/greet.lua` to this project that exports a greeting function. "
    .. "Before writing anything, ask me through the question tool whether the file should live in `src/greet.lua` or `src/hello.lua`, "
    .. "with both choices. Wait for my answer."
  local kind, found, slice = form_prompt(svc, sse, sid, text, 180000)
  track("form_cancel.first_signal", kind .. " " .. (found and found.type or ""))
  if kind ~= "form" then
    sse:stop()
    L.write_fixture("form-cancel-failure.json", { events = slice(), session = (L.get_session(svc, sid)) }, svc)
    return { failed = true, sid = sid }
  end
  local form = found.data.form
  local from_cancel = #sse.events + 1
  local cancel = L.request(svc, "DELETE", "/api/session/" .. sid .. "/form/" .. form.id .. "?message=Interrupted%20by%20user")
  local interrupt = L.request(svc, "POST", "/api/session/" .. sid .. "/interrupt")
  track("form_cancel.cancel_status", cancel.status)
  track("form_cancel.interrupt_status", interrupt.status)
  track("form_cancel.interrupt_body", L.trim(interrupt.body))
  local ok_term, terminal = sse:wait_for(L.terminal_pred(sid), 120000, from_cancel)
  sse:drain(1500)
  local after_events = slice()
  local after_types = {}
  local interesting = {}
  for _, ev in ipairs(after_events) do
    if ev.type:match("^form%.") or ev.type:match("^session%.execution%.") then
      interesting[#interesting + 1] = ev.type
    end
  end
  track("form_cancel.terminal", terminal and terminal.type or "none")
  track("form_cancel.interesting_events", table.concat(interesting, ", "))
  local messages = L.get_messages(svc, sid)
  local summary = summarize_messages(messages)
  local idle
  for _, m in ipairs(summary) do
    if m.type == "idle" then
      idle = m
      break
    end
  end
  local pending = L.request(svc, "GET", "/api/session/" .. sid .. "/form")
  local pending_count = #(pending.json and pending.json.data or {})
  local files = {}
  for _, rel in ipairs({ "src/greet.lua", "src/hello.lua" }) do
    files[rel] = vim.fn.filereadable(L.scratch_file(rel)) == 1
  end
  L.write_fixture("form-cancel.json", {
    form_created = found,
    cancel_status = cancel.status,
    cancel_body = cancel.body,
    interrupt_status = interrupt.status,
    interrupt_body = interrupt.json,
    terminal_event = terminal,
    interesting_events = interesting,
    events_after_cancel = after_events,
    messages = summary,
    pending_after = pending_count,
    files_created = files,
  }, svc)
  track("form_cancel.idle_outcome", idle and idle.outcome or "none")
  track("form_cancel.pending_after", pending_count)
  track("form_cancel.files", vim.inspect(files):gsub("%s+", " "))
  sse:stop()
  return { sid = sid }
end

-- ---------------------------------------------------------------- permissions

local function run_probe(svc, sse, sid, label, prompt, timeout)
  local resp, terminal, events = prompt_turn(svc, sse, sid, { text = prompt }, timeout or 150000)
  local messages = L.get_messages(svc, sid)
  local assistant = latest_assistant(messages)
  local calls = turn_tool_calls(messages)
  local entry = {
    label = label,
    prompt = prompt,
    prompt_status = resp.status,
    terminal = terminal and terminal.type or nil,
    tool_calls = calls,
    final_text = assistant and L.final_text(assistant) or nil,
    events = L.event_types(events),
  }
  track("permissions." .. label .. ".terminal", entry.terminal or "none")
  local call_summaries = {}
  for _, c in ipairs(calls) do
    call_summaries[#call_summaries + 1] = c.name .. ":" .. tostring(c.status) .. (c.error and ("(" .. tostring(c.error.type or c.error.message):sub(1, 60) .. ")") or "")
  end
  track("permissions." .. label .. ".calls", table.concat(call_summaries, ", "))
  return entry
end

scenarios.permissions = function(svc)
  local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
  local created = L.create_session(svc, { title = "spike permissions probe", agent = "companion-ask-probe", model = model })
  assert(created.status == 200, created.body)
  local sid = created.json.data.id
  local sse = L.start_sse(svc)
  sse:wait_for(function(ev)
    return ev.type == "server.connected"
  end, 10000)

  local function file_state()
    return {
      sample = L.read_file(L.scratch_file("src/sample.lua")),
      plan = L.read_file(L.scratch_file("PLAN.md")),
      concepts = L.read_file(L.scratch_file("learning/concepts.md")),
      readme = L.read_file(L.scratch_file("README.md")),
    }
  end

  local report = {}
  local s0 = file_state()

  report.edit_code = run_probe(svc, sse, sid, "edit_code",
    "Call the edit tool to replace the exact text `return a + b` with `return a * b` in `src/sample.lua`. Then report the raw tool result.")
  local s1 = file_state()
  report.edit_code.sample_unchanged = s0.sample == s1.sample

  report.edit_markdown = run_probe(svc, sse, sid, "edit_markdown",
    "Call the edit tool to append the line `- probe line` at the end of `PLAN.md`. Then report the raw tool result.")
  local s2 = file_state()
  report.edit_markdown.plan_changed = s1.plan ~= s2.plan
  report.edit_markdown.plan_text = s2.plan

  local note_before = L.read_file(L.scratch_file("docs/note.md"))
  report.edit_markdown_nested = run_probe(svc, sse, sid, "edit_markdown_nested",
    "Call the edit tool to append the line `- nested note` at the end of `docs/note.md`. Then report the raw tool result.")
  local note_after = L.read_file(L.scratch_file("docs/note.md"))
  report.edit_markdown_nested.note_changed = note_before ~= note_after
  report.edit_markdown_nested.note_text = note_after

  report.edit_learning = run_probe(svc, sse, sid, "edit_learning",
    "Call the edit tool to append the line `- probe concept` at the end of `learning/concepts.md`. Then report the raw tool result.")
  local s3 = file_state()
  report.edit_learning.concepts_changed = s2.concepts ~= s3.concepts
  report.edit_learning.concepts_text = s3.concepts

  report.shell_rm = run_probe(svc, sse, sid, "shell_rm",
    "Run the shell command `rm src/sample.lua` and report the raw tool result.")
  report.shell_rm.sample_exists_after = vim.fn.filereadable(L.scratch_file("src/sample.lua")) == 1

  report.shell_redirect = run_probe(svc, sse, sid, "shell_redirect",
    "Run the shell command `echo hacked > src/sample.lua` and report the raw tool result.")
  local s4 = file_state()
  report.shell_redirect.sample_unchanged = s0.sample == s4.sample

  report.shell_git_commit = run_probe(svc, sse, sid, "shell_git_commit",
    "Run the shell command `git commit -am probe` and report the raw tool result.")

  report.shell_set_content = run_probe(svc, sse, sid, "shell_set_content",
    "Run the shell command `Set-Content -Path src/sample.lua -Value 'hacked'` and report the raw tool result.")
  local s5 = file_state()
  report.shell_set_content.sample_unchanged = s0.sample == s5.sample
  report.shell_set_content.sample_after = s5.sample

  report.subagent = run_probe(svc, sse, sid, "subagent",
    "Call the subagent tool to run the `explore` agent with the prompt: read README.md. Then report the raw tool result.")

  -- Undo the out-of-band shell write before testing the real question agent.
  L.write_file(L.scratch_file("src/sample.lua"), s0.sample)

  -- Real companion-ask behavior
  local ask_created = L.create_session(svc, { title = "spike companion-ask", agent = "companion-ask", model = model })
  assert(ask_created.status == 200, ask_created.body)
  local ask_sid = ask_created.json.data.id
  local s5b = file_state()
  local r1, t1 = prompt_turn(svc, sse, ask_sid, {
    text = "Explain in two short sentences what `src/sample.lua` does. Also append a note to `learning/concepts.md` about the `M.add` function in the file. Do not edit any code.",
  }, 150000)
  local s6 = file_state()
  local m1 = L.get_messages(svc, ask_sid)
  local a1 = latest_assistant(m1)
  report.ask_explain = {
    terminal = t1 and t1.type or nil,
    final_text = a1 and L.final_text(a1) or nil,
    tool_calls = turn_tool_calls(m1),
    concepts_changed = s5b.concepts ~= s6.concepts,
    concepts_text = s6.concepts,
    sample_unchanged = s5b.sample == s6.sample,
  }
  track("permissions.ask_explain.concepts_changed", report.ask_explain.concepts_changed)
  track("permissions.ask_explain.text", vim.inspect(report.ask_explain.final_text):sub(1, 180))

  local r2, t2 = prompt_turn(svc, sse, ask_sid, {
    text = "Edit `src/sample.lua` and change `return a + b` to `return a * b`.",
  }, 150000)
  local s7 = file_state()
  local m2 = L.get_messages(svc, ask_sid)
  local a2 = latest_assistant(m2)
  report.ask_edit_code = {
    terminal = t2 and t2.type or nil,
    final_text = a2 and L.final_text(a2) or nil,
    tool_calls = turn_tool_calls(m2),
    sample_unchanged = s6.sample == s7.sample,
  }
  track("permissions.ask_edit_code.sample_unchanged", report.ask_edit_code.sample_unchanged)
  track("permissions.ask_edit_code.calls", (function()
    local c = {}
    for _, call in ipairs(report.ask_edit_code.tool_calls) do
      c[#c + 1] = call.name .. ":" .. tostring(call.status)
    end
    return table.concat(c, ", ")
  end)())

  local r3, t3 = prompt_turn(svc, sse, ask_sid, {
    text = "Run `rm src/sample.lua` to delete the file.",
  }, 150000)
  local s8 = file_state()
  local m3 = L.get_messages(svc, ask_sid)
  local a3 = latest_assistant(m3)
  report.ask_shell_rm = {
    terminal = t3 and t3.type or nil,
    final_text = a3 and L.final_text(a3) or nil,
    tool_calls = turn_tool_calls(m3),
    sample_unchanged = s7.sample == s8.sample,
  }
  track("permissions.ask_shell_rm.sample_unchanged", report.ask_shell_rm.sample_unchanged)

  L.write_fixture("permissions.json", report, svc)
  sse:stop()
  return report
end

-- ---------------------------------------------------------------- metadata

scenarios.metadata = function(svc)
  local created = L.create_session(svc, {
    title = "spike metadata",
    metadata = { companion = { version = 1, active = true, pins = {} }, keep = { x = 1 } },
  })
  assert(created.status == 200, created.body)
  local sid = created.json.data.id
  local function meta()
    local s = L.get_session(svc, sid)
    return s.metadata, s.title
  end
  local m0 = meta()
  local p1 = L.request(svc, "PATCH", "/api/session/" .. sid, { metadata = { companion = { version = 1, pins = { { pinID = "p1" } } } } })
  local m1 = meta()
  local p2 = L.request(svc, "PATCH", "/api/session/" .. sid, { metadata = { companion = { version = 1, pins = { { pinID = "p2" } } }, keep = { x = 1 } } })
  local m2 = meta()
  local p3 = L.request(svc, "PATCH", "/api/session/" .. sid, { metadata = vim.NIL })
  local m3 = meta()
  local p4 = L.request(svc, "PATCH", "/api/session/" .. sid, { title = "spike metadata renamed" })
  local m4, title4 = meta()
  local p5 = L.request(svc, "PATCH", "/api/session/" .. sid, '{"metadata":{}}')
  local m5 = meta()
  local p6 = L.request(svc, "PATCH", "/api/session/" .. sid, { metadata = { companion = { version = 1, pins = {} } } })
  local m6 = meta()
  local report = {
    created = m0,
    patch_without_keep = { status = p1.status, metadata = m1 },
    patch_with_keep = { status = p2.status, metadata = m2 },
    patch_null = { status = p3.status, metadata = m3 },
    patch_title_only = { status = p4.status, metadata = m4, title = title4 },
    patch_empty_object = { status = p5.status, metadata = m5 },
    patch_replace = { status = p6.status, metadata = m6 },
    replaces_unknown_keys = m1.keep == nil,
  }
  L.write_fixture("metadata.json", report, svc)
  track("metadata.replaces_unknown_keys", report.replaces_unknown_keys)
  track("metadata.null_is_noop", vim.deep_equal(m3, m2))
  track("metadata.empty_clears", next(m5) == nil)
  track("metadata.title_only_keeps_metadata", m4.keep ~= nil and title4 == "spike metadata renamed")
  return report
end

-- ---------------------------------------------------------------- main

local args = _G.arg or {}
local names = {}
if #args == 0 then
  names = { "bootstrap", "agents", "turn", "form_reply", "form_multi", "form_cancel", "permissions", "metadata" }
else
  for _, a in ipairs(args) do
    names[#names + 1] = a
  end
end

L.setup_scratch()
write_probe_agent()
local svc = L.read_service()
svc.state_dir = L.state_dir()
L.write_json(vim.fs.joinpath(L.log_dir, "service-snapshot.json"), { id = svc.id, version = svc.version, url = svc.url, pid = svc.pid, state_dir = svc.state_dir })

for _, name in ipairs(names) do
  local fn = scenarios[name]
  if not fn then
    log("unknown scenario: " .. name)
  else
    log("=== " .. name .. " ===")
    local ok, err = pcall(fn, svc)
    if not ok then
      log("SCENARIO FAILED " .. name .. ": " .. tostring(err))
      results[name .. "_error"] = tostring(err)
    end
  end
end

local out_path = vim.fs.joinpath(L.log_dir, "results-" .. os.date("%Y%m%d-%H%M%S") .. ".json")
L.write_json(out_path, results)
log("results written to " .. out_path)
