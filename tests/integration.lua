-- Integration checks against the real local OpenCode service using a scratch project.
-- Run: nvim --headless -u NONE -l tests/integration.lua

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(script))
vim.opt.runtimepath:prepend(repo)

local config = require("companion.config")
local util = require("companion.util")
local service = require("companion.opencode.service")
local http = require("companion.opencode.http")
local events = require("companion.opencode.events")
local agents = require("companion.opencode.agents")
local messages = require("companion.opencode.messages")
local sessions = require("companion.opencode.sessions")
local forms = require("companion.opencode.forms")

local passed, failed = 0, 0
local function check(name, cond, detail)
  if cond then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. (detail and (" :: " .. tostring(detail)) or ""))
  end
  io.stdout:flush()
end

local function await(fn, timeout)
  local done, ra, rb, rc = false, nil, nil, nil
  fn(function(a, b, c)
    ra, rb, rc = a, b, c
    done = true
  end)
  local ok = vim.wait(timeout or 120000, function()
    return done
  end, 50)
  if not ok then
    error("await timed out")
  end
  return ra, rb, rc
end

local function wait_until(pred, timeout)
  return vim.wait(timeout or 180000, pred, 50)
end

config.setup({ bin = { curl = "curl.exe" } })

-- ------------------------------------------------------------ scratch project

local base = vim.fs.joinpath(vim.env.TEMP or "/tmp", "opencode", "companion-integration-" .. os.date("%Y%m%d-%H%M%S"))
local scratch = base
vim.fn.mkdir(vim.fs.joinpath(scratch, "src"), "p")
local function copy_file(rel_src, rel_dst)
  local src = vim.fs.joinpath(repo, rel_src)
  local dst = vim.fs.joinpath(scratch, rel_dst)
  vim.fn.mkdir(vim.fs.dirname(dst), "p")
  util.write_file(dst, assert(util.read_file(src)))
end
copy_file("opencode/agents/companion.md", ".opencode/agents/companion.md")
copy_file("opencode/agents/companion-ask.md", ".opencode/agents/companion-ask.md")
copy_file("opencode/skills/project-plan/SKILL.md", ".opencode/skills/project-plan/SKILL.md")
util.write_file(vim.fs.joinpath(scratch, "opencode.json"), "{}\n")
util.write_file(
  vim.fs.joinpath(scratch, "src", "sample.lua"),
  table.concat({
    "local M = {}",
    "",
    "function M.add(a, b)",
    "  return a + b",
    "end",
    "",
    "return M",
    "",
  }, "\n")
)
sessions._state_path_override = vim.fs.joinpath(scratch, "state", "companion-state.json")

print("scratch: " .. scratch)

-- ------------------------------------------------------------ service bootstrap

service.reset()
local svc_err, svc = await(function(cb)
  service.ensure(cb)
end, 70000)
check("service.ensure returns a service", svc ~= nil and type(svc.url) == "string", svc)
check("service version is reported", svc ~= nil and type(svc.version) == "string" and #svc.version > 0, svc and svc.version)

-- concurrent ensure calls share one service
local svc_a, svc_b
local done_a, done_b = false, false
service.ensure(function(err, s)
  svc_a = s or err
  done_a = true
end)
service.ensure(function(err, s)
  svc_b = s or err
  done_b = true
end)
check("concurrent ensure completes", vim.wait(10000, function()
  return done_a and done_b
end, 20))
check("concurrent ensure returns same service", svc_a == svc_b and svc_a.url == svc.url)

-- ------------------------------------------------------------ lookups

local skills_err, skills = await(function(cb)
  agents.skills(svc, scratch, cb)
end)
local has_plan = false
for _, s in ipairs(skills or {}) do
  if s.id == "project-plan" then
    has_plan = true
  end
end
check("project-plan skill is listed", has_plan)

local models_err, models = await(function(cb)
  agents.models(svc, scratch, cb)
end)
local model_ok = false
for _, m in ipairs(models or {}) do
  if m.providerID == "opencode-go" and m.id == "deepseek-v4.1-flash" then
    model_ok = true
  end
end
check("models list has deepseek-v4.1-flash", model_ok, vim.inspect(#(models or {})))

local ask_err, companion_ask = await(function(cb)
  agents.agent(svc, scratch, "companion-ask", cb)
end)
check("companion-ask agent is listed", companion_ask ~= nil and companion_ask.id == "companion-ask")

-- ------------------------------------------------------------ events

local event_log = {}
local terminal_event = nil
local server_connected = 0
events.subscribe(function(ev)
  event_log[#event_log + 1] = ev
  if ev.type == "server.connected" then
    server_connected = server_connected + 1
  end
  if ev.type == "session.execution.succeeded" or ev.type == "session.execution.failed" or ev.type == "session.execution.interrupted" then
    terminal_event = ev
  end
end)
events.ensure(svc)
check("event stream connects", wait_until(function()
  return server_connected >= 1
end, 8000))

-- ------------------------------------------------------------ session mapping

local active_err, active = await(function(cb)
  sessions.ensure_session(svc, scratch, cb)
end)
check("session created", active ~= nil and type(active.id) == "string" and active.id:match("^ses_") ~= nil)
check("session agent is companion", active.session.agent == "companion", active.session.agent)
check("session is mapped in state file", sessions.saved_id(scratch) == active.id)
local again_err, active_again = await(function(cb)
  sessions.ensure_session(svc, scratch, cb)
end)
check("ensure_session reuses mapped session", active_again.id == active.id)

-- ------------------------------------------------------------ prompt turn

local sample_lines = vim.split(util.read_file(vim.fs.joinpath(scratch, "src", "sample.lua")), "\n", { plain = true })
local excerpt = table.concat({ sample_lines[3], sample_lines[4], sample_lines[5] }, "\n")
local uri = "file:///" .. scratch:gsub("\\", "/") .. "/src/sample.lua?start=3&end=5"

terminal_event = nil
local log_before = #event_log
local admit_err, admitted = await(function(cb)
  sessions.prompt(svc, active.id, {
    text = "Reply with exactly: pong",
    files = { { uri = uri } },
    skills = { { id = "project-plan" } },
  }, cb)
end, 30000)
check("prompt admitted", admitted ~= nil and admitted.type == "user")
local file_data = admitted and admitted.payload and admitted.payload.files and admitted.payload.files[1] and admitted.payload.files[1].data
check("attachment excerpt is lines 3-5", file_data ~= nil and vim.base64.decode(file_data) == excerpt)
local skill_text = admitted and admitted.payload and admitted.payload.skills and admitted.payload.skills[1] and admitted.payload.skills[1].text or ""
check("skill attached by id", skill_text:find("Skill: project-plan", 1, true) ~= nil)

check("turn succeeds", wait_until(function()
  return terminal_event ~= nil and terminal_event.data.sessionID == active.id
end, 180000), terminal_event and terminal_event.type)
local saw_started, saw_delta, saw_step = false, false, false
for i = log_before + 1, #event_log do
  local t = event_log[i].type
  if t == "session.execution.started" then
    saw_started = true
  elseif t == "session.text.delta" then
    saw_delta = true
  elseif t == "session.step.started" then
    saw_step = true
  end
end
check("events saw execution.started", saw_started)
check("events saw step.started", saw_step)
check("events saw text.delta", saw_delta)

local list_err, list = await(function(cb)
  messages.list(svc, active.id, cb)
end)
local final = messages.final_answer(list)
check("final answer extracted", final ~= nil and final.answer == "pong", final and final.answer)
local history = messages.history(list)
check("history has the answer", #history == 1 and history[1].messageID == final.messageID and history[1].question == "Reply with exactly: pong")

-- ------------------------------------------------------------ model switch

local model = { id = "deepseek-v4.1-flash", providerID = "opencode-go", variant = "low" }
local err = await(function(cb)
  sessions.set_model(svc, active.id, model, cb)
end)
check("set_model succeeds", err == nil, err)
terminal_event = nil
await(function(cb)
  sessions.prompt(svc, active.id, { text = "Reply with exactly: ok" }, cb)
end, 30000)
check("second turn succeeds", wait_until(function()
  return terminal_event ~= nil and terminal_event.data.sessionID == active.id
end, 120000))
local list2_err, list2 = await(function(cb)
  messages.list(svc, active.id, cb)
end)
local final2 = messages.final_answer(list2)
local last_assistant = nil
for i = #list2, 1, -1 do
  if list2[i].type == "assistant" then
    last_assistant = list2[i]
    break
  end
end
check("second answer extracted", final2 ~= nil and final2.answer == "ok", final2 and final2.answer)
check("assistant used switched model", last_assistant ~= nil and last_assistant.model.id == "deepseek-v4.1-flash" and last_assistant.model.variant == "low", last_assistant and vim.inspect(last_assistant.model))

-- ------------------------------------------------------------ pins and metadata merge

local patch_err = await(function(cb)
  http.request(svc, "PATCH", "/api/session/" .. active.id, {
    metadata = { companion = { version = 1, active = true, pins = {} }, keep = { x = 1 } },
  }, function(e)
    cb(e)
  end)
end)
check("seed metadata with unknown key", patch_err == nil, patch_err)
local resync_err, resynced = await(function(cb)
  sessions.resync(svc, cb)
end)
check("resync keeps unknown metadata key", resynced ~= nil and resynced.session.metadata.keep ~= nil and resynced.session.metadata.keep.x == 1)

local current = sessions.current()
local pin = {
  pinID = sessions.next_pin_id(current.pins),
  messageID = final2.messageID,
  question = "Reply with exactly: ok",
  saved = false,
  addedAt = os.time(),
}
table.insert(current.pins, pin)
local save_err = await(function(cb)
  sessions.save_pins(svc, cb)
end)
check("save_pins succeeds", save_err == nil, save_err)
local fresh_err, fresh = await(function(cb)
  sessions.get(svc, active.id, cb)
end)
local meta = fresh.metadata
check("metadata.companion.pins saved", meta ~= nil and meta.companion ~= nil and #meta.companion.pins == 1 and meta.companion.pins[1].pinID == "p1" and meta.companion.pins[1].messageID == final2.messageID)
check("unknown metadata key preserved after pin save", meta ~= nil and meta.keep ~= nil and meta.keep.x == 1)
check("pin answer is not stored in metadata", meta.companion.pins[1].answer == nil)

-- simulate reopening the session: pins restored from metadata, body reloaded from messages
sessions.reset()
messages.clear_cache()
local reopen_err, reopened = await(function(cb)
  sessions.ensure_session(svc, scratch, cb)
end)
check("session reopened from state map", reopened.id == active.id)
check("pins restored from metadata", #reopened.pins == 1 and reopened.pins[1].messageID == final2.messageID and reopened.pins[1].answer == nil)
local pin_err, pin_text = await(function(cb)
  sessions.pin_answer(svc, reopened.pins[1], cb)
end)
check("pin body reloaded from message", pin_text == "ok", pin_text)

-- ------------------------------------------------------------ new, list, switch, resync

local new_err, new_active = await(function(cb)
  sessions.create_new(svc, scratch, cb)
end)
check("create_new makes a fresh session", new_active.id ~= active.id and #new_active.pins == 0)
check("create_new updates state map", sessions.saved_id(scratch) == new_active.id)
local ps_err, project_sessions = await(function(cb)
  sessions.list_sessions(svc, scratch, cb)
end)
local ids = {}
for _, s in ipairs(project_sessions or {}) do
  ids[s.id] = true
end
check("list_sessions includes old and new", ids[active.id] == true and ids[new_active.id] == true, vim.inspect(ids))

local switch_err, switched = await(function(cb)
  sessions.switch(svc, scratch, active.id, cb)
end)
check("switch restores session and pins", switched.id == active.id and #switched.pins == 1 and switched.pins[1].question == "Reply with exactly: ok")
check("switch updates state map", sessions.saved_id(scratch) == active.id)

-- external metadata change is picked up by resync
await(function(cb)
  http.request(svc, "PATCH", "/api/session/" .. active.id, {
    metadata = { companion = { version = 1, active = true, pins = { {
      pinID = "p1",
      messageID = final2.messageID,
      question = "Reply with exactly: ok",
      saved = true,
      addedAt = pin.addedAt,
    } } }, keep = { x = 2 } },
  }, function(e)
    cb(e)
  end)
end)
local resync2_err, resynced2 = await(function(cb)
  sessions.resync(svc, cb)
end)
check("resync picks up saved flag and metadata", resynced2.pins[1].saved == true and resynced2.session.metadata.keep.x == 2)

-- ------------------------------------------------------------ session deleted in TUI

local throw_err, throwaway = await(function(cb)
  sessions.create_new(svc, scratch, cb)
end)
local rm_err = await(function(cb)
  sessions.remove(svc, throwaway.id, cb)
end)
check("remove test session", rm_err == nil, rm_err)
local replace_err, replaced = await(function(cb)
  sessions.ensure_session(svc, scratch, cb)
end)
check("deleted session is replaced automatically", replaced.id ~= throwaway.id and replaced.id ~= active.id and sessions.saved_id(scratch) == replaced.id)

-- ------------------------------------------------------------ error paths

local nf_err, nf_res = await(function(cb)
  http.request(svc, "GET", "/api/session/ses_does_not_exist", nil, cb)
end)
check("404 session gives error string and status", nf_err ~= nil and nf_res ~= nil and nf_res.status == 404, tostring(nf_err))
check("404 error message is readable", tostring(nf_err):find("Session not found", 1, true) ~= nil, nf_err)

-- events reconnect
events.stop()
check("events stop", not events.is_running())
events.ensure(svc)
check("events reconnect", wait_until(function()
  return server_connected >= 2
end, 8000))

-- missing binary path
local old_opencode = config.get().bin.opencode
config.get().bin.opencode = "definitely-not-opencode-xyz"
service.reset()
local miss_err = await(function(cb)
  service.ensure(cb)
end, 10000)
check("missing binary returns MISSING_MSG", miss_err == service.MISSING_MSG, tostring(miss_err))
config.get().bin.opencode = old_opencode
service.reset()
local again2_err, svc_again = await(function(cb)
  service.ensure(cb)
end, 70000)
check("service recovers after missing binary", svc_again ~= nil and svc_again.url ~= nil)

events.stop()
print(string.format("\n%d passed, %d failed", passed, failed))
io.stdout:flush()
if failed > 0 then
  os.exit(1)
end
