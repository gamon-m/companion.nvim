-- SSE event stream: subscribe, dispatch, reconnect with backoff.
-- Events are live-only, so subscribers resync through REST after a reconnect.

local http = require("companion.opencode.http")

local uv = vim.uv or vim.loop

local M = {}

local subscribers = {}
local stream = nil
local current_service = nil
local refresh_service = nil
local stopping = true
local reconnect_timer = nil
local backoff = 500
local min_backoff = 500
local max_backoff = 10000
local connected = false

local function dispatch(event)
  local list = {}
  for i, fn in ipairs(subscribers) do
    list[i] = fn
  end
  for _, fn in ipairs(list) do
    local ok, err = pcall(fn, event)
    if not ok then
      vim.schedule(function()
        vim.notify("companion.nvim: event handler failed: " .. tostring(err), vim.log.levels.ERROR)
      end)
    end
  end
end

function M.subscribe(fn)
  subscribers[#subscribers + 1] = fn
  return function()
    for i = #subscribers, 1, -1 do
      if subscribers[i] == fn then
        table.remove(subscribers, i)
      end
    end
  end
end

local function same_service(a, b)
  if not a or not b then
    return false
  end
  return a.url == b.url and a.password == b.password
end

local function close_timer()
  if reconnect_timer then
    pcall(reconnect_timer.stop, reconnect_timer)
    pcall(reconnect_timer.close, reconnect_timer)
    reconnect_timer = nil
  end
end

local connect
local reconnect

local function schedule_reconnect()
  if stopping then
    return
  end
  close_timer()
  local delay = backoff
  backoff = math.min(backoff * 2, max_backoff)
  reconnect_timer = uv.new_timer()
  reconnect_timer:start(delay, 0, vim.schedule_wrap(function()
    close_timer()
    if not stopping then
      reconnect()
    end
  end))
end

reconnect = function()
  if stopping then
    return
  end
  if not refresh_service then
    connect()
    return
  end
  refresh_service(function(err, svc)
    if stopping then
      return
    end
    if not err and svc then
      current_service = svc
      connect()
    else
      schedule_reconnect()
    end
  end)
end

local function on_stream_event(event)
  if event.type == "server.connected" then
    connected = true
    backoff = min_backoff
  end
  dispatch(event)
end

local function on_stream_exit()
  stream = nil
  connected = false
  if stopping then
    return
  end
  dispatch({ type = "companion.disconnected", data = {} })
  schedule_reconnect()
end

connect = function()
  if stopping or stream or not current_service then
    return
  end
  stream = http.start_sse(current_service, {
    on_event = on_stream_event,
    on_exit = on_stream_exit,
  })
end

-- Start or reuse the stream for this service. Restarts if the service changed.
-- opts.refresh: function(cb) that resolves a fresh service before reconnect.
function M.ensure(service, opts)
  if not service then
    return
  end
  if stream and same_service(current_service, service) then
    stopping = false
    return
  end
  if stream then
    stream.stop()
    stream = nil
  end
  close_timer()
  stopping = false
  connected = false
  backoff = min_backoff
  current_service = service
  refresh_service = opts and opts.refresh or nil
  connect()
end

function M.stop()
  stopping = true
  close_timer()
  if stream then
    stream.stop()
    stream = nil
  end
  connected = false
  current_service = nil
  refresh_service = nil
end

function M.is_connected()
  return connected
end

function M.is_running()
  return stream ~= nil
end

return M
