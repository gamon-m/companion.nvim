-- Top-right pinboard view: renders the active session's pins and delegates
-- state changes to callbacks configured by companion.app.

local api = vim.api

local float = require("companion.ui.float")
local sessions = require("companion.opencode.sessions")

local M = {}

local board = nil -- { win, buf }
local actions = {}

function M.configure(a)
  actions = a or {}
end

local function pins()
  return sessions.pins()
end

local function active()
  return sessions.current()
end

local function board_open()
  return board ~= nil and board.win ~= nil and api.nvim_win_is_valid(board.win)
end

function M.window()
  if board_open() then
    return board.win
  end
  return nil
end

function M.has_pins()
  return #pins() > 0
end

local function back_to_editor()
  local main = float.get_main_win()
  if main then
    float.focus(main)
  end
end

local function close_window()
  if board then
    float.close_win(board.win)
    board = nil
  end
end

function M.close()
  local was_focused = board_open() and api.nvim_get_current_win() == board.win
  close_window()
  if was_focused then
    back_to_editor()
  end
end

function M.leave()
  back_to_editor()
end

function M.focus()
  if board_open() then
    float.focus(board.win)
    return true
  end
  return false
end

api.nvim_create_autocmd("WinClosed", {
  group = api.nvim_create_augroup("companion_pinboard", { clear = true }),
  callback = function(ev)
    if board and board.win == tonumber(ev.match) then
      board = nil
    end
  end,
})

local render

local function load_pin_answer(pin)
  if pin._loading or not actions.load_answer then
    return
  end
  pin._loading = true
  actions.load_answer(pin, function(err)
    pin._loading = false
    if err then
      if actions.drop then
        actions.drop(pin)
      end
      if #pins() == 0 then
        close_window()
        back_to_editor()
      else
        render()
      end
      return
    end
    render()
  end)
end

render = function()
  if not board_open() then
    return
  end
  local a = active()
  local list = pins()
  if not a or #list == 0 then
    close_window()
    back_to_editor()
    return
  end
  a.pin_index = math.max(1, math.min(a.pin_index or 1, #list))
  local pin = list[a.pin_index]
  local status = pin.saved and "saved to PINS.md" or "not saved"
  local lines = {
    string.format("> **Pin %d of %d**  |  %s", a.pin_index, #list, status),
    "> " .. (pin.question ~= "" and pin.question or "(no question)"),
    "",
  }
  if pin.answer == nil then
    lines[#lines + 1] = "Loading..."
    float.set_buf_lines(board.buf, lines)
    api.nvim_win_set_cursor(board.win, { 1, 0 })
    load_pin_answer(pin)
    return
  end
  for _, line in ipairs(float.text_lines(pin.answer)) do
    lines[#lines + 1] = line
  end
  float.set_buf_lines(board.buf, lines)
  api.nvim_win_set_cursor(board.win, { 1, 0 })
end

local function switch(delta)
  local a = active()
  local list = pins()
  if not a or #list == 0 then
    return
  end
  a.pin_index = ((math.max(1, a.pin_index or 1) - 1 + delta) % #list) + 1
  render()
end

local function unpin_current()
  local a = active()
  local cur = pins()
  if not a or #cur == 0 then
    return
  end
  local pin = cur[a.pin_index or 1]
  if not pin then
    return
  end
  local remaining = actions.unpin and actions.unpin(pin) or 0
  if remaining == 0 then
    close_window()
    back_to_editor()
  else
    render()
  end
end

local function save_current()
  local a = active()
  local cur = pins()
  if not a or #cur == 0 then
    return
  end
  local pin = cur[a.pin_index or 1]
  if pin and actions.save then
    actions.save(pin)
  end
end

-- Show (or re-focus) the board. Does nothing without pins.
function M.show(focus)
  local a = active()
  local list = pins()
  if not a or #list == 0 then
    return nil
  end
  if not board_open() then
    local cols, lines = vim.o.columns, vim.o.lines
    local width = math.min(56, math.max(34, math.floor(cols * 0.40)))
    local height = math.min(24, math.max(8, lines - 6))
    local buf = float.scratch_buf()
    vim.bo[buf].filetype = "markdown"
    local win = api.nvim_open_win(buf, focus ~= false, {
      relative = "editor",
      row = 1,
      col = math.max(0, cols - width - 3),
      width = width,
      height = height,
      border = "rounded",
      title = " Pinned ",
      title_pos = "left",
      footer = " [ ] prev/next  x unpin  s save  q close ",
      footer_pos = "center",
      zindex = 55,
    })
    float.md_opts(win)
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    board = { win = win, buf = buf }

    local function close_board()
      close_window()
      back_to_editor()
    end
    local o = { buffer = buf, nowait = true, silent = true }
    vim.keymap.set("n", "q", close_board, o)
    vim.keymap.set("n", "<Esc>", close_board, o)
    vim.keymap.set("n", "]", function()
      switch(1)
    end, o)
    vim.keymap.set("n", "[", function()
      switch(-1)
    end, o)
    vim.keymap.set("n", "s", save_current, o)
    vim.keymap.set("n", "x", unpin_current, o)
  end
  render()
  if focus and board_open() then
    float.focus(board.win)
  end
  return board
end

function M.refresh()
  if not board_open() then
    return
  end
  if #pins() == 0 then
    close_window()
    return
  end
  render()
end

-- Navigation wrappers for <C-h/j/k/l>. fallback(dir) runs the original mapping.
function M.navigate(dir, fallback)
  local cur = api.nvim_get_current_win()
  local pbwin = M.window()
  if pbwin and cur == pbwin then
    if dir == "h" or dir == "j" then
      back_to_editor()
    end
    return
  end
  -- The board is a float, so wincmd cannot reach it. From any normal editor
  -- window, up or right focuses the board when pins exist (reopening it if it
  -- was closed). Other directions run the saved mapping.
  if (dir == "k" or dir == "l") and not float.is_float(cur) and M.has_pins() then
    M.show(true)
    return
  end
  fallback(dir)
end

return M
