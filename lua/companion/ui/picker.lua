-- Shared list and preview picker.
--
-- Normal-mode keys on the list: j/k or arrows move, Enter selects, p/s call the
-- optional pin/save callbacks, / or i opens the filter input, q or Esc closes.
-- In the filter input: typing filters, arrows or C-j/C-k move, Enter selects,
-- Esc returns to the list.

local api = vim.api

local float = require("companion.ui.float")
local input = require("companion.ui.input")
local notify = require("companion.ui.notify")

local M = {}

local picker = nil

local focus_list
local close_input
local close_cleanup
local render_list
local update_preview
local select_current

focus_list = function()
  if picker and picker.list_win and api.nvim_win_is_valid(picker.list_win) then
    pcall(vim.cmd, "stopinsert")
    api.nvim_set_current_win(picker.list_win)
  end
end

close_input = function()
  local p = picker
  if not p or not p.filter_input then
    return
  end
  local handle = p.filter_input
  p.filter_input = nil
  handle.close()
  focus_list()
end

close_cleanup = function()
  local p = picker
  if not p then
    return
  end
  picker = nil
  if p.filter_input then
    local handle = p.filter_input
    p.filter_input = nil
    handle.close()
  end
  for _, key in ipairs({ "list_win", "prev_win" }) do
    local w = p[key]
    if w and api.nvim_win_is_valid(w) then
      pcall(api.nvim_win_close, w, true)
    end
  end
  for _, key in ipairs({ "list_buf", "prev_buf" }) do
    local b = p[key]
    if b and api.nvim_buf_is_valid(b) then
      pcall(api.nvim_buf_delete, b, { force = true })
    end
  end
  pcall(vim.cmd, "stopinsert")
  if p.return_win and api.nvim_win_is_valid(p.return_win) then
    float.focus(p.return_win)
  end
end

function M.close()
  if picker then
    close_cleanup()
  end
end

function M.is_open()
  return picker ~= nil
end

api.nvim_create_autocmd("WinClosed", {
  callback = function(ev)
    local w = tonumber(ev.match)
    local cur = picker
    if
      cur
      and (
        w == cur.list_win
        or w == cur.prev_win
        or (cur.filter_input and cur.filter_input.win == w)
      )
    then
      vim.schedule(function()
        if picker == cur then
          close_cleanup()
        end
      end)
    end
  end,
})

local function apply_filter()
  local p = picker
  if not p then
    return
  end
  local selected = p.filtered[p.index]
  local query = vim.trim(p.filter or ""):lower()
  local out = {}
  for _, item in ipairs(p.items) do
    local text = (item.filter_text or item.label or ""):lower()
    if query == "" or text:find(query, 1, true) then
      out[#out + 1] = item
    end
  end
  local index = 1
  if selected then
    local found = false
    for i, item in ipairs(out) do
      if item == selected then
        index = i
        found = true
        break
      end
    end
    if not found then
      index = math.max(1, math.min(p.index, math.max(1, #out)))
    end
  end
  p.filtered = out
  p.index = index
end

update_preview = function()
  local p = picker
  if not p or not p.prev_win or not api.nvim_win_is_valid(p.prev_win) then
    return
  end
  local item = p.filtered[p.index]
  local text = ""
  if item and p.opts.preview then
    text = p.opts.preview(item)
  end
  if p.prev_buf and api.nvim_buf_is_valid(p.prev_buf) then
    float.set_buf_lines(p.prev_buf, float.text_lines(text))
  end
  local bar = ""
  if item and p.opts.preview_bar then
    bar = p.opts.preview_bar(item) or ""
  end
  pcall(function()
    vim.wo[p.prev_win].winbar = bar
  end)
  if api.nvim_win_is_valid(p.prev_win) then
    pcall(api.nvim_win_set_cursor, p.prev_win, { 1, 0 })
  end
end

render_list = function()
  local p = picker
  if not p or not p.list_buf or not api.nvim_buf_is_valid(p.list_buf) then
    return
  end
  apply_filter()
  local lines = {}
  for i, item in ipairs(p.filtered) do
    local text = p.opts.render and p.opts.render(item, p.list_w) or (item.label or tostring(item))
    lines[i] = float.truncate(text, p.list_w - 2)
  end
  if #lines == 0 then
    lines = { "  No matches" }
  end
  float.set_buf_lines(p.list_buf, lines)
  if p.list_win and api.nvim_win_is_valid(p.list_win) then
    local row = #p.filtered == 0 and 1 or p.index
    pcall(api.nvim_win_set_cursor, p.list_win, { row, 0 })
  end
  update_preview()
end

local function move(delta)
  local p = picker
  if not p or #p.filtered == 0 then
    return
  end
  p.index = math.max(1, math.min(#p.filtered, p.index + delta))
  if p.list_win and api.nvim_win_is_valid(p.list_win) then
    pcall(api.nvim_win_set_cursor, p.list_win, { p.index, 0 })
  end
  update_preview()
end

local function jump(index)
  local p = picker
  if not p or #p.filtered == 0 then
    return
  end
  p.index = math.max(1, math.min(#p.filtered, index))
  if p.list_win and api.nvim_win_is_valid(p.list_win) then
    pcall(api.nvim_win_set_cursor, p.list_win, { p.index, 0 })
  end
  update_preview()
end

select_current = function()
  local p = picker
  if not p then
    return
  end
  local item = p.filtered[p.index]
  if not item then
    return
  end
  local cb = p.opts.on_select
  close_cleanup()
  if cb then
    local ok, err = pcall(cb, item)
    if not ok then
      notify.error("Picker action failed: " .. tostring(err))
    end
  end
end

local function run_action(cb, item)
  if not cb then
    return
  end
  local ok, err = pcall(cb, item)
  if not ok then
    notify.error("Picker action failed: " .. tostring(err))
  end
end

local function open_filter()
  local p = picker
  if not p then
    return
  end
  if p.filter_input and not p.filter_input.closed and api.nvim_win_is_valid(p.filter_input.win) then
    p.filter_input.focus()
    return
  end
  local row = math.max(0, math.min(vim.o.lines - 4, p.row + p.height + 2))
  p.filter_input = input.open({
    row = row,
    col = p.col1,
    width = p.list_w,
    title = " Filter ",
    title_pos = "left",
    footer = " Enter open   Esc back ",
    footer_pos = "right",
    zindex = 62,
    initial = p.filter or "",
    on_change = function(text)
      if picker ~= p then
        return
      end
      p.filter = text
      render_list()
    end,
    on_submit = function()
      return true
    end,
    on_done = function()
      select_current()
    end,
    on_cancel = function()
      if p.filter_input then
        p.filter_input = nil
      end
      focus_list()
    end,
    keys = {
      ["<Down>"] = function()
        move(1)
      end,
      ["<Up>"] = function()
        move(-1)
      end,
      ["<C-j>"] = function()
        move(1)
      end,
      ["<C-k>"] = function()
        move(-1)
      end,
      ["<C-u>"] = function(h)
        h.set_text("", 0)
        if picker == p then
          p.filter = ""
          render_list()
        end
      end,
    },
  })
end

-- opts: title, items, preview (function(item) -> text), preview_title,
--       render(item, width), preview_bar(item), footer, on_select(item),
--       on_pin(item), on_save(item)
function M.open(opts)
  if picker then
    close_cleanup()
  end
  opts = opts or {}
  local cols, lines = vim.o.columns, vim.o.lines
  local height = math.min(20, math.max(8, lines - 8))
  local list_w, col1, col2, row
  if opts.preview then
    list_w = math.min(42, math.max(26, math.floor(cols * 0.30)))
    local prev_w = math.min(78, cols - list_w - 12)
    local total = list_w + prev_w + 4
    col1 = math.max(0, math.floor((cols - total) / 2))
    col2 = col1 + list_w + 2
    row = math.max(0, math.floor((lines - height - 4) / 2))
  else
    list_w = math.min(78, math.max(44, cols - 16))
    col1 = math.max(0, math.floor((cols - list_w) / 2))
    row = math.max(0, math.floor((lines - height - 5) / 2))
  end

  local p = {
    opts = opts,
    items = opts.items or {},
    filtered = {},
    index = 1,
    filter = "",
    list_w = list_w,
    row = row,
    height = height,
    col1 = col1,
    return_win = float.get_main_win(),
  }
  picker = p

  p.list_buf = float.scratch_buf()
  p.list_win = api.nvim_open_win(p.list_buf, true, {
    relative = "editor",
    row = row,
    col = col1,
    width = list_w,
    height = height,
    border = "rounded",
    title = opts.title or " Select ",
    title_pos = "left",
    footer = opts.footer,
    footer_pos = "center",
    zindex = 60,
  })
  float.list_opts(p.list_win)

  if opts.preview then
    p.prev_buf = float.make_md_buf("")
    p.prev_win = api.nvim_open_win(p.prev_buf, false, {
      relative = "editor",
      row = row,
      col = col2,
      width = math.min(78, cols - list_w - 12),
      height = height,
      border = "rounded",
      title = opts.preview_title or " Preview ",
      title_pos = "left",
      zindex = 60,
    })
    float.md_opts(p.prev_win)
  end

  local o = { buffer = p.list_buf, nowait = true, silent = true }
  vim.keymap.set("n", "j", function()
    move(1)
  end, o)
  vim.keymap.set("n", "<Down>", function()
    move(1)
  end, o)
  vim.keymap.set("n", "k", function()
    move(-1)
  end, o)
  vim.keymap.set("n", "<Up>", function()
    move(-1)
  end, o)
  vim.keymap.set("n", "gg", function()
    jump(1)
  end, o)
  vim.keymap.set("n", "G", function()
    jump(#p.filtered)
  end, o)
  vim.keymap.set("n", "<CR>", select_current, o)
  vim.keymap.set("n", "/", open_filter, o)
  vim.keymap.set("n", "i", open_filter, o)
  vim.keymap.set("n", "q", function()
    close_cleanup()
  end, o)
  vim.keymap.set("n", "<Esc>", function()
    close_cleanup()
  end, o)
  if opts.on_pin then
    vim.keymap.set("n", "p", function()
      local cur = picker
      if not cur then
        return
      end
      local item = cur.filtered[cur.index]
      if not item then
        return
      end
      local cb = cur.opts.on_pin
      close_cleanup()
      run_action(cb, item)
    end, o)
  end
  if opts.on_save then
    vim.keymap.set("n", "s", function()
      local cur = picker
      if not cur then
        return
      end
      local item = cur.filtered[cur.index]
      if item then
        run_action(cur.opts.on_save, item)
        render_list()
      end
    end, o)
  end

  render_list()
  return p
end

function M.refresh()
  if picker then
    render_list()
  end
end

return M
