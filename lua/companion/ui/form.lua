-- Choice form dialog view: one centered dialog per field, free-type input.
-- Queueing, reconnect sync and form HTTP calls live in companion.app.

local api = vim.api

local float = require("companion.ui.float")
local form_model = require("companion.form_model")
local input = require("companion.ui.input")
local notify = require("companion.ui.notify")

local M = {}

local state = nil
local FOOTER = " j/k move   Enter choose   1-9 pick   Esc interrupt "

local render_field
local open_field_input
local submit_form
local enter_field

local function close_view(s)
  if not s then
    return
  end
  s.done = true
  if s.input then
    local inp = s.input
    s.input = nil
    inp:close()
  end
  if s.ui then
    float.close_win(s.ui.win)
    float.delete_buf(s.ui.buf)
    s.ui = nil
  end
end

local function record_answer(value)
  local s = state
  if not s then
    return
  end
  local field = s.form.fields[s.pos]
  s.answers[field.key] = value
  local nxt = form_model.next_field(s.form.fields, s.pos, s.answers)
  if nxt then
    s.pos = nxt
    enter_field(nxt)
  else
    submit_form()
  end
end

open_field_input = function(field, on_text)
  local s = state
  if not s or s.busy then
    return
  end
  if s.input and not s.input.closed and api.nvim_win_is_valid(s.input.win) then
    s.input.focus()
    return
  end
  local cols, lines_total = vim.o.columns, vim.o.lines
  local width = math.min(72, cols - 8)
  local validated
  local handle = input.open({
    row = math.max(0, math.floor(lines_total * 0.45)),
    col = math.max(0, math.floor((cols - width) / 2)),
    width = width,
    title = " Your answer ",
    title_pos = "left",
    footer = " Enter send   Esc back ",
    footer_pos = "right",
    zindex = 70,
    on_submit = function(text)
      local value, err = form_model.validate_input(field, text)
      if err then
        notify.info(err)
        return false
      end
      validated = value
      return true
    end,
    on_done = function()
      if state ~= s then
        return
      end
      s.input = nil
      if s.ui and s.ui.win and api.nvim_win_is_valid(s.ui.win) then
        float.focus(s.ui.win)
      end
      if on_text then
        on_text(validated)
      else
        record_answer(validated)
      end
    end,
    on_cancel = function()
      if s.input == handle then
        s.input = nil
      end
      if state == s and s.ui and s.ui.win and api.nvim_win_is_valid(s.ui.win) then
        float.focus(s.ui.win)
      end
    end,
  })
  s.input = handle
end

local function move(delta)
  local s = state
  if not s or s.busy or not s.options or #s.options == 0 then
    return
  end
  s.sel = math.max(1, math.min(#s.options, (s.sel or 1) + delta))
  render_field()
end

local function choose(index)
  local s = state
  if not s or s.busy or s.done then
    return
  end
  local field = s.form.fields[s.pos]
  if form_model.needs_input(field) then
    open_field_input(field, nil)
    return
  end
  local option = s.options and s.options[index]
  if not option then
    return
  end
  s.sel = index
  if field.type == "multiselect" then
    if option.sentinel == "done" then
      local values = form_model.collect_multiselect(s.options, s.checked)
      local need = field.minItems or 0
      if #values < need then
        notify.info("Select at least " .. tostring(need) .. " option(s).")
        return
      end
      record_answer(values)
    elseif option.opens_input then
      open_field_input(field, function(text)
        if not state then
          return
        end
        table.insert(state.multi_custom, text)
        state.checked[text] = true
        render_field()
      end)
    else
      s.checked[option.value] = not s.checked[option.value]
      render_field()
    end
    return
  end
  if option.custom then
    open_field_input(field, nil)
    return
  end
  record_answer(option.value)
end

local function ensure_dialog(s)
  if s.ui and api.nvim_win_is_valid(s.ui.win) then
    return
  end
  local buf = float.scratch_buf()
  vim.bo[buf].filetype = "markdown"
  local win = float.centered_float(buf, math.min(76, vim.o.columns - 8), 4, {
    enter = true,
    title = " Agent question ",
    title_pos = "center",
    footer = FOOTER,
    footer_pos = "center",
    zindex = 66,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 0
  vim.wo[win].cursorline = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  s.ui = { win = win, buf = buf, ns = api.nvim_create_namespace("companion_form") }
  local o = { buffer = buf, nowait = true, silent = true }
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
  vim.keymap.set("n", "<CR>", function()
    choose(state and state.sel)
  end, o)
  for i = 1, 9 do
    vim.keymap.set("n", tostring(i), function()
      choose(i)
    end, o)
  end
  local function interrupt()
    if state ~= s or s.busy or s.done then
      return
    end
    if s.callbacks.on_interrupt then
      s.callbacks.on_interrupt(s.form)
    end
  end
  vim.keymap.set("n", "<Esc>", interrupt, o)
  vim.keymap.set("n", "<C-c>", interrupt, o)
end

render_field = function()
  local s = state
  if not s then
    return
  end
  local field = s.form.fields[s.pos]
  ensure_dialog(s)

  local cols, lines_total = vim.o.columns, vim.o.lines
  local width = math.min(76, cols - 8)
  local inner = width - 2
  local lines = {}
  local function add_wrapped(text)
    for _, line in ipairs(form_model.wrap_text(text, inner)) do
      lines[#lines + 1] = line
    end
  end
  if field.title and field.title ~= "" and field.title ~= field.description then
    add_wrapped(field.title)
  end
  if field.description and field.description ~= "" then
    add_wrapped(field.description)
  end
  if #lines > 0 then
    lines[#lines + 1] = ""
  end
  s.options = form_model.build_options(field, s.multi_custom)
  s.rows = {}
  if form_model.needs_input(field) then
    lines[#lines + 1] = "Type your answer in the box below."
  else
    local multi = field.type == "multiselect"
    for i, option in ipairs(s.options) do
      local row = #lines + 1
      local marker = s.sel == i and ">" or " "
      local label
      if option.sentinel == "done" then
        label = string.format("%s %d. Done", marker, i)
      elseif multi then
        label = string.format(
          "%s %d. [%s] %s",
          marker,
          i,
          s.checked[option.value] and "x" or " ",
          option.label
        )
      else
        label = string.format("%s %d. %s", marker, i, option.label)
      end
      lines[#lines + 1] = label
      local desc_row = nil
      if option.description and option.description ~= "" then
        desc_row = #lines + 1
        lines[#lines + 1] = "      " .. option.description
      end
      s.rows[i] = { label_row = row, desc_row = desc_row }
      if i < #s.options then
        lines[#lines + 1] = ""
      end
    end
  end
  local height = math.max(1, #lines)
  local max_height = math.max(4, lines_total - 4)
  local shown_height = math.min(height, max_height)
  local number, total = form_model.field_position(s.form, s.pos, s.answers)
  local title = " "
    .. ((s.form.title and s.form.title ~= "") and s.form.title or "Question")
    .. " | "
    .. number
    .. " of "
    .. total
    .. " "
  local row = math.max(0, math.floor((lines_total - shown_height - 3) / 2))
  local col = math.max(0, math.floor((cols - width) / 2))
  if s.ui.buf and api.nvim_buf_is_valid(s.ui.buf) then
    float.set_buf_lines(s.ui.buf, lines)
  end
  if s.ui.win and api.nvim_win_is_valid(s.ui.win) then
    pcall(api.nvim_win_set_config, s.ui.win, {
      relative = "editor",
      row = row,
      col = col,
      width = width,
      height = shown_height,
      title = title,
      title_pos = "center",
      footer = FOOTER,
      footer_pos = "center",
    })
  end
  api.nvim_buf_clear_namespace(s.ui.buf, s.ui.ns, 0, -1)
  local selected = s.rows[s.sel]
  if selected then
    for _, row_index in ipairs({ selected.label_row, selected.desc_row }) do
      if row_index and row_index <= shown_height then
        pcall(api.nvim_buf_set_extmark, s.ui.buf, s.ui.ns, row_index - 1, 0, {
          line_hl_group = "CompanionFormSelected",
        })
      end
    end
    if api.nvim_win_is_valid(s.ui.win) then
      pcall(api.nvim_win_set_cursor, s.ui.win, { math.min(selected.label_row, shown_height), 0 })
    end
  elseif api.nvim_win_is_valid(s.ui.win) then
    pcall(api.nvim_win_set_cursor, s.ui.win, { 1, 0 })
  end
end

submit_form = function()
  local s = state
  if not s or s.busy or s.done then
    return
  end
  s.busy = true
  s.callbacks.on_reply(s.form, s.answers, function(err)
    if state ~= s then
      return
    end
    s.busy = false
    if err then
      render_field()
    end
  end)
end

enter_field = function(pos)
  local s = state
  s.pos = pos
  s.sel = 1
  s.checked = {}
  s.multi_custom = {}
  local field = s.form.fields[pos]
  if field.type == "multiselect" and type(field.default) == "table" then
    for _, v in ipairs(field.default) do
      s.checked[v] = true
    end
  end
  render_field()
  if form_model.needs_input(field) then
    open_field_input(field, nil)
  end
end

-- callbacks: on_reply(form, answers, done(err)), on_interrupt(form)
function M.open(form, callbacks)
  if state then
    M.close()
  end
  state = {
    form = form,
    callbacks = callbacks or {},
    answers = {},
    pos = nil,
    sel = 1,
    options = {},
    rows = {},
    checked = {},
    multi_custom = {},
    ui = nil,
    input = nil,
    busy = false,
    done = false,
  }
  local first = form_model.first_field(form.fields or {}, state.answers)
  if not first then
    submit_form()
    return
  end
  enter_field(first)
end

function M.close()
  local s = state
  if not s then
    return
  end
  state = nil
  close_view(s)
end

function M.is_open()
  return state ~= nil
end

return M
