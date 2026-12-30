-- Buffer-local mappings for PINS.md: jump between pin entries with [ and ],
-- remove the entry under the cursor with DD.

local api = vim.api
local notify = require("companion.ui.notify")

local M = {}

local HEADER = "^## "

local function is_header(lines, row)
  return (lines[row] or ""):match(HEADER) ~= nil
end

function M.jump(delta)
  -- "n" flag: report without moving the cursor.
  if vim.fn.search(HEADER, "cnW") == 0 then
    return
  end
  local flags = delta > 0 and "W" or "bW"
  if vim.fn.search(HEADER, flags) == 0 then
    vim.fn.cursor(delta > 0 and 1 or vim.fn.line("$"), 1)
    vim.fn.search(HEADER, delta > 0 and "W" or "bW")
  end
end

-- Delete the entry block (header through the line before the next header)
-- under the cursor, then write the buffer back to PINS.md.
function M.delete_entry()
  local buf = api.nvim_get_current_buf()
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local total = #lines
  local row = api.nvim_win_get_cursor(0)[1]
  local start_l = nil
  for i = math.min(row, total), 1, -1 do
    if is_header(lines, i) then
      start_l = i
      break
    end
  end
  if not start_l then
    notify.warn("No pin entry under the cursor")
    return
  end
  local stop_l = total + 1
  for i = start_l + 1, total do
    if is_header(lines, i) then
      stop_l = i
      break
    end
  end
  api.nvim_buf_set_lines(buf, start_l - 1, stop_l - 1, false, {})
  -- Land on the next entry, or the previous one when the last was removed.
  vim.fn.cursor(math.min(start_l, api.nvim_buf_line_count(buf)), 1)
  if vim.fn.search(HEADER, "cbW") == 0 then
    vim.fn.cursor(1, 1)
  end
  vim.cmd("silent update")
end

function M.attach(buf)
  buf = buf or api.nvim_get_current_buf()
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local o = { buffer = buf, nowait = true, silent = true, desc = "companion: PINS.md" }
  vim.keymap.set("n", "]", function()
    M.jump(1)
  end, o)
  vim.keymap.set("n", "[", function()
    M.jump(-1)
  end, o)
  vim.keymap.set("n", "DD", M.delete_entry, o)
end

return M
