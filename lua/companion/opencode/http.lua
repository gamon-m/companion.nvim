-- curl-based transport for the OpenCode V2 HTTP API (JSON calls and SSE).
-- Auth headers travel on stdin via `curl -K -`, so the password is never in argv.

local config = require("companion.config")
local errors = require("companion.errors")
local util = require("companion.util")

local M = {}

local function curl_bin()
  return config.get().bin.curl
end

function M.auth_config(service, extra_headers)
  local lines = {
    'header = "Authorization: Basic '
      .. util.b64encode("opencode:" .. (service.password or ""))
      .. '"',
  }
  for _, header in ipairs(extra_headers or {}) do
    lines[#lines + 1] = "header = " .. vim.json.encode(header)
  end
  return table.concat(lines, "\n") .. "\n"
end

local function parse_status(raw)
  local payload, status = raw:match("^(.-)\r?\n(%d%d%d)\r?\n?$")
  if not status then
    return 0, raw
  end
  return tonumber(status), payload
end

local function http_error_message(status, body, stderr)
  local parsed = util.decode(body)
  if type(parsed) == "table" then
    if type(parsed.message) == "string" and parsed.message ~= "" then
      return parsed.message
    end
    if type(parsed.error) == "table" and type(parsed.error.message) == "string" then
      return parsed.error.message
    end
    if type(parsed.error) == "string" then
      return parsed.error
    end
  end
  if status and status >= 400 then
    local snippet = util.trim(body or "")
    if #snippet > 200 then
      snippet = snippet:sub(1, 200) .. "..."
    end
    if snippet ~= "" then
      return "HTTP " .. tostring(status) .. ": " .. snippet
    end
    return "HTTP " .. tostring(status)
  end
  local err = util.trim(stderr or "")
  if err ~= "" then
    return err
  end
  return "request failed"
end

-- Async JSON request. cb(err, result) with structured err and
-- result = { status, json, body }.
-- opts: timeout (ms), headers (list of extra header lines)
function M.request(service, method, path, body, cb, opts)
  opts = opts or {}
  local args = {
    curl_bin(),
    "-sS",
    "-X",
    method,
    "-K",
    "-",
    "-w",
    "\n%{http_code}",
  }
  local tmp
  if body ~= nil then
    local payload = type(body) == "string" and body or util.encode(body)
    tmp = vim.fn.tempname()
    util.write_file(tmp, payload)
    args[#args + 1] = "-H"
    args[#args + 1] = "Content-Type: application/json"
    args[#args + 1] = "--data-binary"
    args[#args + 1] = "@" .. tmp
  end
  args[#args + 1] = service.url .. path

  local stdin = M.auth_config(service, opts.headers)
  util.run(args, { stdin = stdin, timeout = opts.timeout or 30000 }, function(res)
    if tmp then
      pcall(os.remove, tmp)
    end
    local status, raw = parse_status(res.stdout or "")
    if res.spawn_error then
      cb(errors.new("spawn", "curl could not start: " .. tostring(res.stderr)), { status = 0, body = raw })
      return
    end
    if res.timed_out then
      cb(errors.new("timeout", "OpenCode request timed out", { status = status }), { status = status, body = raw })
      return
    end
    if status == 0 then
      local reason = util.trim(res.stderr or "")
      if reason == "" then
        reason = "no response"
      end
      cb(
        errors.new("transport", "Cannot reach OpenCode at " .. tostring(service.url) .. " (" .. reason .. ")", {
          status = 0,
        }),
        { status = 0, body = raw, transport = true }
      )
      return
    end
    local result = {
      status = status,
      body = raw,
      json = util.decode(raw),
    }
    if status >= 200 and status < 300 then
      cb(nil, result)
    else
      cb(errors.new("http", http_error_message(status, raw, res.stderr), { status = status }), result)
    end
  end)
end

-- Blocking request used by tests and simple scripts.
function M.request_sync(service, method, path, body, opts)
  local done = false
  local out_err, out_res
  M.request(service, method, path, body, function(err, res)
    out_err, out_res = err, res
    done = true
  end, opts or { timeout = 60000 })
  local timeout = (opts and opts.timeout) or 60000
  if not vim.wait(timeout, function()
    return done
  end, 20) then
    return errors.new("timeout", "OpenCode request timed out"), nil
  end
  return out_err, out_res
end

-- Open the SSE stream. handlers: on_event(event), on_exit(info)
-- Returns a handle with stop() and running().
function M.start_sse(service, handlers)
  local partial = ""
  local frame_event = nil
  local frame_data = {}
  local stopped = false
  local exited = false
  local proc

  local function emit()
    local name = frame_event
    local payload = table.concat(frame_data, "\n")
    frame_event = nil
    frame_data = {}
    if payload == "" then
      return
    end
    local event = util.decode(payload)
    if type(event) ~= "table" then
      return
    end
    if name and event.type == nil then
      event.type = name
    end
    vim.schedule(function()
      if not stopped and handlers.on_event then
        handlers.on_event(event)
      end
    end)
  end

  local function feed(chunk)
    partial = partial .. chunk
    while true do
      local idx = partial:find("\n", 1, true)
      if not idx then
        break
      end
      local line = partial:sub(1, idx - 1):gsub("\r$", "")
      partial = partial:sub(idx + 1)
      if line == "" then
        emit()
      elseif line:sub(1, 1) == ":" then
        -- heartbeat / comment
      elseif line:sub(1, 5) == "data:" then
        frame_data[#frame_data + 1] = line:sub(6):gsub("^ ", "")
      elseif line:sub(1, 6) == "event:" then
        frame_event = util.trim(line:sub(7))
      end
    end
  end

  local args = {
    curl_bin(),
    "-sN",
    "--no-buffer",
    "-K",
    "-",
    service.url .. "/api/event",
  }
  local stdin = M.auth_config(service, { "Accept: text/event-stream" })
  local ok, p = pcall(vim.system, args, {
    stdin = stdin,
    stdout = function(_, data)
      if data then
        feed(data)
      end
    end,
    stderr = function() end,
  }, function(obj)
    exited = true
    local reason = obj.code == 0 and "closed" or ("curl exit " .. tostring(obj.code))
    vim.schedule(function()
      if not stopped and handlers.on_exit then
        handlers.on_exit({ code = obj.code, reason = reason, signal = obj.signal })
      end
    end)
  end)
  if not ok then
    exited = true
    local message = tostring(p)
    vim.schedule(function()
      if not stopped and handlers.on_exit then
        handlers.on_exit({ code = 1, reason = message, spawn_error = true })
      end
    end)
    return {
      stop = function()
        stopped = true
      end,
      running = function()
        return false
      end,
    }
  end
  proc = p

  return {
    stop = function()
      stopped = true
      if proc then
        pcall(proc.kill, proc, "sigterm")
      end
    end,
    running = function()
      return not exited and not stopped
    end,
  }
end

return M
