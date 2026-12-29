-- Pin records, metadata merge and serialized metadata.companion writes.

local errors = require("companion.errors")
local http = require("companion.opencode.http")
local messages = require("companion.opencode.messages")
local util = require("companion.util")

local M = {}

local queues = {}
local pending = {}

function M.reset()
  queues = {}
  pending = {}
end

-- True while a metadata write is queued or running for this session.
function M.has_pending(session_id)
  return (pending[session_id] or 0) > 0
end

function M.normalize(metadata)
  local out = {}
  local companion = type(metadata) == "table" and metadata.companion or nil
  local pins = type(companion) == "table" and companion.pins or nil
  if type(pins) ~= "table" then
    return out
  end
  for _, pin in ipairs(pins) do
    if type(pin) == "table" and type(pin.messageID) == "string" and pin.messageID ~= "" then
      out[#out + 1] = {
        pinID = type(pin.pinID) == "string" and pin.pinID or nil,
        messageID = pin.messageID,
        question = type(pin.question) == "string" and pin.question or "",
        saved = pin.saved == true,
        addedAt = type(pin.addedAt) == "number" and pin.addedAt or os.time(),
      }
    end
  end
  return out
end

function M.next_id(pins)
  local max = 0
  for _, pin in ipairs(pins or {}) do
    local n = type(pin.pinID) == "string" and tonumber(pin.pinID:match("^p(%d+)$") or "") or nil
    if n and n > max then
      max = n
    end
  end
  return "p" .. tostring(max + 1)
end

function M.companion_metadata(pins, is_active)
  local list = {}
  for _, pin in ipairs(pins or {}) do
    list[#list + 1] = {
      pinID = pin.pinID,
      messageID = pin.messageID,
      question = pin.question or "",
      saved = pin.saved == true,
      addedAt = pin.addedAt or os.time(),
    }
  end
  return {
    version = 1,
    active = is_active ~= false,
    pins = list,
  }
end

-- Merge metadata.companion into a full metadata object without touching other keys.
function M.merge_metadata(current, pins, is_active)
  local merged = {}
  if type(current) == "table" then
    for key, value in pairs(current) do
      merged[key] = value
    end
  end
  merged.companion = M.companion_metadata(pins, is_active)
  return merged
end

local function enqueue(session_id, job)
  local q = queues[session_id]
  if not q then
    q = { jobs = {}, busy = false }
    queues[session_id] = q
  end
  q.jobs[#q.jobs + 1] = job
  if q.busy then
    return
  end
  q.busy = true
  local function run_next()
    local next_job = table.remove(q.jobs, 1)
    if not next_job then
      q.busy = false
      if #q.jobs == 0 then
        queues[session_id] = nil
      end
      return
    end
    next_job(run_next)
  end
  run_next()
end

-- Serialized read-merge-write of metadata.companion for one session.
-- build_pins(server_pins, session) returns the pins array to write, or nil to skip
-- the PATCH. cb(err, merged_metadata, session).
function M.write(service, session_id, build_pins, cb)
  pending[session_id] = (pending[session_id] or 0) + 1
  enqueue(session_id, function(done)
    local finished = false
    local function finish(err, merged, session)
      if finished then
        return
      end
      finished = true
      pending[session_id] = math.max(0, (pending[session_id] or 1) - 1)
      if cb then
        cb(err, merged, session)
      end
      done()
    end
    local base = "/api/session/" .. util.url_encode(session_id)
    http.request(service, "GET", base, nil, function(err, res)
      if err then
        finish(err)
        return
      end
      local session = res.json and res.json.data
      if type(session) ~= "table" then
        finish(errors.new("invalid_response", "OpenCode returned an invalid session"))
        return
      end
      local desired = build_pins(M.normalize(session.metadata), session)
      if desired == nil then
        finish(nil, nil, session)
        return
      end
      local merged = M.merge_metadata(session.metadata, desired, true)
      http.request(service, "PATCH", base, { metadata = merged }, function(perr)
        if perr then
          finish(perr)
          return
        end
        finish(nil, merged, session)
      end)
    end)
  end)
end

-- Append a pin to any session unless that message is already pinned.
function M.append(service, session_id, pin, cb)
  M.write(service, session_id, function(server_pins)
    for _, existing in ipairs(server_pins) do
      if existing.messageID == pin.messageID then
        return nil
      end
    end
    local list = {}
    for _, existing in ipairs(server_pins) do
      list[#list + 1] = existing
    end
    list[#list + 1] = {
      pinID = pin.pinID or M.next_id(list),
      messageID = pin.messageID,
      question = pin.question or "",
      saved = pin.saved == true,
      addedAt = pin.addedAt or os.time(),
    }
    return list
  end, function(err, _merged, _session)
    cb(err)
  end)
end

-- Answer text for a pin, loaded from its message and cached on the pin record.
function M.answer(service, session_id, pin, cb)
  if pin.answer then
    cb(nil, pin.answer)
    return
  end
  messages.answer(service, session_id, pin.messageID, function(err, text)
    if err then
      cb(err)
      return
    end
    if text == "" then
      cb(errors.new("empty_message", "The pinned message has no text"))
      return
    end
    pin.answer = text
    pin.loaded = true
    cb(nil, text)
  end)
end

return M
