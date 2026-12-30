-- Shared one-line floating input used by the ask box, choice forms and picker filter.

local api = vim.api

local float = require("companion.ui.float")

local M = {}

local function close_handle(h)
  if h.closed then
    return
  end
  h.closed = true
  pcall(vim.cmd, "stopinsert")
  float.close_win(h.win)
  float.delete_buf(h.buf)
end

-- opts:
--   row, col, width, title, footer, title_pos, footer_pos, zindex, initial
--   insert = false to skip insert mode
--   on_change(text)
--   on_submit(text, h) -> return false to keep the input open
--   on_done(text, h)   after the input closed on submit
--   on_cancel(h)       after the input closed on Esc
--   keys = { ["<CR>"] = fn, ... } to override default key handlers
function M.open(opts)
  opts = opts or {}
  local buf = float.scratch_buf()
  local initial = opts.initial or ""
  api.nvim_buf_set_lines(buf, 0, -1, false, { initial })
  local win = api.nvim_open_win(buf, opts.enter ~= false, {
    relative = opts.relative or "editor",
    row = opts.row or 0,
    col = opts.col or 0,
    width = opts.width or 60,
    height = 1,
    style = opts.style or "minimal",
    border = opts.border or "rounded",
    title = opts.title,
    title_pos = opts.title_pos or "left",
    footer = opts.footer,
    footer_pos = opts.footer_pos or "right",
    zindex = opts.zindex or 65,
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false

  local h = { win = win, buf = buf, closed = false }

  function h:get_text()
    if not api.nvim_buf_is_valid(buf) then
      return ""
    end
    -- Join every line: a multi-line paste in the one-line window must still
    -- submit whole, flattened with spaces.
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    return table.concat(lines, " ")
  end

  function h:set_text(text, cursor)
    if not api.nvim_buf_is_valid(buf) then
      return
    end
    text = text or ""
    api.nvim_buf_set_lines(buf, 0, -1, false, { text })
    if api.nvim_win_is_valid(win) then
      pcall(api.nvim_win_set_cursor, win, { 1, cursor or #text })
    end
  end

  function h:close()
    close_handle(h)
  end

  function h:focus()
    if not h.closed and api.nvim_win_is_valid(win) then
      api.nvim_set_current_win(win)
      if opts.insert ~= false then
        vim.cmd("startinsert!")
      end
    end
  end

  local function cancel()
    if h.closed then
      return
    end
    close_handle(h)
    if opts.on_cancel then
      opts.on_cancel(h)
    end
  end

  local function submit()
    if h.closed then
      return
    end
    local text = h:get_text()
    if opts.on_submit then
      local keep_open = opts.on_submit(text, h)
      if keep_open == false then
        return
      end
    end
    close_handle(h)
    if opts.on_done then
      opts.on_done(text, h)
    end
  end

  h.cancel = cancel
  h.submit = submit

  local mappings = vim.tbl_extend("force", {
    ["<CR>"] = submit,
    ["<Esc>"] = cancel,
    ["<C-c>"] = cancel,
  }, opts.keys or {})
  for _, mode in ipairs({ "n", "i" }) do
    for lhs, fn in pairs(mappings) do
      vim.keymap.set(mode, lhs, function()
        if not h.closed then
          fn(h)
        end
      end, { buffer = buf, nowait = true, silent = true })
    end
  end

  if opts.on_change then
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      buffer = buf,
      callback = function()
        if not h.closed then
          opts.on_change(h:get_text())
        end
      end,
    })
  end

  vim.schedule(function()
    if not h.closed and api.nvim_win_is_valid(win) then
      api.nvim_set_current_win(win)
      pcall(api.nvim_win_set_cursor, win, { 1, #h:get_text() })
      if opts.insert ~= false then
        vim.cmd("startinsert!")
      end
    end
  end)
  return h
end

return M
