-- Slash completion for the ask input: /new, /sessions, /model and project skills.
-- One completion instance belongs to one ask input; it never mutates the input.

local api = vim.api

local agents = require("companion.opencode.agents")
local app = require("companion.app")
local float = require("companion.ui.float")
local notify = require("companion.ui.notify")
local util = require("companion.util")

local COMMANDS = {
  { kind = "command", id = "new", label = "/new", description = "Start a fresh session with an empty board" },
  { kind = "command", id = "sessions", label = "/sessions", description = "Switch to another session in this project" },
  { kind = "command", id = "model", label = "/model", description = "Change the model of the current session" },
}

local hl_ns = api.nvim_create_namespace("companion_slash_tokens")

local M = {}

local Slash = {}
Slash.__index = Slash

local function last_token(line)
  local s, e = line:find("%S+$")
  if not s then
    return nil
  end
  return line:sub(s, e), s, e
end

-- Find "/<id>" as a whitespace-delimited token. Returns 1-based start and end.
local function find_token(text, id, init)
  local needle = "/" .. id
  local pos = init or 1
  while true do
    local s, e = text:find(needle, pos, true)
    if not s then
      return nil
    end
    local before = s == 1 and " " or text:sub(s - 1, s - 1)
    local after = e == #text and " " or text:sub(e + 1, e + 1)
    if before:match("%s") and after:match("%s") then
      return s, e
    end
    pos = e + 1
  end
end

local function token_present(text, id)
  return find_token(text, id, 1) ~= nil
end

function M.new(input, ctx)
  local self = setmetatable({
    input = input,
    ctx = ctx,
    win = nil,
    buf = nil,
    items = {},
    index = 1,
    token = nil,
    skills = nil,
    loading = false,
    skills_requested = false,
    suppressed = nil,
    attached = {},
  }, Slash)
  self:highlight()
  return self
end

function Slash:get_line()
  return self.input:get_text()
end

function Slash:close_menu()
  if self.win then
    local win, buf = self.win, self.buf
    self.win = nil
    self.buf = nil
    float.close_win(win)
    float.delete_buf(buf)
  end
end

function Slash:close()
  self:close_menu()
end

function Slash:highlight()
  local buf = self.input.buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, hl_ns, 0, -1)
  local line = self:get_line()
  for _, id in ipairs(self.attached) do
    local init = 1
    while true do
      local s, e = find_token(line, id, init)
      if not s then
        break
      end
      pcall(api.nvim_buf_set_extmark, buf, hl_ns, 0, s - 1, {
        end_col = e,
        hl_group = "CompanionToken",
      })
      init = e + 1
    end
  end
end

function Slash:render_menu()
  if not self.win then
    return
  end
  local lines = {}
  if #self.items == 0 then
    lines[1] = "  No matches"
  else
    local cfg = api.nvim_win_get_config(self.win)
    local width = (type(cfg.width) == "number" and cfg.width or 80) - 2
    for i, item in ipairs(self.items) do
      local marker = i == self.index and ">" or " "
      local line = string.format("%s %-18s %s", marker, item.label, item.description or "")
      lines[i] = float.truncate(line, width)
    end
  end
  if self.win and api.nvim_win_is_valid(self.win) and self.buf and api.nvim_buf_is_valid(self.buf) then
    pcall(api.nvim_win_set_config, self.win, { height = math.max(1, math.min(#lines, 8)) })
    float.set_buf_lines(self.buf, lines)
  end
end

function Slash:open_menu()
  local cfg = api.nvim_win_get_config(self.input.win)
  local row = (type(cfg.row) == "number" and cfg.row or 0) + 3
  local col = type(cfg.col) == "number" and cfg.col or 0
  local width = type(cfg.width) == "number" and cfg.width or 60
  local max_row = math.max(0, vim.o.lines - 6)
  if row > max_row then
    row = max_row
  end
  local buf = float.scratch_buf()
  local win = api.nvim_open_win(buf, false, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " Commands and skills ",
    title_pos = "left",
    focusable = false,
    zindex = 66,
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false
  self.win = win
  self.buf = buf
end

function Slash:build_items(query)
  local q = query:lower()
  local items = {}
  for _, cmd in ipairs(COMMANDS) do
    if q == "" or cmd.id:lower():find(q, 1, true) then
      items[#items + 1] = {
        kind = "command",
        id = cmd.id,
        label = cmd.label,
        description = cmd.description,
      }
    end
  end
  for _, skill in ipairs(self.skills or {}) do
    if skill.id and (q == "" or skill.id:lower():find(q, 1, true)) then
      items[#items + 1] = {
        kind = "skill",
        id = skill.id,
        label = "/" .. skill.id,
        description = skill.description or "",
      }
    end
  end
  return items
end

function Slash:ensure_skills()
  if self.skills_requested then
    return
  end
  self.skills_requested = true
  self.loading = true
  app.with_service(function(svc)
    agents.skills(svc, self.ctx.root, function(err, list)
      self.loading = false
      self.skills = (not err and list) or {}
      if not self.input.closed then
        self:update()
      end
    end)
  end, function()
    self.loading = false
    self.skills = {}
  end)
end

function Slash:update()
  if self.input.closed then
    self:close_menu()
    return
  end
  self:highlight()
  local line = self:get_line()
  local token, s, e = last_token(line)
  if not token or token:sub(1, 1) ~= "/" then
    self.suppressed = nil
    self:close_menu()
    return
  end
  if self.suppressed == token then
    self:close_menu()
    return
  end
  self.suppressed = nil
  self:ensure_skills()
  local query = token:sub(2)
  local items = self:build_items(query)
  local prev = nil
  if self.win then
    prev = self.items[self.index]
  else
    self:open_menu()
  end
  if not self.win then
    return
  end
  self.token = token
  self.start_col = s
  self.end_col = e
  self.items = items
  local index = 1
  if prev then
    for i, item in ipairs(items) do
      if item.kind == prev.kind and item.id == prev.id then
        index = i
        break
      end
    end
  end
  self.index = math.max(1, math.min(index, math.max(1, #items)))
  self:render_menu()
end

function Slash:move(delta)
  if not self.win or #self.items == 0 then
    return
  end
  self.index = ((self.index - 1 + delta) % #self.items) + 1
  self:render_menu()
end

function Slash:pick_skill(item)
  local line = self:get_line()
  local token, s, e = last_token(line)
  if not token or token:sub(1, 1) ~= "/" then
    line = line .. " /" .. item.id .. " "
  else
    line = line:sub(1, s - 1) .. "/" .. item.id .. " " .. line:sub(e + 1)
  end
  local exists = false
  for _, id in ipairs(self.attached) do
    if id == item.id then
      exists = true
      break
    end
  end
  if not exists then
    self.attached[#self.attached + 1] = item.id
  end
  self:close_menu()
  self.input:set_text(line, #line)
  self:highlight()
  vim.schedule(function()
    if not self.input.closed then
      self.input:focus()
    end
  end)
end

-- Returns "handled", "command", id; or nil when the input should submit.
function Slash:enter()
  if not self.win then
    return nil
  end
  local item = self.items[self.index]
  if not item then
    self:close_menu()
    return nil
  end
  if item.kind == "command" then
    self:close_menu()
    return "command", item.id
  end
  self:pick_skill(item)
  return "handled"
end

-- Returns true when Esc closed the menu instead of cancelling the input.
function Slash:escape()
  if not self.win then
    return false
  end
  self.suppressed = self.token
  self:close_menu()
  return true
end

-- Build the submit action for the ask input.
-- Returns { command = id } | { handled = true } | { text, question_mode, skills }.
function Slash:submit_action(text, question_mode)
  if self.win then
    self:close_menu()
  end
  if not question_mode then
    for _, cmd in ipairs(COMMANDS) do
      if text == cmd.label then
        return { command = cmd.id }
      end
    end
  end
  local skills = {}
  for _, id in ipairs(self.attached) do
    if token_present(text, id) then
      skills[#skills + 1] = id
    end
  end
  if #skills > 0 then
    local cleaned = text
    for _, id in ipairs(skills) do
      while true do
        local s, e = find_token(cleaned, id, 1)
        if not s then
          break
        end
        local before = cleaned:sub(1, s - 1)
        local after = cleaned:sub(e + 1)
        if after:match("^%s") then
          after = after:gsub("^%s+", "", 1)
        elseif before:match("%s$") then
          before = before:gsub("%s+$", "", 1)
        end
        cleaned = before .. after
      end
    end
    cleaned = util.trim(cleaned)
    if cleaned == "" then
      notify.info("Type a request after the skill token.")
      return { handled = true }
    end
    text = cleaned
  end
  return { text = text, question_mode = question_mode, skills = skills }
end

return M
