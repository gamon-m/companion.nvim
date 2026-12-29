-- Discover and authenticate the local OpenCode background service.
--
-- `opencode api get /api/info` starts a service when none is running, but reuses
-- a running service even when its version differs from the CLI. The plugin keeps
-- using that service; notification policy lives in the controller.

local config = require("companion.config")
local errors = require("companion.errors")
local http = require("companion.opencode.http")
local util = require("companion.util")

local M = {}

local cached = nil
local waiters = {}
local busy = false
local cli_version_cached = nil
local state_dir_cached = nil

local function opencode_bin()
  return config.get().bin.opencode
end

function M.reset()
  cached = nil
  waiters = {}
  busy = false
  cli_version_cached = nil
  state_dir_cached = nil
end

function M.current()
  return cached
end

function M.default_state_dir()
  local home = vim.env.HOME or vim.env.USERPROFILE or ""
  local base = vim.env.XDG_STATE_HOME
  if not base or base == "" then
    base = vim.fs.joinpath(home, ".local", "state")
  end
  return vim.fs.joinpath(base, "opencode")
end

local function finish(err, svc)
  local list = waiters
  waiters = {}
  busy = false
  for _, cb in ipairs(list) do
    pcall(cb, err, svc)
  end
end

local function resolve_state_dir(cb)
  if state_dir_cached then
    cb(state_dir_cached)
    return
  end
  util.run({ opencode_bin(), "debug", "paths", "state" }, { timeout = 5000 }, function(res)
    if not res.timed_out and not res.spawn_error and res.code == 0 then
      local dir = util.trim(res.stdout)
      if dir ~= "" then
        state_dir_cached = dir
      end
    end
    if not state_dir_cached then
      state_dir_cached = M.default_state_dir()
    end
    cb(state_dir_cached)
  end)
end

local function resolve_cli_version(cb)
  if cli_version_cached then
    cb(cli_version_cached)
    return
  end
  util.run({ opencode_bin(), "--version" }, { timeout = 5000 }, function(res)
    if not res.timed_out and not res.spawn_error and res.code == 0 then
      local out = util.trim(res.stdout)
      out = out:gsub("^opencode%s+", ""):gsub("^v", "")
      if out ~= "" then
        cli_version_cached = out
      end
    end
    cb(cli_version_cached)
  end)
end

local function bootstrap(cb)
  if vim.fn.executable(opencode_bin()) ~= 1 then
    cb(errors.new("missing_binary", "Missing `opencode` binary on PATH. Install OpenCode to use companion."))
    return
  end
  resolve_cli_version(function(cli_version)
    util.run({ opencode_bin(), "api", "get", "/api/info" }, { timeout = 60000 }, function(res)
      if res.spawn_error or res.timed_out or res.code ~= 0 then
        local detail = util.trim((res.stderr or "") .. " " .. (res.stdout or ""))
        if res.spawn_error then
          cb(errors.new("service", "Could not run `" .. opencode_bin() .. "`: " .. tostring(res.stderr)))
        elseif res.timed_out then
          cb(errors.new("timeout", "OpenCode service did not respond in time"))
        else
          cb(errors.new(
            "service",
            "OpenCode service bootstrap failed" .. (detail ~= "" and (": " .. detail) or (" (exit " .. tostring(res.code) .. ")"))
          ))
        end
        return
      end
      resolve_state_dir(function(dir)
        local path = vim.fs.joinpath(dir, "service.json")
        local raw = util.read_file(path)
        if not raw then
          cb(errors.new("service", "OpenCode service state file is missing: " .. path))
          return
        end
        local state = util.decode(raw)
        if type(state) ~= "table" or type(state.url) ~= "string" or type(state.password) ~= "string" then
          cb(errors.new("service", "OpenCode service state file is invalid: " .. path))
          return
        end
        local probe = { url = state.url, password = state.password }
        http.request(probe, "GET", "/api/info", nil, function(err, resp)
          if err then
            cb(errors.new("service", "OpenCode service is not ready: " .. errors.message(err), { status = err.status }))
            return
          end
          local info = resp and resp.json
          if type(info) ~= "table" or type(info.version) ~= "string" then
            cb(errors.new("service", "OpenCode service returned an unexpected /api/info response"))
            return
          end
          local svc = {
            url = state.url,
            password = state.password,
            id = state.id,
            version = info.version,
            pid = info.pid,
            cli_version = cli_version,
            state_dir = dir,
          }
          cached = svc
          cb(nil, svc)
        end, { timeout = 5000 })
      end)
    end)
  end)
end

-- Ensure a service is available. Concurrent callers share one bootstrap.
-- cb(err, service)
function M.ensure(cb)
  waiters[#waiters + 1] = cb
  if busy then
    return
  end
  busy = true
  if cached then
    local probe = cached
    http.request(cached, "GET", "/api/info", nil, function(err, resp)
      local info = resp and resp.json
      if not err and type(info) == "table" and info.version == probe.version and info.pid == probe.pid then
        finish(nil, cached)
      else
        cached = nil
        bootstrap(finish)
      end
    end, { timeout = 2500 })
  else
    bootstrap(finish)
  end
end

return M
