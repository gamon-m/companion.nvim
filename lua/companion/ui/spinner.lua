-- Small bottom-right "thinking" indicator.

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

local current = nil

local function stop_handle(handle)
  if handle.stopped then
    return
  end
  handle.stopped = true
  if handle.timer then
    pcall(handle.timer.stop, handle.timer)
    pcall(handle.timer.close, handle.timer)
    handle.timer = nil
  end
  if handle.win and api.nvim_win_is_valid(handle.win) then
    pcall(api.nvim_win_close, handle.win, true)
  end
  if handle.buf and api.nvim_buf_is_valid(handle.buf) then
    pcall(api.nvim_buf_delete, handle.buf, { force = true })
  end
end

function M.stop()
  if current then
    stop_handle(current)
    current = nil
  end
end

function M.is_running()
  return current ~= nil and not current.stopped
end

-- Start the spinner (replacing any previous one). Returns a stop function.
function M.start()
  M.stop()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, { " | thinking" })
  local cols, lines = vim.o.columns, vim.o.lines
  local win = api.nvim_open_win(buf, false, {
    relative = "editor",
    anchor = "SE",
    row = lines - 2,
    col = cols - 2,
    width = 14,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " agent ",
    title_pos = "left",
    focusable = false,
    zindex = 70,
  })
  local handle = { win = win, buf = buf, stopped = false }
  local frames = { "|", "/", "-", "\\" }
  local i = 1
  handle.timer = uv.new_timer()
  handle.timer:start(0, 90, vim.schedule_wrap(function()
    if handle.stopped or not api.nvim_buf_is_valid(buf) then
      return
    end
    i = i % #frames + 1
    pcall(api.nvim_buf_set_lines, buf, 0, -1, false, { " " .. frames[i] .. " thinking" })
  end))
  current = handle
  return function()
    if current == handle then
      current = nil
    end
    stop_handle(handle)
  end
end

return M
