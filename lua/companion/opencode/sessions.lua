-- Active session per project, project-to-session mapping and session operations.

local config = require("companion.config")
local errors = require("companion.errors")
local http = require("companion.opencode.http")
local pins = require("companion.opencode.pins")
local util = require("companion.util")

local M = {}

local active = nil -- { root, id, session, pins, pin_index }

function M.reset()
  active = nil
end

function M.current()
  return active
end

function M.pins()
  if active then
    return active.pins or {}
  end
  return {}
end

function M.state_path()
  local override = config.get().state_file
  if override and override ~= "" then
    return override
  end
  return vim.fs.joinpath(vim.fn.stdpath("state"), "companion", "state.json")
end

-- ------------------------------------------------------------ project mapping

local function root_key(root)
  return vim.fs.normalize(root)
end

function M.load_map()
  local raw = util.read_file(M.state_path())
  local data = raw and util.decode(raw) or nil
  if type(data) ~= "table" then
    return { version = 1, projects = {} }
  end
  if type(data.projects) ~= "table" then
    local projects = {}
    for key, value in pairs(data) do
      if type(value) == "string" then
        projects[key] = { sessionID = value }
      end
    end
    data = { version = 1, projects = projects }
  end
  return data
end

local function save_map(map)
  map.version = 1
  if type(map.projects) ~= "table" or next(map.projects) == nil then
    map.projects = vim.empty_dict()
  end
  util.write_file(M.state_path(), util.encode(map))
end

function M.saved_id(root)
  local map = M.load_map()
  local entry = map.projects[root_key(root)]
  if type(entry) == "table" and type(entry.sessionID) == "string" then
    return entry.sessionID
  end
  return nil
end

function M.save_id(root, id)
  local map = M.load_map()
  if type(map.projects) ~= "table" then
    map.projects = {}
  end
  local key = root_key(root)
  if id then
    map.projects[key] = { sessionID = id }
  else
    map.projects[key] = nil
  end
  save_map(map)
end

-- ------------------------------------------------------------ active session

local function adopt(root, session)
  local same = active and active.id == session.id
  local keep_local = same and pins.has_pending(session.id)
  local old_by_message = {}
  if same then
    for _, pin in ipairs(active.pins or {}) do
      old_by_message[pin.messageID] = pin
    end
  end
  local list
  if keep_local then
    list = active.pins or {}
  else
    list = pins.normalize(session.metadata)
    for _, pin in ipairs(list) do
      local prev = old_by_message[pin.messageID]
      if prev then
        pin.answer = prev.answer
        pin.loaded = prev.loaded
      end
    end
  end
  local pin_index = 1
  if same then
    pin_index = active.pin_index or 1
  elseif #list > 0 then
    pin_index = #list
  end
  if pin_index > math.max(1, #list) then
    pin_index = math.max(1, #list)
  end
  active = {
    root = root_key(root),
    id = session.id,
    session = session,
    pins = list,
    pin_index = pin_index,
  }
  return active
end

function M.fetch(service, session_id, cb)
  http.request(service, "GET", "/api/session/" .. util.url_encode(session_id), nil, function(err, res)
    if err then
      cb(err)
      return
    end
    local session = res.json and res.json.data
    if type(session) ~= "table" or type(session.id) ~= "string" then
      cb(errors.new("invalid_response", "OpenCode returned an invalid session"))
      return
    end
    cb(nil, session)
  end)
end

local function create_session(service, root, cb)
  local cfg = config.get()
  local base = vim.fs.basename(root)
  local title = "companion: " .. ((base and base ~= "") and base or root)
  local body = {
    title = title,
    agent = cfg.agents.action,
    location = { directory = root },
    metadata = { companion = { version = 1, active = true, pins = {} } },
  }
  http.request(service, "POST", "/api/session", body, function(err, res)
    if err then
      cb(err)
      return
    end
    local session = res.json and res.json.data
    if type(session) ~= "table" or type(session.id) ~= "string" then
      cb(errors.new("invalid_response", "OpenCode returned an invalid session"))
      return
    end
    M.save_id(root, session.id)
    cb(nil, adopt(root, session))
  end)
end

-- Load or create the active session for a project root. Verifies the stored
-- session every time, so a session deleted in the TUI is replaced.
function M.ensure_session(service, root, cb)
  root = root_key(root)
  if active and active.root ~= root then
    active = nil
  end
  local function create()
    create_session(service, root, cb)
  end
  local function verify(id, from_saved)
    M.fetch(service, id, function(err, session)
      if not err then
        cb(nil, adopt(root, session))
        return
      end
      if errors.status(err) == 404 then
        if from_saved then
          M.save_id(root, nil)
        end
        create()
      else
        cb(err)
      end
    end)
  end
  if active and active.id then
    verify(active.id, false)
  else
    local saved = M.saved_id(root)
    if saved then
      verify(saved, true)
    else
      create()
    end
  end
end

-- Load an existing session for the root without creating one. Returns nil when
-- no session is mapped or the mapped session is gone.
function M.load_existing(service, root, cb)
  root = root_key(root)
  if active and active.root ~= root then
    active = nil
  end
  local function use(id)
    M.fetch(service, id, function(err, session)
      if err then
        if errors.status(err) == 404 then
          if active and active.id == id then
            active = nil
          end
          cb(nil, nil)
        else
          cb(err)
        end
        return
      end
      cb(nil, adopt(root, session))
    end)
  end
  if active and active.id then
    use(active.id)
  else
    local saved = M.saved_id(root)
    if saved then
      use(saved)
    else
      cb(nil, nil)
    end
  end
end

function M.create_new(service, root, cb)
  root = root_key(root)
  create_session(service, root, cb)
end

function M.switch(service, root, id, cb)
  root = root_key(root)
  M.fetch(service, id, function(err, session)
    if err then
      cb(err)
      return
    end
    M.save_id(root, session.id)
    cb(nil, adopt(root, session))
  end)
end

function M.list_sessions(service, root, cb)
  local params = util.query({ directory = root_key(root), parentID = "null", order = "desc" })
  http.request(service, "GET", "/api/session?" .. params, nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data or {})
  end)
end

function M.set_agent(service, session_id, agent, cb)
  local path = "/api/session/" .. util.url_encode(session_id) .. "/agent"
  http.request(service, "POST", path, { agent = agent }, function(err)
    if err then
      cb(err)
      return
    end
    if active and active.id == session_id then
      active.session = active.session or {}
      active.session.agent = agent
    end
    cb(nil)
  end)
end

function M.set_model(service, session_id, model, cb)
  local ref = { id = model.id, providerID = model.providerID }
  if model.variant and model.variant ~= "" then
    ref.variant = model.variant
  end
  local path = "/api/session/" .. util.url_encode(session_id) .. "/model"
  http.request(service, "POST", path, { model = ref }, function(err)
    if err then
      cb(err)
      return
    end
    if active and active.id == session_id then
      active.session = active.session or {}
      active.session.model = ref
    end
    cb(nil, ref)
  end)
end

function M.get(service, session_id, cb)
  M.fetch(service, session_id, cb)
end

function M.prompt(service, session_id, body, cb)
  local path = "/api/session/" .. util.url_encode(session_id) .. "/prompt"
  http.request(service, "POST", path, body, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data)
  end)
end

function M.remove(service, session_id, cb)
  http.request(service, "DELETE", "/api/session/" .. util.url_encode(session_id), nil, function(err)
    cb(err)
  end)
end

-- Reload the active session (session data and metadata pins) after a reconnect.
function M.resync(service, cb)
  local target = active
  if not target or not target.id or not service then
    cb(nil, nil)
    return
  end
  M.fetch(service, target.id, function(err, session)
    if err then
      cb(err)
      return
    end
    if active == target then
      cb(nil, adopt(target.root, session))
    else
      cb(nil, nil)
    end
  end)
end

return M
