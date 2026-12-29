-- Options and defaults for companion.nvim.

local M = {}

local is_windows = (vim.fn.has("win32") == 1)

M.defaults = {
  keys = {
    ask = "<leader>ia",
    pinboard = "<leader>ip",
    pins = "<leader>iP",
    history = "<leader>ih",
  },
  -- Wrap <C-h/j/k/l> so they jump between the editor and an open pinboard.
  pinboard_nav = true,
  agents = {
    action = "companion",
    question = "companion-ask",
  },
  bin = {
    opencode = "opencode",
    curl = is_windows and "curl.exe" or "curl",
  },
  -- Optional override for the project session map file.
  state_file = nil,
}

local options = vim.deepcopy(M.defaults)

local function merge(base, override)
  local out = vim.deepcopy(base)
  if type(override) ~= "table" then
    return out
  end
  for key, value in pairs(override) do
    if type(value) == "table" and type(out[key]) == "table" then
      out[key] = merge(out[key], value)
    else
      out[key] = value
    end
  end
  return out
end

function M.setup(opts)
  options = merge(M.defaults, opts or {})
  return options
end

function M.get()
  return options
end

function M.reset()
  options = vim.deepcopy(M.defaults)
end

return M
