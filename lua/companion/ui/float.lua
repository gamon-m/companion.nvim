-- Shared window helpers: main editor tracking, centered floats, markdown buffers.

local api = vim.api

local M = {}

M.main_win = nil

local function is_normal_win(win)
  return win
    and api.nvim_win_is_valid(win)
    and api.nvim_win_get_config(win).relative == ""
end

function M.is_float(win)
  win = win or api.nvim_get_current_win()
  return api.nvim_win_is_valid(win) and api.nvim_win_get_config(win).relative ~= ""
end

function M.track_main_win()
  if M._tracked then
    return
  end
  M._tracked = true
  local group = api.nvim_create_augroup("companion_float", { clear = true })
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      local win = api.nvim_get_current_win()
      if is_normal_win(win) then
        M.main_win = win
      end
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      if M.main_win == win then
        M.main_win = nil
        for _, w in ipairs(api.nvim_list_wins()) do
          if is_normal_win(w) then
            M.main_win = w
            break
          end
        end
      end
    end,
  })
  local cur = api.nvim_get_current_win()
  if is_normal_win(cur) then
    M.main_win = cur
  end
end

-- The main editor window: last normal window entered, else another normal window.
function M.get_main_win()
  if is_normal_win(M.main_win) then
    return M.main_win
  end
  local cur = api.nvim_get_current_win()
  if is_normal_win(cur) then
    M.main_win = cur
    return cur
  end
  for _, win in ipairs(api.nvim_list_wins()) do
    if is_normal_win(win) then
      M.main_win = win
      return win
    end
  end
  return nil
end

function M.focus(win)
  if win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_set_current_win, win)
    return true
  end
  return false
end

function M.truncate(s, n)
  s = (s or ""):gsub("\n", " ")
  if vim.fn.strchars(s) <= n then
    return s
  end
  return vim.fn.strcharpart(s, 0, math.max(0, n - 3)) .. "..."
end

function M.text_lines(text)
  local trimmed = (text or ""):gsub("%s+$", "")
  if trimmed == "" then
    return { "" }
  end
  return vim.split(trimmed, "\n", { plain = true })
end

function M.make_md_buf(text)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, M.text_lines(text))
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  return buf
end

function M.scratch_buf()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  return buf
end

function M.set_buf_lines(buf, lines)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

-- Window options shared by list pickers and menu floats.
function M.list_opts(win)
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
end

-- Window options shared by rendered markdown floats.
function M.md_opts(win)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 0
  vim.wo[win].cursorline = false
end

-- Centered editor float. opts: enter, style, title, title_pos, footer, footer_pos, zindex
function M.centered_float(buf, width, height, opts)
  opts = opts or {}
  local cols, lines = vim.o.columns, vim.o.lines
  width = math.max(20, math.min(width, cols - 6))
  height = math.max(1, math.min(height, lines - 4))
  local row = math.max(0, math.floor((lines - height - 3) / 2))
  local col = math.max(0, math.floor((cols - width) / 2))
  return api.nvim_open_win(buf, opts.enter ~= false, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = opts.style or "minimal",
    border = "rounded",
    title = opts.title,
    title_pos = opts.title_pos or "center",
    footer = opts.footer,
    footer_pos = opts.footer_pos or "center",
    zindex = opts.zindex or 40,
  })
end

-- Reload a file buffer from disk if it is loaded and unmodified.
-- Returns false when the buffer was skipped because it has unsaved edits.
function M.reload_if_loaded(path)
  local target = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then
      local name = api.nvim_buf_get_name(buf)
      if name ~= "" and vim.fs.normalize(vim.fn.fnamemodify(name, ":p")) == target then
        if vim.bo[buf].modified then
          return false
        end
        api.nvim_buf_call(buf, function()
          vim.cmd("silent! edit!")
        end)
      end
    end
  end
  return true
end

-- Close a float window/buffer safely.
function M.close_win(win)
  if win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_win_close, win, true)
  end
end

function M.delete_buf(buf)
  if buf and api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

return M
