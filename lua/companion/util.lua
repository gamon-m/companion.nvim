-- Small shared helpers: JSON, paths, base64, URLs and child processes.

local M = {}

local uv = vim.uv or vim.loop

local b64chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function b64_triplet(a, b, c)
  local n = a * 65536 + b * 256 + c
  local c1 = math.floor(n / 262144) % 64
  local c2 = math.floor(n / 4096) % 64
  local c3 = math.floor(n / 64) % 64
  local c4 = n % 64
  return b64chars:sub(c1 + 1, c1 + 1)
    .. b64chars:sub(c2 + 1, c2 + 1)
    .. b64chars:sub(c3 + 1, c3 + 1)
    .. b64chars:sub(c4 + 1, c4 + 1)
end

function M.b64encode(data)
  if vim.base64 and vim.base64.encode then
    return vim.base64.encode(data)
  end
  local out = {}
  local n = #data
  local i = 1
  while i <= n - 2 do
    out[#out + 1] = b64_triplet(data:byte(i, i + 2))
    i = i + 3
  end
  local left = n - i + 1
  if left == 1 then
    local a = data:byte(i)
    out[#out + 1] = b64_triplet(a, 0, 0):sub(1, 2) .. "=="
  elseif left == 2 then
    local a, b = data:byte(i, i + 1)
    out[#out + 1] = b64_triplet(a, b, 0):sub(1, 3) .. "="
  end
  return table.concat(out)
end

function M.trim(s)
  if not s then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.decode(s)
  if type(s) ~= "string" or s == "" then
    return nil
  end
  local ok, value = pcall(vim.json.decode, s)
  if ok then
    return value
  end
  return nil
end

function M.encode(v)
  return vim.json.encode(v)
end

function M.split_lines(text)
  local trimmed = (text or ""):gsub("%s+$", "")
  return vim.split(trimmed, "\n", { plain = true })
end

-- RFC 3986 percent encoding: everything except unreserved characters.
function M.url_encode(s)
  return (tostring(s):gsub("[^A-Za-z0-9%-_%.~]", function(ch)
    return string.format("%%%02X", string.byte(ch))
  end))
end

-- Build a query string from a map. Keys are encoded too, so
-- `["location[directory]"] = dir` becomes `location%5Bdirectory%5D=...`.
function M.query(params)
  local parts = {}
  for key, value in pairs(params) do
    parts[#parts + 1] = M.url_encode(key) .. "=" .. M.url_encode(value)
  end
  table.sort(parts)
  return table.concat(parts, "&")
end

-- file: URL for a local path, optionally with a 1-based inclusive line range.
-- Spaces and non-ASCII bytes are percent-encoded; slashes and the drive colon stay.
function M.file_uri(path, start_line, end_line)
  local abs = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  abs = abs:gsub("\\", "/")
  if abs:sub(1, 1) ~= "/" then
    abs = "/" .. abs
  end
  local encoded = abs:gsub("[^A-Za-z0-9%-_%.~/:]", function(ch)
    return string.format("%%%02X", string.byte(ch))
  end)
  local uri = "file://" .. encoded
  if start_line then
    uri = uri .. string.format("?start=%d&end=%d", start_line, end_line or start_line)
  end
  return uri
end

function M.fs_stat(path)
  return uv.fs_stat(path)
end

function M.file_readable(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == "file"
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

local function ensure_parent(path)
  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" then
    pcall(vim.fn.mkdir, dir, "p")
  end
end

function M.write_file(path, data)
  ensure_parent(path)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

function M.append_file(path, data)
  ensure_parent(path)
  local f = assert(io.open(path, "ab"))
  f:write(data)
  f:close()
end

-- Run a child process and collect stdout/stderr. Calls cb once, scheduled.
-- opts: stdin (string), timeout (ms), cwd, env
-- result: { code, stdout, stderr, timed_out, spawn_error }
function M.run(cmd, opts, cb)
  opts = opts or {}
  local done = false
  local timed_out = false
  local proc
  local timer

  local function finish(result)
    if done then
      return
    end
    done = true
    if timer then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
      timer = nil
    end
    vim.schedule(function()
      cb(result)
    end)
  end

  local ok, p = pcall(vim.system, cmd, {
    stdin = opts.stdin,
    cwd = opts.cwd,
    env = opts.env,
  }, function(obj)
    finish({
      code = obj.code,
      stdout = obj.stdout or "",
      stderr = obj.stderr or "",
      signal = obj.signal,
      timed_out = timed_out,
    })
  end)
  if not ok then
    vim.schedule(function()
      cb({ code = 1, stdout = "", stderr = tostring(p), spawn_error = true, timed_out = false })
    end)
    return { kill = function() end }
  end
  proc = p

  if opts.timeout and opts.timeout > 0 then
    timer = uv.new_timer()
    timer:start(opts.timeout, 0, function()
      if done or timed_out then
        return
      end
      timed_out = true
      pcall(proc.kill, proc, "sigterm")
      -- If the process ignores SIGTERM, report the timeout anyway.
      vim.defer_fn(function()
        if not done then
          finish({
            code = 124,
            stdout = "",
            stderr = "timed out after " .. tostring(opts.timeout) .. " ms",
            timed_out = true,
          })
        end
      end, 300)
    end)
  end

  return {
    kill = function()
      if not done then
        pcall(proc.kill, proc, "sigterm")
      end
    end,
  }
end

-- Blocking sleep for timers in tests or small UI delays.
function M.sleep(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

return M
