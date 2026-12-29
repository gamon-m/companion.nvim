-- Choice forms: list pending, reply, cancel and interrupt.

local http = require("companion.opencode.http")
local util = require("companion.util")

local M = {}

local function base(sid)
  return "/api/session/" .. util.url_encode(sid) .. "/form"
end

function M.list(service, sid, cb)
  http.request(service, "GET", base(sid), nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data or {})
  end)
end

function M.get(service, sid, form_id, cb)
  http.request(service, "GET", base(sid) .. "/" .. util.url_encode(form_id), nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data)
  end)
end

function M.reply(service, sid, form_id, answer, cb)
  local path = base(sid) .. "/" .. util.url_encode(form_id) .. "/reply"
  http.request(service, "POST", path, { answer = answer }, function(err)
    cb(err)
  end)
end

function M.cancel(service, sid, form_id, message, cb)
  local path = base(sid) .. "/" .. util.url_encode(form_id) .. "?message=" .. util.url_encode(message or "Interrupted by user")
  http.request(service, "DELETE", path, nil, function(err)
    cb(err)
  end)
end

function M.interrupt(service, sid, cb)
  local path = "/api/session/" .. util.url_encode(sid) .. "/interrupt"
  http.request(service, "POST", path, nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json)
  end)
end

return M
