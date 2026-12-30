-- companion.nvim: setup, defaults, keymaps and commands.

local api = vim.api

local app = require("companion.app")
local ask = require("companion.ui.ask")
local config = require("companion.config")
local events = require("companion.opencode.events")
local float = require("companion.ui.float")
local history = require("companion.ui.history")
local notify = require("companion.ui.notify")
local pins_file = require("companion.pins_file")
local root_mod = require("companion.root")
local spinner = require("companion.ui.spinner")
local util = require("companion.util")

local M = {}

local script = debug.getinfo(1, "S").source:sub(2)
local plugin_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(script, ":p"))))

local nav_installed = false
local nav_saved = nil
local installed_maps = {}
local reload_scheduled = false
local opencode_reload_scheduled = false
local opencode_reloading = false
local opencode_reload_pending = false

-- ------------------------------------------------------------ PINS.md

function M.open_pins()
  local main = float.get_main_win()
  local buf = main and api.nvim_win_get_buf(main) or api.nvim_get_current_buf()
  local root = root_mod.for_buf(buf)
  local path = pins_file.path(root)
  if not util.file_readable(path) then
    local ok, err = pcall(util.write_file, path, "# Pinned answers\n\n")
    if not ok then
      notify.error("Could not create PINS.md: " .. tostring(err))
      return
    end
  end
  if main then
    float.focus(main)
  end
  local ok, err = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(path))
  if not ok then
    notify.error("Could not open PINS.md: " .. tostring(err))
  end
end

-- ------------------------------------------------------------ pinboard navigation

local function fallback_for(dir)
  local lhs = "<C-" .. dir .. ">"
  return function()
    local saved = nav_saved and nav_saved[lhs]
    if saved and saved.callback ~= nil then
      local ok, err = pcall(saved.callback)
      if not ok then
        notify.error(tostring(err))
      end
    elseif saved and saved.rhs and saved.rhs ~= "" then
      local keys = api.nvim_replace_termcodes(saved.rhs, true, false, true)
      api.nvim_feedkeys(keys, "m", false)
    else
      pcall(vim.cmd, "wincmd " .. dir)
    end
  end
end

local function install_nav()
  if nav_installed then
    return
  end
  nav_installed = true
  nav_saved = {}
  for _, dir in ipairs({ "h", "j", "k", "l" }) do
    local lhs = "<C-" .. dir .. ">"
    local saved = vim.fn.maparg(lhs, "n", false, true)
    if type(saved) == "table" and next(saved) ~= nil then
      nav_saved[lhs] = saved
    end
  end
  for _, dir in ipairs({ "h", "j", "k", "l" }) do
    local lhs = "<C-" .. dir .. ">"
    vim.keymap.set("n", lhs, function()
      require("companion.ui.pinboard").navigate(dir, fallback_for(dir))
    end, { silent = true, desc = "companion: focus pinboard/editor " .. lhs })
  end
end

local function uninstall_nav()
  if not nav_installed then
    return
  end
  nav_installed = false
  for _, dir in ipairs({ "h", "j", "k", "l" }) do
    local lhs = "<C-" .. dir .. ">"
    local saved = nav_saved and nav_saved[lhs]
    if saved and saved.callback ~= nil then
      vim.keymap.set("n", lhs, saved.callback, {
        silent = saved.silent == 1,
        expr = saved.expr == 1,
        remap = saved.noremap ~= 1,
      })
    elseif saved and saved.rhs and saved.rhs ~= "" then
      vim.keymap.set("n", lhs, saved.rhs, {
        silent = saved.silent == 1,
        expr = saved.expr == 1,
        remap = saved.noremap ~= 1,
        desc = saved.desc,
      })
    else
      pcall(vim.keymap.del, "n", lhs)
    end
  end
  nav_saved = nil
end

-- ------------------------------------------------------------ public actions

function M.ask(opts)
  return ask.open(opts or {})
end

-- Called from the visual mapping after leaving visual mode, so '< and '> are set.
function M.ask_visual()
  return ask.open({ visual = true })
end

function M.pinboard_toggle()
  app.toggle_pinboard()
end

function M.open_history()
  history.open()
end

-- ------------------------------------------------------------ setup

local function clear_installed_maps()
  for _, entry in ipairs(installed_maps) do
    pcall(vim.keymap.del, entry[1], entry[2])
  end
  installed_maps = {}
end

local function set_map(mode, lhs, rhs, desc)
  if type(lhs) ~= "string" or lhs == "" then
    return
  end
  vim.keymap.set(mode, lhs, rhs, { silent = true, desc = desc })
  installed_maps[#installed_maps + 1] = { mode, lhs }
end

local function user_command(name, fn, desc)
  pcall(api.nvim_del_user_command, name)
  api.nvim_create_user_command(name, fn, { desc = desc })
end

-- Tear down mappings and commands owned by this module set (used on reload).
function M._teardown()
  clear_installed_maps()
  uninstall_nav()
  for _, name in ipairs({ "CompanionAsk", "CompanionPinboard", "CompanionPins", "CompanionHistory", "CompanionReload" }) do
    pcall(api.nvim_del_user_command, name)
  end
end

function M.reload()
  pcall(function()
    require("companion.ui.ask").cancel()
  end)
  pcall(function()
    require("companion.ui.form").close()
  end)
  pcall(function()
    require("companion.ui.picker").close()
  end)
  pcall(function()
    require("companion.ui.pinboard").close()
  end)
  pcall(function()
    require("companion.ui.spinner").stop()
  end)
  pcall(function()
    require("companion.opencode.events").stop()
  end)
  M._teardown()
  local opts = _G.__companion_setup_opts or {}
  for name in pairs(package.loaded) do
    if name == "companion" or name:match("^companion%.") then
      package.loaded[name] = nil
    end
  end
  local ok, fresh = pcall(require, "companion")
  if not ok then
    notify.error("Reload failed: " .. tostring(fresh))
    return
  end
  local ok2, err = pcall(fresh.setup, opts)
  if not ok2 then
    notify.error("Reload failed: " .. tostring(err))
    return
  end
  vim.notify("companion.nvim: reloaded", vim.log.levels.INFO)
end

-- Coalesce reloads when several files are written in one save operation.
function M.schedule_reload()
  if reload_scheduled then
    return
  end
  reload_scheduled = true
  vim.defer_fn(function()
    reload_scheduled = false
    M.reload()
  end, 60)
end

local function run_opencode_reload()
  if opencode_reloading then
    opencode_reload_pending = true
    return
  end
  opencode_reloading = true
  local bin = config.get().bin.opencode
  util.run({ bin, "reload" }, { timeout = 15000 }, function(res)
    opencode_reloading = false
    if not res.timed_out and not res.spawn_error and res.code == 0 then
      notify.info("OpenCode configuration reloaded")
    elseif not res.spawn_error then
      notify.warn("OpenCode reload failed: " .. tostring(vim.trim((res.stderr or "") .. " " .. (res.stdout or ""))))
    end
    if opencode_reload_pending then
      opencode_reload_pending = false
      run_opencode_reload()
    end
  end)
end

-- OpenCode hot-reloads skills but needs a config reload for agent file edits.
function M.schedule_opencode_reload()
  if opencode_reload_scheduled then
    return
  end
  opencode_reload_scheduled = true
  vim.defer_fn(function()
    opencode_reload_scheduled = false
    run_opencode_reload()
  end, 80)
end

function M.setup(opts)
  _G.__companion_setup_opts = opts and vim.deepcopy(opts) or {}
  local cfg = config.setup(opts)
  float.track_main_win()
  app.setup()

  api.nvim_set_hl(0, "CompanionFormSelected", { link = "Visual" })
  api.nvim_set_hl(0, "CompanionToken", { link = "Special" })

  clear_installed_maps()
  local keys = cfg.keys or {}
  set_map("n", keys.ask, function()
    M.ask({ visual = false })
  end, "companion: ask")
  if type(keys.ask) == "string" and keys.ask ~= "" then
    set_map("x", keys.ask, ":<C-u>lua require('companion').ask_visual()<CR>", "companion: ask about selection")
  end
  set_map("n", keys.pinboard, function()
    M.pinboard_toggle()
  end, "companion: toggle pinboard")
  set_map("n", keys.pins, function()
    M.open_pins()
  end, "companion: open PINS.md")
  set_map("n", keys.history, function()
    M.open_history()
  end, "companion: answer history")

  if cfg.pinboard_nav then
    install_nav()
  else
    uninstall_nav()
  end

  user_command("CompanionAsk", function()
    M.ask({ visual = false })
  end, "companion: open ask box")
  user_command("CompanionPinboard", function()
    M.pinboard_toggle()
  end, "companion: toggle pinboard")
  user_command("CompanionPins", function()
    M.open_pins()
  end, "companion: open PINS.md")
  user_command("CompanionHistory", function()
    M.open_history()
  end, "companion: answer history")
  user_command("CompanionReload", function()
    M.reload()
  end, "companion: reload plugin modules")

  local lifecycle = api.nvim_create_augroup("companion_lifecycle", { clear = true })
  api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = lifecycle,
    pattern = "PINS.md",
    callback = function(ev)
      require("companion.ui.pins_nav").attach(ev.buf)
    end,
  })
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_get_name(buf):match("PINS%.md$") then
      require("companion.ui.pins_nav").attach(buf)
    end
  end
  api.nvim_create_autocmd("VimLeavePre", {
    group = lifecycle,
    callback = function()
      spinner.stop()
      events.stop()
    end,
  })
  local lua_prefix = vim.fs.normalize(plugin_root .. "/lua/companion/"):lower()
  local asset_prefix = vim.fs.normalize(plugin_root .. "/opencode/"):lower()
  api.nvim_create_autocmd("BufWritePost", {
    group = lifecycle,
    pattern = "*",
    callback = function(ev)
      local path = vim.fs.normalize(vim.fn.fnamemodify(ev.file, ":p")):lower()
      if path:sub(1, #lua_prefix) == lua_prefix then
        M.schedule_reload()
      elseif path:sub(1, #asset_prefix) == asset_prefix then
        M.schedule_opencode_reload()
      end
    end,
  })

  return M
end

return M
