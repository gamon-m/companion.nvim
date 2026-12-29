-- Project root detection: nearest ancestor with .git, opencode.json or opencode.jsonc,
-- else the cwd.

local util = require("companion.util")

local M = {}

local markers = { ".git", "opencode.json", "opencode.jsonc" }

local function is_dir(path)
  local st = util.fs_stat(path)
  return st ~= nil and st.type == "directory"
end

function M.cwd()
  local cwd = vim.uv.cwd()
  if cwd and cwd ~= "" then
    return vim.fs.normalize(cwd)
  end
  return vim.fs.normalize(vim.fn.getcwd())
end

function M.detect(start)
  local cwd = M.cwd()
  if not start or start == "" then
    return cwd
  end
  local path = vim.fs.normalize(start)
  local st = util.fs_stat(path)
  if st and st.type ~= "directory" then
    path = vim.fs.dirname(path)
  elseif not st then
    -- A path that does not exist yet is treated as a file path when it has a tail.
    if vim.fn.fnamemodify(path, ":e") ~= "" then
      path = vim.fs.dirname(path)
    end
  end
  while path and path ~= "" do
    for _, marker in ipairs(markers) do
      if util.fs_stat(vim.fs.joinpath(path, marker)) then
        return path
      end
    end
    local parent = vim.fs.dirname(path)
    if not parent or parent == path then
      break
    end
    path = parent
  end
  return cwd
end

-- Root for a buffer. Unnamed and special buffers fall back to cwd, unless the
-- buffer carries an explicit companion_root (read-only answer view).
function M.for_buf(buf)
  buf = buf or 0
  if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].companion_root then
    return vim.b[buf].companion_root
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local buftype = vim.bo[buf].buftype
  if name == "" or (buftype ~= nil and buftype ~= "") then
    return M.detect(M.cwd())
  end
  local dir = vim.fs.dirname(vim.fs.normalize(name))
  if not dir or dir == "" then
    return M.detect(M.cwd())
  end
  return M.detect(dir)
end

function M.is_dir(path)
  return is_dir(path)
end

return M
