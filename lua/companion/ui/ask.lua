-- Ask box view: context capture, input widget, question mode and slash menu.

local api = vim.api

local app = require("companion.app")
local commands = require("companion.commands")
local float = require("companion.ui.float")
local input = require("companion.ui.input")
local notify = require("companion.ui.notify")
local root_mod = require("companion.root")
local slash = require("companion.ui.slash")
local util = require("companion.util")

local M = {}

local ask = nil -- { widget, completion, ctx, question_mode, closed }

local function buffer_display_name(name)
  if name == "" then
    return "[No Name]"
  end
  return vim.fn.fnamemodify(name, ":t")
end

local function selection_lines(buf)
  local s = api.nvim_buf_get_mark(buf, "<")
  local e = api.nvim_buf_get_mark(buf, ">")
  if s and e and s[1] > 0 and e[1] > 0 then
    return math.min(s[1], e[1]), math.max(s[1], e[1])
  end
  return nil, nil
end

-- Build the ask context from the main editor window.
function M.context(visual)
  local win = float.get_main_win()
  if not win then
    return nil
  end
  local buf = api.nvim_win_get_buf(win)
  local name = api.nvim_buf_get_name(buf)
  local display = buffer_display_name(name)
  local buftype = vim.bo[buf].buftype
  local ctx = {
    win = win,
    buf = buf,
    root = root_mod.for_buf(buf),
    display_name = display,
    label = display .. " | whole file",
    file = nil,
  }
  local start_line, end_line
  if visual then
    start_line, end_line = selection_lines(buf)
  end
  if name ~= "" and (buftype == nil or buftype == "") then
    local abs = vim.fn.fnamemodify(name, ":p")
    if util.file_readable(abs) then
      if start_line then
        ctx.label = string.format("%s | lines %d-%d", display, start_line, end_line)
        ctx.file = util.file_uri(abs, start_line, end_line)
      else
        ctx.label = display .. " | whole file"
        ctx.file = util.file_uri(abs)
      end
    elseif start_line then
      ctx.label = string.format("%s | lines %d-%d", display, start_line, end_line)
    end
  elseif start_line then
    ctx.label = string.format("%s | lines %d-%d", display, start_line, end_line)
  end
  if start_line then
    ctx.start_line, ctx.end_line = start_line, end_line
  end
  return ctx
end

local function title_for(label, question_mode)
  local mode = question_mode and " (question)" or ""
  return " Ask agent" .. mode .. " | " .. float.truncate(label, 56) .. " "
end

local function read_input(widget)
  local text = util.trim(widget:get_text())
  if text == "" then
    return nil, false
  end
  local question_mode = text:sub(1, 1) == "?"
  if question_mode then
    text = util.trim(text:sub(2))
    if text == "" then
      return nil, true
    end
  end
  return text, question_mode
end

local function set_title(win, label, question_mode)
  if win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_win_set_config, win, {
      title = title_for(label, question_mode),
      title_pos = "left",
    })
  end
end

api.nvim_create_autocmd("WinClosed", {
  group = api.nvim_create_augroup("companion_ask", { clear = true }),
  callback = function(ev)
    local a = ask
    if a and a.widget and a.widget.win == tonumber(ev.match) then
      a.widget.closed = true
      a.closed = true
      ask = nil
      if a.completion then
        a.completion:close()
      end
    end
  end,
})

function M.open(opts)
  opts = opts or {}
  if ask and ask.widget and not ask.widget.closed and api.nvim_win_is_valid(ask.widget.win) then
    ask.widget:focus()
    return ask
  end
  float.track_main_win()
  local ctx = M.context(opts.visual == true)
  if not ctx then
    notify.warn("No editor window to ask from.")
    return nil
  end
  local cols, lines = vim.o.columns, vim.o.lines
  local width = math.min(84, cols - 8)
  local a = { ctx = ctx, question_mode = false, closed = false }
  local widget
  local completion

  local function close()
    if a.closed then
      return
    end
    a.closed = true
    if ask == a then
      ask = nil
    end
    if completion then
      completion:close()
    end
    widget:close()
  end

  local function update_title()
    local qm = widget:get_text():sub(1, 1) == "?"
    if qm ~= a.question_mode then
      a.question_mode = qm
      set_title(widget.win, ctx.label, qm)
    end
  end

  local function submit()
    if a.closed then
      return
    end
    local text, question_mode = read_input(widget)
    if not text then
      if question_mode then
        notify.info("Type a question after ?")
      end
      return
    end
    local action = completion:submit_action(text, question_mode)
    if action.handled then
      return
    end
    if action.command then
      close()
      commands.run(action.command, ctx)
      return
    end
    close()
    app.submit(action.text, action.question_mode, ctx, { skills = action.skills or {} })
  end

  widget = input.open({
    row = math.max(0, math.floor(lines * 0.16)),
    col = math.max(0, math.floor((cols - width) / 2)),
    width = width,
    title = title_for(ctx.label, false),
    title_pos = "left",
    footer = " Enter send   Esc cancel ",
    footer_pos = "right",
    zindex = 65,
    on_change = function()
      update_title()
      if completion then
        completion:update()
      end
    end,
    keys = {
      ["<CR>"] = function()
        local action, id = completion:enter()
        if action == "handled" then
          return
        end
        if action == "command" then
          close()
          commands.run(id, ctx)
          return
        end
        submit()
      end,
      ["<Esc>"] = function()
        if completion:escape() then
          return
        end
        close()
      end,
      ["<Down>"] = function()
        completion:move(1)
      end,
      ["<Up>"] = function()
        completion:move(-1)
      end,
      ["<Tab>"] = function()
        completion:move(1)
      end,
      ["<S-Tab>"] = function()
        completion:move(-1)
      end,
    },
  })
  completion = slash.new(widget, ctx)
  a.widget = widget
  a.completion = completion
  a.read_input = function()
    return read_input(widget)
  end
  a.submit = submit
  a.close = close
  a.cancel = close
  ask = a
  return a
end

function M.cancel()
  if ask then
    ask.close()
  end
end

function M.is_open()
  return ask ~= nil and ask.widget ~= nil and not ask.widget.closed and api.nvim_win_is_valid(ask.widget.win)
end

function M.current()
  return ask
end

return M
