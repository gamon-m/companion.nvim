-- Answer history picker: every assistant text answer in the active session,
-- newest first, with preview, open in the main window, pin and save.

local api = vim.api

local app = require("companion.app")
local errors = require("companion.errors")
local float = require("companion.ui.float")
local messages = require("companion.opencode.messages")
local notify = require("companion.ui.notify")
local picker = require("companion.ui.picker")
local pins_file = require("companion.pins_file")
local root_mod = require("companion.root")
local sessions = require("companion.opencode.sessions")

local M = {}

local returns = {} -- win -> saved buffer/view/options while showing an answer

local function find_pin(message_id)
  local active = sessions.current()
  if not active then
    return nil
  end
  for _, pin in ipairs(active.pins or {}) do
    if pin.messageID == message_id then
      return pin
    end
  end
  return nil
end

local function capture_return(win)
  if returns[win] then
    return
  end
  local buf = api.nvim_win_get_buf(win)
  if vim.b[buf].companion_view then
    return
  end
  local view = api.nvim_win_call(win, function()
    return vim.fn.winsaveview()
  end)
  returns[win] = {
    buf = buf,
    view = view,
    wrap = vim.wo[win].wrap,
    linebreak = vim.wo[win].linebreak,
    conceallevel = vim.wo[win].conceallevel,
    winbar = vim.wo[win].winbar or "",
    cursorline = vim.wo[win].cursorline,
  }
end

local function restore_return(win)
  local saved = returns[win]
  if not saved then
    return false
  end
  returns[win] = nil
  if api.nvim_win_is_valid(win) and api.nvim_buf_is_valid(saved.buf) then
    api.nvim_win_set_buf(win, saved.buf)
    api.nvim_win_call(win, function()
      vim.fn.winrestview(saved.view)
    end)
  end
  if api.nvim_win_is_valid(win) then
    vim.wo[win].wrap = saved.wrap
    vim.wo[win].linebreak = saved.linebreak
    vim.wo[win].conceallevel = saved.conceallevel
    vim.wo[win].winbar = saved.winbar
    vim.wo[win].cursorline = saved.cursorline
  end
  return true
end

local function open_answer(root, item)
  local win = float.get_main_win()
  if not win then
    notify.warn("No editor window to open the answer in.")
    return
  end
  capture_return(win)
  local buf = float.make_md_buf(item.answer)
  vim.b[buf].companion_view = true
  vim.b[buf].companion_root = root
  api.nvim_win_set_buf(win, buf)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 0
  vim.wo[win].cursorline = false
  vim.wo[win].winbar = " Agent answer | "
    .. float.truncate(item.question ~= "" and item.question or "(no question)", 40)
    .. " | q back "
  local function back()
    if not api.nvim_win_is_valid(win) then
      return
    end
    if not restore_return(win) then
      notify.warn("No previous buffer to return to.")
    end
  end
  local o = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "q", back, o)
  vim.keymap.set("n", "<Esc>", back, o)
  float.focus(win)
  api.nvim_win_set_cursor(win, { 1, 0 })
end

local function open_picker(active, entries)
  for _, entry in ipairs(entries) do
    messages.cache_answer(active.id, entry.messageID, entry.answer)
    local pin = find_pin(entry.messageID)
    if pin and pin.answer == nil then
      pin.answer = entry.answer
      pin.loaded = true
    end
  end
  local saved_in_file = pins_file.keys(active.root)
  local items = {}
  for _, entry in ipairs(entries) do
    items[#items + 1] = {
      messageID = entry.messageID,
      question = entry.question,
      answer = entry.answer,
      time = entry.time,
      filter_text = entry.question .. "\n" .. entry.answer,
      saved_file = saved_in_file[pins_file.key(entry.question, entry.answer)] == true,
    }
  end
  local function is_saved(item)
    local pin = find_pin(item.messageID)
    return (pin and pin.saved) or item.saved_file or false
  end
  local function is_pinned(item)
    return find_pin(item.messageID) ~= nil
  end
  picker.open({
    title = " History ",
    preview = true,
    preview_title = " Answer preview ",
    items = items,
    footer = " j/k move  Enter open  p pin  s save  / filter  q close ",
    render = function(item, width)
      local mark = "  "
      if is_pinned(item) then
        mark = "* "
      elseif is_saved(item) then
        mark = "+ "
      end
      return mark
        .. float.truncate(item.question ~= "" and item.question or "(no question)", width - 4)
    end,
    preview = function(item)
      return item.answer
    end,
    preview_bar = function(item)
      if not item then
        return ""
      end
      return " "
        .. (is_pinned(item) and "pinned" or "not pinned")
        .. " | "
        .. (is_saved(item) and "saved" or "not saved")
        .. " "
    end,
    on_select = function(item)
      open_answer(active.root, item)
    end,
    on_pin = function(item)
      local existed = is_pinned(item)
      app.add_pin(nil, {
        messageID = item.messageID,
        question = item.question,
        answer = item.answer,
      }, true)
      if existed then
        notify.info("Already pinned; showing it.")
      end
    end,
    on_save = function(item)
      local pin = find_pin(item.messageID)
      if is_saved(item) then
        notify.info("Already saved to PINS.md")
        return
      end
      if pin then
        app.save_pin(pin)
      elseif app.save_entry(active.root, item.question, item.answer) then
        item.saved_file = true
      end
    end,
  })
end

function M.open()
  if picker.is_open() then
    picker.close()
    return
  end
  local main = float.get_main_win()
  local buf = main and api.nvim_win_get_buf(main) or api.nvim_get_current_buf()
  local root = root_mod.for_buf(buf)
  app.with_service(function(svc)
    sessions.load_existing(svc, root, function(err, active)
      if err then
        notify.error(errors.message(err))
        return
      end
      if not active then
        notify.info("No answers yet. Ask something first.")
        return
      end
      messages.list(svc, active.id, function(merr, list)
        if merr then
          notify.error("Could not load history: " .. errors.message(merr))
          return
        end
        local entries = messages.history(list)
        if #entries == 0 then
          notify.info("No answers yet. Ask something first.")
          return
        end
        open_picker(active, entries)
      end)
    end)
  end)
end

return M
