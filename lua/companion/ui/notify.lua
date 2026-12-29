-- Notifications with the plugin prefix and one-shot dedupe.

local M = {}

local seen = {}

local function send(level, msg)
  vim.notify("companion.nvim: " .. tostring(msg), level)
end

function M.info(msg)
  send(vim.log.levels.INFO, msg)
end

function M.warn(msg)
  send(vim.log.levels.WARN, msg)
end

function M.error(msg)
  send(vim.log.levels.ERROR, msg)
end

function M.once(key, level, msg)
  if seen[key] then
    return
  end
  seen[key] = true
  send(level, msg)
end

function M.reset()
  seen = {}
end

return M
