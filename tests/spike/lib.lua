-- Shared helpers for the M0 OpenCode V2 spike.
-- Run scripts with: nvim -l tests/spike/run.lua [scenario ...]
-- Uses curl.exe through vim.system and keeps the password out of argv via `curl -K -`.

local M = {}

local script_path = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
M.spike_dir = vim.fs.dirname(script_path)
M.repo_root = vim.fs.dirname(vim.fs.dirname(M.spike_dir))
M.fixtures_dir = vim.fs.joinpath(M.spike_dir, "fixtures")
M.base_tmp = vim.fs.joinpath(vim.env.TEMP or "/tmp", "opencode")
-- A fresh directory per run keeps OpenCode's per-location agent cache from hiding
-- files written after the location was first seen.
M.run_id = os.date("%Y%m%d-%H%M%S")
M.scratch = vim.fs.joinpath(M.base_tmp, "companion-spike-" .. M.run_id)
M.log_dir = vim.fs.joinpath(M.base_tmp, "companion-spike-log")

function M.q(path)
  return "'" .. path:gsub("'", "'\\''") .. "'"
end

function M.exec(cmd, opts)
  opts = opts or {}
  local res = vim.system(cmd, {
    cwd = opts.cwd,
    env = opts.env,
    stdin = opts.stdin,
  }, nil):wait()
  return { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" }
end

function M.decode(s)
  local ok, v = pcall(vim.json.decode, s)
  if ok then
    return v
  end
  return nil, v
end

function M.encode(v)
  return vim.json.encode(v)
end

function M.trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.write_file(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

-- ------------------------------------------------------------ scratch project

local function copy_tree(src, dst)
  for name, kind in vim.fs.dir(src) do
    if name ~= "." and name ~= ".." then
      local s = vim.fs.joinpath(src, name)
      local d = vim.fs.joinpath(dst, name)
      if kind == "directory" then
        copy_tree(s, d)
      else
        M.write_file(d, assert(M.read_file(s)))
      end
    end
  end
end

function M.setup_scratch()
  vim.fn.delete(M.scratch, "rf")
  vim.fn.mkdir(M.scratch, "p")
  local oc = vim.fs.joinpath(M.scratch, ".opencode")
  copy_tree(vim.fs.joinpath(M.repo_root, "opencode", "agents"), vim.fs.joinpath(oc, "agents"))
  copy_tree(vim.fs.joinpath(M.repo_root, "opencode", "skills"), vim.fs.joinpath(oc, "skills"))
  -- Project marker so the scratch project is its own root.
  M.write_file(vim.fs.joinpath(M.scratch, "opencode.json"), "{}\n")
  M.write_file(
    vim.fs.joinpath(M.scratch, "src", "sample.lua"),
    table.concat({
      "local M = {}",
      "",
      "function M.add(a, b)",
      "  return a + b",
      "end",
      "",
      "function M.sub(a, b)",
      "  return a - b",
      "end",
      "",
      "return M",
      "",
    }, "\n")
  )
  M.write_file(vim.fs.joinpath(M.scratch, "README.md"), "# Spike scratch\n")
  M.write_file(vim.fs.joinpath(M.scratch, "PLAN.md"), "# Spike plan\n")
  M.write_file(vim.fs.joinpath(M.scratch, "docs", "note.md"), "# Note\n")
  M.write_file(vim.fs.joinpath(M.scratch, "learning", "concepts.md"), "# Concepts\n")
  M.write_file(vim.fs.joinpath(M.scratch, "learning", "mistakes.md"), "# Mistakes\n")
  M.write_file(vim.fs.joinpath(M.scratch, "learning", "questions.md"), "# Questions\n")
  vim.fn.mkdir(M.log_dir, "p")
end

function M.scratch_file(rel)
  return vim.fs.joinpath(M.scratch, rel)
end

-- file URI for a scratch-relative path, with optional 1-based line range
function M.file_uri(rel, start_line, end_line)
  local abs = M.scratch_file(rel):gsub("\\", "/")
  local uri = "file:///" .. abs
  if start_line then
    uri = uri .. string.format("?start=%d&end=%d", start_line, end_line or start_line)
  end
  return uri
end

-- ------------------------------------------------------------ service discovery

function M.state_dir()
  local r = M.exec({ "opencode", "debug", "paths", "state" })
  assert(r.code == 0, "opencode debug paths state failed: " .. r.stderr)
  return M.trim(r.stdout)
end

function M.read_service()
  local path = vim.fs.joinpath(M.state_dir(), "service.json")
  local raw = assert(M.read_file(path), "missing service.json at " .. path)
  return M.decode(raw)
end

function M.cli_version()
  local r = M.exec({ "opencode", "--version" })
  return (M.trim(r.stdout):gsub("^opencode%s+v?", ""))
end

function M.cli_api_info()
  local r = M.exec({ "opencode", "api", "get", "/api/info" })
  return M.decode(r.stdout), r
end

function M.auth_config(service, headers)
  local lines = {
    'header = "Authorization: Basic '
      .. vim.base64.encode("opencode:" .. service.password)
      .. '"',
  }
  for _, h in ipairs(headers or {}) do
    lines[#lines + 1] = "header = " .. vim.json.encode(h)
  end
  return table.concat(lines, "\n") .. "\n"
end

-- Returns { status, body (string), json (decoded or nil), raw, stderr }
function M.request(service, method, path, body, opts)
  opts = opts or {}
  local args = { "curl.exe", "-sS", "-X", method, "-K", "-", "-w", "\n%{http_code}" }
  local stdin = M.auth_config(service, opts.headers)
  local tmp
  if body ~= nil then
    local payload = type(body) == "string" and body or M.encode(body)
    args[#args + 1] = "-H"
    args[#args + 1] = "Content-Type: application/json"
    tmp = vim.fn.tempname()
    M.write_file(tmp, payload)
    args[#args + 1] = "--data-binary"
    args[#args + 1] = "@" .. tmp
  end
  args[#args + 1] = service.url .. path
  local r = M.exec(args, { stdin = stdin })
  if tmp then
    os.remove(tmp)
  end
  local payload, status = r.stdout:match("^(.-)\r?\n(%d%d%d)\r?\n?$")
  if not status then
    status, payload = "0", r.stdout
  end
  return {
    status = tonumber(status),
    body = payload,
    json = M.decode(payload),
    raw = r.stdout,
    stderr = r.stderr,
    code = r.code,
  }
end

function M.unauth_info(service)
  local r = M.exec({
    "curl.exe",
    "-sS",
    "-w",
    "\n%{http_code}",
    service.url .. "/api/info",
  })
  local payload, status = r.stdout:match("^(.-)\r?\n(%d%d%d)\r?\n?$")
  return { status = tonumber(status), body = payload }
end

function M.url_query(params)
  local parts = {}
  for k, v in pairs(params) do
    parts[#parts + 1] = vim.uri_encode(k, "rfc3986") .. "=" .. vim.uri_encode(tostring(v), "rfc3986")
  end
  table.sort(parts)
  return table.concat(parts, "&")
end

-- ------------------------------------------------------------ SSE collector

function M.start_sse(service)
  local handle = {
    events = {},
    lines = {},
    stderr = {},
    partial = "",
    chunks = {},
    closed = false,
  }
  local cfg = M.auth_config(service, { "Accept: text/event-stream" })
  handle.proc = vim.system({
    "curl.exe",
    "-sN",
    "--no-buffer",
    "-K",
    "-",
    service.url .. "/api/event",
  }, {
    stdin = cfg,
    stdout = function(_, data)
      if data then
        handle.chunks[#handle.chunks + 1] = data
      end
    end,
    stderr = function(_, data)
      if data then
        handle.stderr[#handle.stderr + 1] = data
      end
    end,
  }, function(obj)
    handle.closed = true
    handle.exit_code = obj.code
  end)

  function handle:poll()
    while #self.chunks > 0 do
      local data = table.remove(self.chunks, 1)
      self.partial = self.partial .. data
      while true do
        local idx = self.partial:find("\n", 1, true)
        if not idx then
          break
        end
        local line = self.partial:sub(1, idx - 1):gsub("\r$", "")
        self.partial = self.partial:sub(idx + 1)
        self.lines[#self.lines + 1] = line
        if line:sub(1, 6) == "data: " then
          local ev = M.decode(line:sub(7))
          if ev then
            self.events[#self.events + 1] = ev
          end
        end
      end
    end
  end

  function handle:wait_for(pred, timeout, from)
    local found
    local start = from or 1
    local ok = vim.wait(timeout or 30000, function()
      self:poll()
      for i = start, #self.events do
        local ev = self.events[i]
        if pred(ev) then
          found = ev
          return true
        end
      end
      return false
    end, 50)
    self:poll()
    return ok, found
  end

  function handle:drain(ms)
    vim.wait(ms or 500, function()
      return false
    end, 50)
    self:poll()
  end

  function handle:stop()
    if self.proc and not self.closed then
      pcall(self.proc.kill, self.proc, "sigterm")
    end
    vim.wait(1000, function()
      return self.closed
    end, 25)
    self:poll()
  end

  return handle
end

function M.event_types(events)
  local out = {}
  for _, ev in ipairs(events) do
    out[#out + 1] = ev.type
  end
  return out
end

-- ------------------------------------------------------------ sanitizing

local function sanitize_string(s, service)
  local out = s
  local function rep(needle, replacement)
    if not needle or needle == "" then
      return
    end
    local init = 1
    while true do
      local a, b = out:find(needle, init, true)
      if not a then
        break
      end
      out = out:sub(1, a - 1) .. replacement .. out:sub(b + 1)
      init = a + #replacement
    end
  end
  if service and service.password then
    rep(service.password, "<redacted-password>")
  end
  local scratch_fwd = M.scratch:gsub("\\", "/")
  local scratch_bs = M.scratch:gsub("/", "\\")
  local scratch_double = scratch_bs:gsub("\\", "\\\\")
  rep(scratch_double, "<scratch>")
  rep(scratch_fwd, "<scratch>")
  rep(scratch_bs, "<scratch>")
  local home = vim.fs.normalize(vim.env.USERPROFILE or vim.env.HOME or "")
  if home ~= "" then
    local home_bs = home:gsub("/", "\\")
    local home_fwd = home:gsub("\\", "/")
    local home_double = home_bs:gsub("\\", "\\\\")
    rep(home_double, "<home>")
    rep(home_bs, "<home>")
    rep(home_fwd, "<home>")
    if vim.env.USERPROFILE then
      rep(vim.env.USERPROFILE, "<home>")
    end
  end
  if service and service.url then
    rep(service.url, "http://127.0.0.1:<port>")
  end
  return out
end

function M.sanitize(value, service, key)
  if key == "password" or key == "authorization" then
    return "<redacted>"
  end
  if key == "hostname" then
    return "<hostname>"
  end
  if key == "pid" then
    return 0
  end
  if type(value) == "string" then
    return sanitize_string(value, service)
  end
  if type(value) == "table" then
    local out = {}
    for k, v in pairs(value) do
      out[k] = M.sanitize(v, service, k)
    end
    return out
  end
  return value
end

function M.write_fixture(name, value, service)
  local clean = M.sanitize(value, service)
  local path = vim.fs.joinpath(M.fixtures_dir, name)
  vim.fn.mkdir(M.fixtures_dir, "p")
  M.write_file(path, vim.json.encode(clean) .. "\n")
  return path
end

function M.write_json(path, value)
  M.write_file(path, vim.json.encode(value) .. "\n")
end

-- ------------------------------------------------------------ domain helpers

function M.create_session(service, opts)
  local body = {
    title = opts.title,
    agent = opts.agent or "companion",
    location = { directory = M.scratch },
    metadata = opts.metadata,
  }
  if opts.model then
    body.model = opts.model
  end
  return M.request(service, "POST", "/api/session", body)
end

function M.get_session(service, id)
  local r = M.request(service, "GET", "/api/session/" .. id)
  return r.json and r.json.data, r
end

function M.get_messages(service, id, query)
  local path = "/api/session/" .. id .. "/message"
  if query then
    path = path .. "?" .. query
  end
  local r = M.request(service, "GET", path)
  return r.json and r.json.data, r.json and r.json.cursor, r
end

function M.final_text(assistant)
  local parts = {}
  for _, part in ipairs(assistant.content or {}) do
    if part.type == "text" and part.text and part.text ~= "" then
      parts[#parts + 1] = part.text
    end
  end
  return table.concat(parts, "\n")
end

function M.terminal_pred(session_id)
  return function(ev)
    if ev.data == nil or ev.data.sessionID ~= session_id then
      return false
    end
    return ev.type == "session.execution.succeeded"
      or ev.type == "session.execution.failed"
      or ev.type == "session.execution.interrupted"
      or ev.type == "session.idle"
  end
end

return M
