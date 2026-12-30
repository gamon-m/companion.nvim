-- Headless UI flow test against the real local OpenCode service.
-- Covers the ask box, slash menu, auto-pin, pinboard keys, /new, /sessions, /model,
-- history picker, choice forms (multi-field, custom, interrupt, pending reopen),
-- learning capture and restore after restart.
--
-- Run: nvim --headless -u NONE -l tests/ui.lua
-- Makes real model calls and takes a few minutes.

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(script))
vim.opt.runtimepath:prepend(repo)

local util = require("companion.util")
local S = dofile(vim.fs.joinpath(repo, "tests", "support.lua"))
local check, wait, press = S.check, S.wait, S.press
local find_win_by_title, win_lines, title_of = S.find_win_by_title, S.win_lines, S.title_of

local base = S.setup_scratch(repo, "companion-ui", { learning = true })
vim.fn.chdir(base)
vim.cmd("edit " .. vim.fn.fnameescape(base .. "/src/sample.lua"))

local function current_buf()
  return vim.api.nvim_get_current_buf()
end

local function set_current_line(text)
  local buf = current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
end

local function menu_labels()
  local w = find_win_by_title(" Commands and skills ")
  local out = {}
  if not w then
    return out
  end
  for _, line in ipairs(win_lines(w)) do
    local label = line:match("^[> ] ([^%s]+)")
    if label then
      out[#out + 1] = label
    end
  end
  return out
end

local config = require("companion.config")
config.get().state_file = vim.fs.joinpath(base, "state", "state.json")

local companion = require("companion")
companion.setup()

local app = require("companion.app")
local service = require("companion.opencode.service")
local http = require("companion.opencode.http")
local messages = require("companion.opencode.messages")
local forms = require("companion.opencode.forms")
local sessions = require("companion.opencode.sessions")
local pinboard = require("companion.ui.pinboard")
local ask = require("companion.ui.ask")
local picker = require("companion.ui.picker")
local history = require("companion.ui.history")
local form_ui = require("companion.ui.form")
local spinner = require("companion.ui.spinner")
local float = require("companion.ui.float")

local orig_buf = vim.api.nvim_get_current_buf()

local function ask_text(text)
  local a = companion.ask({})
  set_current_line(text)
  press("<CR>", "i")
  return a
end

local function close_board()
  if pinboard.window() and vim.api.nvim_get_current_win() ~= pinboard.window() then
    float.focus(pinboard.window())
  end
  if pinboard.window() then
    press("q", "n")
  end
  wait(function()
    return pinboard.window() == nil
  end, 2000)
end

local function open_board()
  companion.pinboard_toggle()
  return wait(function()
    return pinboard.window() ~= nil and vim.api.nvim_get_current_win() == pinboard.window()
  end, 15000)
end

local function wait_form_open()
  return wait(function()
    return form_ui.is_open()
  end, 180000)
end

local function wait_field(n, m, timeout)
  local found
  wait(function()
    found = nil
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) and title_of(win):find("| " .. n .. " of " .. m, 1, true) then
        found = win
        return true
      end
    end
    return false
  end, timeout or 180000)
  return found
end

local function option_number(win, label)
  for _, line in ipairs(win_lines(win)) do
    local n = line:match("^%s*(%d+)%. " .. vim.pesc(label))
    if n then
      return tonumber(n)
    end
  end
  return nil
end

print("scratch: " .. base)

-- ------------------------------------------------------------ context and keys

check("default keymaps are set", vim.fn.maparg("<leader>ia", "n") ~= "" and vim.fn.maparg("<leader>ip", "n") ~= "" and vim.fn.maparg("<leader>iP", "n") ~= "" and vim.fn.maparg("<leader>ih", "n") ~= "")
check("pinboard nav wrapper is installed", (vim.fn.maparg("<C-l>", "n", false, true).desc or ""):find("companion", 1, true) ~= nil)
local xask = vim.fn.maparg("<leader>ia", "x", false, true)
check("visual ask keymap is set", type(xask) == "table" and xask.rhs ~= nil and xask.rhs:find("ask_visual", 1, true) ~= nil, xask and xask.rhs)

vim.api.nvim_buf_set_mark(orig_buf, "<", 3, 0, {})
vim.api.nvim_buf_set_mark(orig_buf, ">", 6, 0, {})
local vctx = ask.context(true)
check("visual context label", vctx.label == "sample.lua | lines 3-6", vctx.label)
check("visual file URI has line range", vctx.file ~= nil and vctx.file:find("%?start=3&end=6$") ~= nil, vctx.file)
vim.api.nvim_buf_set_mark(orig_buf, "<", 0, 0, {})
vim.api.nvim_buf_set_mark(orig_buf, ">", 0, 0, {})
local wctx = ask.context(false)
check("whole file context", wctx.label == "sample.lua | whole file" and wctx.file ~= nil and not wctx.file:find("?", 1, true), wctx.label .. " " .. tostring(wctx.file))

-- ------------------------------------------------------------ slash menu + skill run

local a = companion.ask({})
set_current_line("/")
check("slash menu opens", wait(function()
  return find_win_by_title(" Commands and skills ") ~= nil
end, 3000))
check("slash menu loads project-plan skill", wait(function()
  for _, label in ipairs(menu_labels()) do
    if label == "/project-plan" then
      return true
    end
  end
  return false
end, 8000), table.concat(menu_labels(), ","))
local labels = menu_labels()
check("commands listed before skills", labels[1] == "/new" and labels[2] == "/sessions" and labels[3] == "/model", table.concat(labels, ","))
set_current_line("/proj")
labels = menu_labels()
check("typing filters slash menu", #labels == 1 and labels[1] == "/project-plan", table.concat(labels, ","))
press("<Down>", "i")
press("<CR>", "i")
check("picking skill inserts token", vim.api.nvim_buf_get_lines(current_buf(), 0, 1, false)[1] == "/project-plan ", vim.api.nvim_buf_get_lines(current_buf(), 0, 1, false)[1])
check("slash menu closes after pick", find_win_by_title(" Commands and skills ") == nil)
local extmarks = vim.api.nvim_buf_get_extmarks(current_buf(), vim.api.nvim_create_namespace("companion_slash_tokens"), 0, -1, {})
check("skill token is highlighted", #extmarks == 1, #extmarks)
set_current_line("/project-plan Reply with exactly: skill-ok")
press("<CR>", "i")
check("ask closes after submit", wait(function()
  return not ask.is_open()
end, 3000))
check("skill prompt answered and pinned", wait(function()
  local pins = sessions.pins()
  return #pins == 1 and pins[1].answer == "skill-ok"
end, 180000), vim.inspect(sessions.pins()[1] and sessions.pins()[1].answer))
local svc = service.current()
local sid = sessions.current().id
local md, list = false, nil
messages.list(svc, sid, function(_, l)
  list = l
  md = true
end)
wait(function()
  return md
end, 10000)
local user_msg
for _, m in ipairs(list or {}) do
  if m.type == "user" then
    user_msg = m
  end
end
check("prompt carried skill by id", user_msg and user_msg.skills and user_msg.skills[1] and user_msg.skills[1].id == "project-plan", user_msg and vim.inspect(user_msg.skills and user_msg.skills[1]))
check("skill token stripped from prompt text", user_msg and user_msg.text == "Reply with exactly: skill-ok", user_msg and user_msg.text)
check("board focused on new pin", pinboard.window() ~= nil and vim.api.nvim_get_current_win() == pinboard.window())
local lines = win_lines(pinboard.window())
check("board header and question", lines[1]:find("Pin 1 of 1", 1, true) ~= nil and lines[2] == "> Reply with exactly: skill-ok", lines[1] .. " | " .. (lines[2] or ""))
check("board shows answer", table.concat(lines, "\n"):find("skill-ok", 1, true) ~= nil)

-- ------------------------------------------------------------ pinboard save and navigation

press("s", "n")
vim.wait(300, function()
  return false
end, 20)
local pins_md = util.read_file(base .. "/PINS.md") or ""
check("s saves the pin to PINS.md", pins_md:find("# Pinned answers", 1, true) == 1 and pins_md:find("## Reply with exactly: skill-ok", 1, true) ~= nil and pins_md:find("skill-ok", 1, true) ~= nil, pins_md)
check("pin marked saved", sessions.pins()[1].saved == true)
check("saved flag reaches session metadata", wait(function()
  local done, session = false, nil
  sessions.get(svc, sid, function(_, s)
    session = s
    done = true
  end)
  vim.wait(200, function()
    return done
  end, 20)
  return done and session and session.metadata and session.metadata.companion.pins[1] and session.metadata.companion.pins[1].saved == true
end, 5000))
press("q", "n")
vim.wait(200, function()
  return false
end, 20)
check("q closes board but keeps pins", pinboard.window() == nil and #sessions.pins() == 1)
check("focus returns to the editor", not float.is_float(vim.api.nvim_get_current_win()))
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-l>", true, false, true), "x", false)
vim.wait(250, function()
  return false
end, 20)
check("C-l reopens and focuses the board", pinboard.window() ~= nil and vim.api.nvim_get_current_win() == pinboard.window())
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-h>", true, false, true), "x", false)
vim.wait(250, function()
  return false
end, 20)
check("C-h returns to editor keeping the board open", pinboard.window() ~= nil and vim.api.nvim_get_current_win() ~= pinboard.window())
vim.cmd("stopinsert")
close_board()

-- slash Esc closes the menu first, then the ask box
local ae = companion.ask({})
set_current_line("/")
check("slash menu reopens", find_win_by_title(" Commands and skills ") ~= nil)
press("<Esc>", "i")
check("Esc closes the menu and keeps the ask box", find_win_by_title(" Commands and skills ") == nil and ask.is_open())
press("<Esc>", "i")
check("second Esc closes the ask box", wait(function()
  return not ask.is_open()
end, 2000))

-- multi-line paste in the one-line input flattens on submit
local ih = require("companion.ui.input").open({})
vim.api.nvim_buf_set_lines(ih.buf, 0, -1, false, { "first", "second" })
check("input joins pasted lines", ih:get_text() == "first second", ih:get_text())
ih:close()

-- ------------------------------------------------------------ /model picker

ask_text("/model")
check("model picker opens", wait(function()
  return find_win_by_title(" Models ") ~= nil
end, 15000))
check("models listed", wait(function()
  local w = find_win_by_title(" Models ")
  if not w then
    return false
  end
  for _, l in ipairs(win_lines(w)) do
    if l:find("deepseek-v4.1-flash#low", 1, true) then
      return true
    end
  end
  return false
end, 15000))
press("/", "n")
check("model filter opens", wait(function()
  return find_win_by_title(" Filter ") ~= nil
end, 2000))
set_current_line("deepseek-v4.1-flash#low")
local ml = win_lines(find_win_by_title(" Models "))
check("filter narrows models", #ml == 1 and ml[1]:find("deepseek-v4.1-flash#low", 1, true) ~= nil, vim.inspect(ml))
press("<CR>", "i")
check("model switched for the session", wait(function()
  local cur = sessions.current()
  return cur and cur.session.model and cur.session.model.id == "deepseek-v4.1-flash" and cur.session.model.variant == "low"
end, 10000), vim.inspect(sessions.current() and sessions.current().session.model))
check("picker closed after model select", not picker.is_open())

-- ------------------------------------------------------------ second answer, brackets, unpin

ask_text("Reply with exactly: two")
check("second answer pinned", wait(function()
  local pins = sessions.pins()
  return #pins == 2 and pins[2].answer == "two"
end, 180000))
check("board focuses pin 2", wait(function()
  return pinboard.window() ~= nil and vim.api.nvim_get_current_win() == pinboard.window()
end, 3000))
lines = win_lines(pinboard.window())
check("board shows pin 2 of 2", lines[1]:find("Pin 2 of 2", 1, true) ~= nil, lines[1])
press("[", "n")
lines = win_lines(pinboard.window())
check("[ moves to pin 1", lines[1]:find("Pin 1 of 2", 1, true) ~= nil and lines[1]:find("saved to PINS.md", 1, true) ~= nil, lines[1])
press("]", "n")
press("x", "n")
vim.wait(300, function()
  return false
end, 20)
check("x unpins the current pin", #sessions.pins() == 1 and sessions.pins()[1].saved == true)
check("board stays open with pin 1", pinboard.window() ~= nil and win_lines(pinboard.window())[1]:find("Pin 1 of 1", 1, true) ~= nil)
close_board()

-- ------------------------------------------------------------ /new and /sessions

local old_id = sid
ask_text("/new")
check("/new starts a fresh session", wait(function()
  local cur = sessions.current()
  return cur and cur.id ~= old_id and sessions.saved_id(base) == cur.id
end, 15000))
check("/new clears pins and closes the board", #sessions.pins() == 0 and pinboard.window() == nil)

ask_text("/sessions")
check("sessions picker opens", wait(function()
  local w = find_win_by_title(" Project sessions ")
  return w ~= nil and #win_lines(w) == 2
end, 15000))
local sw = find_win_by_title(" Project sessions ")
lines = win_lines(sw)
check("sessions list marks current session", lines[1]:sub(1, 2) == "* ", lines[1])
press("j", "n")
press("<CR>", "n")
check("/sessions switches back and restores pins", wait(function()
  local cur = sessions.current()
  return cur and cur.id == old_id and #cur.pins == 1
end, 15000), sessions.current() and sessions.current().id)

-- ------------------------------------------------------------ history picker

history.open()
check("history picker opens", wait(function()
  return picker.is_open() and find_win_by_title(" History ") ~= nil
end, 15000))
local hw = find_win_by_title(" History ")
check("history lists answers newest first", wait(function()
  local w = find_win_by_title(" History ")
  return w ~= nil and #win_lines(w) == 2
end, 5000))
lines = win_lines(hw)
check("history markers: unpinned vs pinned+saved", lines[1]:sub(1, 2) == "  " and lines[2]:sub(1, 2) == "* ", vim.inspect(lines))
local prev = find_win_by_title(" Answer preview ")
check("preview shows newest answer", prev ~= nil and table.concat(win_lines(prev), "\n") == "two", prev and table.concat(win_lines(prev), "\n"))
check("preview bar shows state", (vim.wo[prev].winbar or ""):find("not pinned", 1, true) ~= nil and (vim.wo[prev].winbar or ""):find("not saved", 1, true) ~= nil, vim.wo[prev].winbar)
press("<CR>", "n")
vim.wait(300, function()
  return false
end, 20)
local main = float.get_main_win()
local vbuf = vim.api.nvim_win_get_buf(main)
check("Enter opens the answer read-only in the main window", vim.bo[vbuf].modifiable == false and table.concat(vim.api.nvim_buf_get_lines(vbuf, 0, -1, false), "\n") == "two")
check("answer view has a winbar", (vim.wo[main].winbar or ""):find("Agent answer", 1, true) ~= nil, vim.wo[main].winbar)
press("q", "n")
check("q returns to the original buffer", vim.api.nvim_get_current_buf() == orig_buf)

-- pin from history
history.open()
wait(function()
  return picker.is_open() and find_win_by_title(" History ") ~= nil
end, 15000)
press("p", "n")
check("p pins the answer and focuses the board", wait(function()
  return pinboard.window() ~= nil and vim.api.nvim_get_current_win() == pinboard.window() and #sessions.pins() == 2
end, 5000))
check("board shows the pinned answer", table.concat(win_lines(pinboard.window()), "\n"):find("two", 1, true) ~= nil)
close_board()

-- save from history
history.open()
wait(function()
  return picker.is_open() and find_win_by_title(" History ") ~= nil
end, 15000)
press("s", "n")
vim.wait(400, function()
  return false
end, 20)
pins_md = util.read_file(base .. "/PINS.md") or ""
check("s in history saves to PINS.md", pins_md:find("## Reply with exactly: two", 1, true) ~= nil, pins_md)
check("history stays open after save", picker.is_open() and find_win_by_title(" History ") ~= nil)
lines = win_lines(find_win_by_title(" History "))
check("pinned+saved marker stays *", lines[1]:sub(1, 2) == "* ", vim.inspect(lines))
press("q", "n")
vim.wait(200, function()
  return false
end, 20)

-- unpin again: saved marker + must remain from PINS.md
check("board opens via toggle", open_board())
press("x", "n")
vim.wait(300, function()
  return false
end, 20)
close_board()
history.open()
wait(function()
  return picker.is_open() and find_win_by_title(" History ") ~= nil
end, 15000)
lines = win_lines(find_win_by_title(" History "))
check("saved marker + survives unpin", lines[1]:sub(1, 2) == "+ " and lines[2]:sub(1, 2) == "* ", vim.inspect(lines))
prev = find_win_by_title(" Answer preview ")
check("preview bar shows not pinned | saved", (vim.wo[prev].winbar or ""):find("not pinned", 1, true) ~= nil and (vim.wo[prev].winbar or ""):find("saved", 1, true) ~= nil, vim.wo[prev].winbar)
press("/", "n")
wait(function()
  return find_win_by_title(" Filter ") ~= nil
end, 2000)
set_current_line("skill-ok")
check("typing in the filter narrows history", #win_lines(find_win_by_title(" History ")) == 1)
press("<Esc>", "i")
check("Esc leaves the filter and keeps the picker", picker.is_open() and vim.api.nvim_get_current_win() == find_win_by_title(" History "))
press("<Esc>", "n")
check("Esc closes the history picker", not picker.is_open())

-- ------------------------------------------------------------ question mode + learning capture

local aq = companion.ask({})
set_current_line("?What does `M.add` in src/sample.lua do? Reply in one short sentence. Also append a short note about `M.add` to learning/concepts.md. Do not edit any code.")
check("question mode title", title_of(vim.api.nvim_get_current_win()):find("(question)", 1, true) ~= nil, title_of(vim.api.nvim_get_current_win()))
press("<CR>", "i")
local pins_before_q = #sessions.pins()
check("question turn switches to companion-ask", wait(function()
  local cur = sessions.current()
  return cur and cur.session.agent == "companion-ask"
end, 5000))
check("question turn pins an answer", wait(function()
  local pins = sessions.pins()
  return #pins > pins_before_q and pins[#pins].answer ~= nil and pins[#pins].question:find("^What does", 1) ~= nil
end, 180000), vim.inspect(sessions.pins()[#sessions.pins()]))
local concepts = util.read_file(base .. "/learning/concepts.md") or ""
check("question agent appended a learning note", #concepts > #"# Concepts\n" and concepts:find("add", 1, true) ~= nil, concepts)
check("question agent did not edit code", (util.read_file(base .. "/src/sample.lua") or ""):find("return a + b", 1, true) ~= nil)
md = false
messages.list(svc, sid, function(_, l)
  list = l
  md = true
end)
wait(function()
  return md
end, 10000)
local last_answer = messages.final_answer(list)
check("assistant used companion-ask", last_answer and last_answer.assistant.agent == "companion-ask", last_answer and last_answer.assistant.agent)
close_board()

-- ------------------------------------------------------------ forms: multi-field + custom

local pins_before_form = #sessions.pins()
ask_text("Create a plain text config file `config.txt` in this project with two settings. Before writing anything, ask me two questions in one question-tool call: first, whether the theme should be light or dark; second, whether the font should be small or large. Give both choices for each. Wait for both answers.")
check("form opens for the active session", wait_form_open())
local fwin = wait_field(1, 2, 10000)
check("form window is focused", fwin ~= nil and vim.api.nvim_get_current_win() == fwin)
check("form title shows field 1 of 2", fwin ~= nil and title_of(fwin):find("| 1 of 2", 1, true) ~= nil, fwin and title_of(fwin))
local ftxt = table.concat(win_lines(fwin), "\n"):lower()
check("form renders options and custom choice", ftxt:find("light", 1, true) ~= nil and ftxt:find("dark", 1, true) ~= nil and ftxt:find("type your own answer", 1, true) ~= nil)
check("form shows field title and question", ftxt:find("theme", 1, true) ~= nil)
check("auto prompt switched agent back to companion", sessions.current().session.agent == "companion", sessions.current().session.agent)
press("2", "n")
local fwin2 = wait_field(2, 2, 5000)
check("choosing advances to field 2 of 2", fwin2 ~= nil)
ftxt = table.concat(win_lines(fwin2), "\n"):lower()
check("second field shows font options", ftxt:find("small", 1, true) ~= nil and ftxt:find("large", 1, true) ~= nil)
local custom_no = option_number(fwin2, "Type your own answer")
check("custom option is numbered", custom_no ~= nil, custom_no)
press(tostring(custom_no), "n")
check("custom input opens focused", wait(function()
  return find_win_by_title(" Your answer ") ~= nil and vim.api.nvim_get_current_win() == find_win_by_title(" Your answer ")
end, 3000))
set_current_line("Medium")
press("<CR>", "i")
check("reply closes the form", wait(function()
  return not form_ui.is_open()
end, 10000))
check("form turn finishes and pins", wait(function()
  local pins = sessions.pins()
  local p = pins[#pins]
  return #pins > pins_before_form and p and p.answer ~= nil and p.question:find("config.txt", 1, true) ~= nil
end, 180000), vim.inspect(sessions.pins()[#sessions.pins()] and sessions.pins()[#sessions.pins()].answer))
local cfg_text = (util.read_file(base .. "/config.txt") or ""):lower()
check("agent applied both form answers", cfg_text:find("dark", 1, true) ~= nil and cfg_text:find("medium", 1, true) ~= nil, cfg_text)
close_board()

-- ------------------------------------------------------------ forms: empty custom rejected, Esc interrupts

local pins_before_interrupt = #sessions.pins()
ask_text("Create a plain text file `colors.txt`. Before writing it, ask me through the question tool which color to use, with options Red and Blue. Wait for my answer.")
check("second form opens", wait_form_open())
local fwin3 = wait_field(1, 1, 5000)
local custom_no2 = option_number(fwin3, "Type your own answer")
check("second form offers custom answer", custom_no2 ~= nil, custom_no2)
press(tostring(custom_no2), "n")
check("custom input opens for empty check", wait(function()
  return find_win_by_title(" Your answer ") ~= nil and vim.api.nvim_get_current_win() == find_win_by_title(" Your answer ")
end, 3000))
press("<CR>", "i")
vim.wait(300, function()
  return false
end, 20)
check("empty custom answer is rejected", form_ui.is_open() and find_win_by_title(" Your answer ") ~= nil)
press("<Esc>", "i")
check("Esc in input returns to the form", wait(function()
  return form_ui.is_open() and find_win_by_title(" Your answer ") == nil and vim.api.nvim_get_current_win() == fwin3
end, 3000))
press("<Esc>", "n")
check("Esc on the form closes it", wait(function()
  return not form_ui.is_open()
end, 3000))
check("spinner stops on interrupt", spinner.is_running() == false)
check("run state is cleared on interrupt", wait(function()
  return not app.is_running()
end, 10000))
local empty = wait(function()
  local res, done = nil, false
  forms.list(service.current(), sid, function(_, l)
    res = l
    done = true
  end)
  vim.wait(300, function()
    return done
  end, 20)
  return done and res and #res == 0
end, 5000)
check("no pending form after interrupt", empty)
check("interrupt pins nothing", #sessions.pins() == pins_before_interrupt)
check("interrupt writes no file", vim.fn.filereadable(base .. "/colors.txt") == 0)
local last_idle
local interrupted = wait(function()
  local res, done = nil, false
  messages.list(svc, sid, function(_, l)
    res = l
    done = true
  end)
  vim.wait(500, function()
    return done
  end, 20)
  if not done then
    return false
  end
  last_idle = nil
  for i = #res, 1, -1 do
    if res[i].type == "idle" then
      last_idle = res[i]
      break
    end
  end
  return last_idle ~= nil and last_idle.outcome == "interrupted"
end, 5000)
check("interrupted idle outcome recorded", interrupted, last_idle and last_idle.outcome)

-- ------------------------------------------------------------ forms: pending form reopened after reconnect

local pins_before_reopen = #sessions.pins()
local create_res, create_done = nil, false
http.request(service.current(), "POST", "/api/session/" .. sid .. "/form", {
  title = "Questions",
  fields = {
    {
      key = "q0",
      title = "Shape",
      description = "Which shape should the file use?",
      type = "string",
      options = {
        { value = "Circle", label = "Circle" },
        { value = "Square", label = "Square" },
      },
      custom = true,
    },
  },
}, function(err, res)
  create_res = { err = err, res = res }
  create_done = true
end)
wait(function()
  return create_done
end, 10000)
local pending_form = create_res and create_res.res and create_res.res.json and create_res.res.json.data
check("pending form created directly", pending_form ~= nil and pending_form.id ~= nil, create_res and tostring(create_res.err))
app.sync_pending_forms(service.current(), sid)
local reopened = wait_field(1, 1, 5000)
check("sync_pending_forms opens the pending form", form_ui.is_open() and reopened ~= nil)
check("reopened form shows its question", reopened ~= nil and table.concat(win_lines(reopened), "\n"):find("Which shape", 1, true) ~= nil)
press("1", "n")
check("reopened form reply closes the form", wait(function()
  return not form_ui.is_open()
end, 10000))
check("standalone form reply pins nothing", #sessions.pins() == pins_before_reopen)
close_board()

-- ------------------------------------------------------------ restore after restart

sessions.reset()
messages.clear_cache()
check("restart: toggle loads existing session and pins", open_board() and wait(function()
  local pins = sessions.pins()
  return #pins > 0 and pins[#pins].answer ~= nil
end, 30000))
lines = win_lines(pinboard.window())
check("restart: pinboard shows restored pin", lines[1]:find("Pin ", 1, true) ~= nil, lines[1])
check("restart: restored pin has answer text", #lines > 3 and table.concat(lines, "\n"):find(">", 2, true) ~= nil)
close_board()
check("no leftover float windows after closing pickers and boards", #vim.api.nvim_list_wins() == 1, vim.inspect(vim.api.nvim_list_wins()))

-- ------------------------------------------------------------ service failure path in the UI

local pins_before_fail = #sessions.pins()
local notices = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
  notices[#notices + 1] = { msg = msg, level = level }
end
local old_bin = config.get().bin.opencode
config.get().bin.opencode = "definitely-not-opencode-xyz"
service.reset()
ask_text("This should fail cleanly")
local saw_notice = wait(function()
  for _, n in ipairs(notices) do
    if tostring(n.msg):find("Missing `opencode`", 1, true) then
      return true
    end
  end
  return false
end, 5000)
check("missing binary notifies", saw_notice, vim.inspect(notices))
check("missing binary leaves the editor running", not spinner.is_running() and not app.is_running() and not ask.is_open())
check("missing binary adds no pin", #sessions.pins() == pins_before_fail)
config.get().bin.opencode = old_bin
service.reset()
vim.notify = orig_notify
local svc2, recover_err = nil, nil
service.ensure(function(err, s)
  recover_err, svc2 = err, s
end)
wait(function()
  return svc2 ~= nil or recover_err ~= nil
end, 70000)
check("service recovers on the next use", recover_err == nil and svc2 ~= nil, recover_err)

if S.finish() > 0 then
  os.exit(1)
end
