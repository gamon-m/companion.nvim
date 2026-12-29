-- Message history: fetch, extract final answers and build history entries.

local http = require("companion.opencode.http")
local util = require("companion.util")

local M = {}

local PAGE = 100
local MAX_PAGES = 50
local answer_cache = {}

function M.text_of(msg)
  local parts = {}
  for _, part in ipairs((msg and msg.content) or {}) do
    if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
      parts[#parts + 1] = part.text
    end
  end
  return table.concat(parts, "\n")
end

function M.tool_calls(msg)
  local calls = {}
  for _, part in ipairs((msg and msg.content) or {}) do
    if part.type == "tool" then
      local state = part.state or {}
      local output = {}
      for _, item in ipairs(state.content or {}) do
        if item.type == "text" and item.text then
          output[#output + 1] = item.text
        end
      end
      calls[#calls + 1] = {
        id = part.id,
        name = part.name,
        status = state.status,
        input = state.input,
        output = table.concat(output, "\n"),
        error = state.error,
      }
    end
  end
  return calls
end

-- Fetch every message in chronological order (oldest first), following cursors.
function M.list(service, sid, cb)
  local all = {}
  local pages = 0

  local function fetch(cursor)
    pages = pages + 1
    local params = { limit = tostring(PAGE) }
    if cursor then
      params.cursor = cursor
    else
      params.order = "asc"
    end
    local path = "/api/session/" .. util.url_encode(sid) .. "/message?" .. util.query(params)
    http.request(service, "GET", path, nil, function(err, res)
      if err then
        cb(err)
        return
      end
      local data = res.json and res.json.data or {}
      for _, msg in ipairs(data) do
        all[#all + 1] = msg
      end
      local next_cursor = res.json and res.json.cursor and res.json.cursor.next
      if next_cursor and #data >= PAGE and pages < MAX_PAGES then
        fetch(next_cursor)
      else
        cb(nil, all, res.json and res.json.cursor)
      end
    end, { timeout = 30000 })
  end

  fetch(nil)
end

function M.get(service, sid, message_id, cb)
  local path = "/api/session/" .. util.url_encode(sid) .. "/message/" .. util.url_encode(message_id)
  http.request(service, "GET", path, nil, function(err, res)
    if err then
      cb(err)
      return
    end
    local msg = res.json and res.json.data
    if type(msg) ~= "table" then
      cb("OpenCode returned an invalid message")
      return
    end
    cb(nil, msg)
  end)
end

-- Final prose of the newest turn: the last assistant message with text
-- content, scanning after the last user message.
function M.final_answer(messages)
  local list = messages or {}
  local last_user = 0
  for i = #list, 1, -1 do
    if list[i].type == "user" then
      last_user = i
      break
    end
  end
  local found = nil
  for i = last_user + 1, #list do
    local msg = list[i]
    if msg.type == "assistant" then
      local text = M.text_of(msg)
      if text ~= "" then
        found = { messageID = msg.id, answer = text, assistant = msg }
      end
    end
  end
  return found
end

-- Every assistant text answer in the session, newest first, with the question
-- that preceded it.
function M.history(messages)
  local entries = {}
  local question = ""
  for _, msg in ipairs(messages or {}) do
    if msg.type == "user" then
      question = msg.text or ""
    elseif msg.type == "assistant" then
      local text = M.text_of(msg)
      if text ~= "" then
        entries[#entries + 1] = {
          messageID = msg.id,
          question = question,
          answer = text,
          time = (msg.time and (msg.time.completed or msg.time.created)) or 0,
        }
      end
    end
  end
  local out = {}
  for i = #entries, 1, -1 do
    out[#out + 1] = entries[i]
  end
  return out
end

function M.cache_answer(sid, message_id, text)
  if not sid or not message_id or not text then
    return
  end
  answer_cache[sid] = answer_cache[sid] or {}
  answer_cache[sid][message_id] = text
end

function M.cached_answer(sid, message_id)
  return answer_cache[sid] and answer_cache[sid][message_id] or nil
end

function M.clear_cache(sid)
  if sid then
    answer_cache[sid] = nil
  else
    answer_cache = {}
  end
end

-- Answer text for a message, from cache or REST.
function M.answer(service, sid, message_id, cb)
  local cached = M.cached_answer(sid, message_id)
  if cached then
    cb(nil, cached)
    return
  end
  M.get(service, sid, message_id, function(err, msg)
    if err then
      cb(err)
      return
    end
    local text = M.text_of(msg)
    if text ~= "" then
      M.cache_answer(sid, message_id, text)
    end
    cb(nil, text, msg)
  end)
end

return M
