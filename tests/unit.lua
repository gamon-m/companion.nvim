-- Headless unit tests for pure logic.
-- Run: nvim --headless -u NONE -l tests/unit.lua

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fs.dirname(vim.fs.dirname(script))
vim.opt.runtimepath:prepend(repo)

local util = require("companion.util")
local root = require("companion.root")
local config = require("companion.config")
local messages = require("companion.opencode.messages")
local sessions = require("companion.opencode.sessions")
local pins = require("companion.opencode.pins")
local pins_file = require("companion.pins_file")
local form_model = require("companion.form_model")
local agents = require("companion.opencode.agents")

local tests = {}
local failed = 0

local function test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

local function eq(actual, expected, label)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        label or "values differ",
        vim.inspect(expected),
        vim.inspect(actual)
      ),
      2
    )
  end
end

local function ok(cond, label)
  if not cond then
    error(label or "expected truthy value", 2)
  end
end

-- ------------------------------------------------------------------ util

test("base64 encodes with and without padding", function()
  eq(util.b64encode("opencode:secret"), "b3BlbmNvZGU6c2VjcmV0")
  eq(util.b64encode("a"), "YQ==")
  eq(util.b64encode("ab"), "YWI=")
  eq(util.b64encode("abc"), "YWJj")
  eq(util.b64encode(""), "")
end)

test("url encoding and query building", function()
  eq(util.url_encode("C:/Users/me/My Project"), "C%3A%2FUsers%2Fme%2FMy%20Project")
  eq(util.url_encode("Interrupted by user"), "Interrupted%20by%20user")
  local q = util.query({ ["location[directory]"] = "C:/a b", types = "chat" })
  eq(q, "location%5Bdirectory%5D=C%3A%2Fa%20b&types=chat")
end)

test("trim and json helpers", function()
  eq(util.trim("  hi \n"), "hi")
  eq(util.decode("{bad"), nil)
  local decoded = util.decode('{"a":1}')
  eq(decoded.a, 1)
end)

test("file_uri encodes spaces and carries a line range", function()
  local dir = vim.fs.joinpath(vim.env.TEMP or "/tmp", "companion unit uri")
  vim.fn.mkdir(dir, "p")
  local file = vim.fs.joinpath(dir, "a b.lua")
  util.write_file(file, "x\n")
  local abs = vim.fs.normalize(vim.fn.fnamemodify(file, ":p")):gsub("\\", "/")
  if abs:sub(1, 1) ~= "/" then
    abs = "/" .. abs
  end
  local expected = "file://" .. abs:gsub(" ", "%%20")
  eq(util.file_uri(file), expected)
  eq(util.file_uri(file, 3, 5), expected .. "?start=3&end=5")
  eq(util.file_uri(file, 7), expected .. "?start=7&end=7")
  vim.fn.delete(dir, "rf")
end)

-- ------------------------------------------------------------------ root

test("root detects nearest project marker", function()
  local base = vim.fs.joinpath(vim.env.TEMP or "/tmp", "companion-unit-root-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000)))
  local proj = vim.fs.joinpath(base, "proj")
  local nested = vim.fs.joinpath(proj, "src", "deep")
  vim.fn.mkdir(vim.fs.joinpath(proj, ".git"), "p")
  vim.fn.mkdir(nested, "p")
  local file = vim.fs.joinpath(nested, "file.lua")
  util.write_file(file, "-- test\n")
  eq(root.detect(file), vim.fs.normalize(proj))
  eq(root.detect(nested), vim.fs.normalize(proj))

  local proj2 = vim.fs.joinpath(base, "proj2")
  vim.fn.mkdir(vim.fs.joinpath(proj2, "sub"), "p")
  util.write_file(vim.fs.joinpath(proj2, "opencode.json"), "{}\n")
  eq(root.detect(vim.fs.joinpath(proj2, "sub")), vim.fs.normalize(proj2))

  local nomark = vim.fs.joinpath(base, "nomark", "sub")
  vim.fn.mkdir(nomark, "p")
  eq(root.detect(nomark), root.cwd())

  -- buffer based lookup
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = ""
  vim.api.nvim_buf_set_name(buf, file)
  eq(root.for_buf(buf), vim.fs.normalize(proj))
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(base, "rf")
end)

-- ------------------------------------------------------------------ messages

local function assistant(id, parts, time)
  local content = {}
  for _, part in ipairs(parts) do
    content[#content + 1] = part
  end
  return {
    id = id,
    type = "assistant",
    time = { created = time or 1, completed = (time or 1) + 1 },
    content = content,
  }
end

test("text_of joins text parts and ignores reasoning and tools", function()
  local msg = assistant("m1", {
    { type = "reasoning", text = "thinking" },
    { type = "text", text = "first" },
    { type = "tool", name = "read", state = { status = "completed", content = { { type = "text", text = "file" } } } },
    { type = "text", text = "second" },
    { type = "text", text = "" },
  })
  eq(messages.text_of(msg), "first\nsecond")
  eq(messages.text_of({ content = {} }), "")
  eq(messages.text_of(nil), "")
end)

test("tool_calls extracts names, states and output", function()
  local msg = assistant("m1", {
    {
      type = "tool",
      id = "call_1",
      name = "edit",
      state = {
        status = "error",
        input = { filePath = "x.lua" },
        error = { type = "permission.rejected", message = "Permission denied: edit" },
        content = {},
      },
    },
  })
  local calls = messages.tool_calls(msg)
  eq(#calls, 1)
  eq(calls[1].name, "edit")
  eq(calls[1].status, "error")
  eq(calls[1].error.type, "permission.rejected")
end)

test("final_answer joins every assistant text of the newest turn", function()
  local list = {
    { id = "u1", type = "user", text = "first" },
    assistant("a1", { { type = "text", text = "old answer" } }, 10),
    { id = "i1", type = "idle", outcome = "succeeded" },
    { id = "u2", type = "user", text = "second" },
    assistant("a2", { { type = "tool", name = "read", state = { status = "completed" } } }, 20),
    assistant("a3", { { type = "text", text = "tool preamble" } }, 21),
    assistant("a4", { { type = "reasoning", text = "hmm" }, { type = "text", text = "done" } }, 22),
    { id = "i2", type = "idle", outcome = "succeeded" },
  }
  local answer = messages.final_answer(list)
  eq(answer.messageID, "a4")
  eq(answer.answer, "tool preamble\ndone")
end)

test("turn_text joins a tool-split turn and stops at the user boundary", function()
  local list = {
    { id = "u0", type = "user", text = "earlier" },
    assistant("a0", { { type = "text", text = "old" } }, 1),
    { id = "u1", type = "user", text = "why" },
    assistant("a1", { { type = "text", text = "explanation" } }, 2),
    assistant("a2", { { type = "tool", name = "edit", state = { status = "completed" } } }, 3),
    assistant("a3", { { type = "text", text = "anything else failing?" } }, 4),
  }
  eq(messages.turn_text(list, 5), "explanation")
  eq(messages.turn_text(list, 6), "explanation\nanything else failing?")
  eq(messages.turn_text(list, 2), "old")
end)

test("final_answer returns nil for a pure action with no prose", function()
  local list = {
    { id = "u1", type = "user", text = "edit the file" },
    assistant("a1", { { type = "reasoning", text = "plan" } }, 1),
    assistant("a2", { { type = "tool", name = "edit", state = { status = "completed" } } }, 2),
    { id = "i1", type = "idle", outcome = "succeeded" },
  }
  eq(messages.final_answer(list), nil)
end)

test("history lists one combined entry per turn, newest first", function()
  local list = {
    { id = "u1", type = "user", text = "q1" },
    assistant("a1", { { type = "text", text = "answer 1" } }, 10),
    { id = "i1", type = "idle", outcome = "succeeded" },
    { id = "u2", type = "user", text = "q2" },
    assistant("a2", { { type = "tool", name = "read", state = { status = "completed" } } }, 20),
    assistant("a3", { { type = "text", text = "answer 2a" } }, 21),
    assistant("a4", { { type = "text", text = "answer 2b" } }, 22),
    { id = "u3", type = "user", text = "q3" },
    assistant("a5", { { type = "text", text = "answer 3" } }, 30),
  }
  local history = messages.history(list)
  eq(#history, 3)
  eq(history[1].messageID, "a5")
  eq(history[1].question, "q3")
  eq(history[1].answer, "answer 3")
  eq(history[2].messageID, "a4")
  eq(history[2].question, "q2")
  eq(history[2].answer, "answer 2a\nanswer 2b")
  eq(history[3].messageID, "a1")
  eq(history[3].question, "q1")
  eq(history[3].answer, "answer 1")
end)

-- ------------------------------------------------------------------ pins

test("normalize tolerates missing or malformed metadata", function()
  eq(pins.normalize(nil), {})
  eq(pins.normalize({}), {})
  eq(pins.normalize({ companion = { pins = "nope" } }), {})
  local list = pins.normalize({
    companion = {
      pins = {
        { pinID = "p1", messageID = "m1", question = "q", saved = true, addedAt = 5 },
        { messageID = "" },
        { pinID = "p2", messageID = "m2", saved = "yes" },
      },
    },
  })
  eq(#list, 2)
  eq(list[1].pinID, "p1")
  eq(list[1].saved, true)
  eq(list[2].saved, false)
  eq(type(list[2].addedAt), "number")
end)

test("next_id increments the highest pN", function()
  eq(pins.next_id({}), "p1")
  eq(pins.next_id({ { pinID = "p1" }, { pinID = "p3" }, { pinID = "x" } }), "p4")
end)

test("companion metadata and merge preserve unknown keys", function()
  local list = {
    { pinID = "p1", messageID = "m1", question = "why?", saved = false, addedAt = 100, answer = "ignored" },
  }
  local meta = pins.companion_metadata(list)
  eq(meta.version, 1)
  eq(meta.active, true)
  eq(#meta.pins, 1)
  eq(meta.pins[1].pinID, "p1")
  eq(meta.pins[1].answer, nil)

  local current = { other = { keep = true }, companion = { version = 1, pins = { { pinID = "old" } } } }
  local merged = pins.merge_metadata(current, list, true)
  eq(merged.other, { keep = true })
  eq(merged.companion.pins[1].pinID, "p1")
  eq(current.companion.pins[1].pinID, "old")

  -- empty pins must encode as a JSON array, not an object, and companion as an object
  local encoded = util.encode({ metadata = pins.merge_metadata(vim.empty_dict(), {}, true) })
  ok(encoded:find('"pins":%[%]'), "empty pins encode as []: " .. encoded)
  ok(encoded:find('"companion":{'), "companion encodes as object: " .. encoded)
end)

test("state map stores and replaces session ids per root", function()
  local path = vim.fs.joinpath(vim.env.TEMP or "/tmp", "companion-unit-state-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. ".json")
  config.get().state_file = path
  eq(sessions.saved_id("E:/proj/a"), nil)
  sessions.save_id("E:/proj/a", "ses_a")
  sessions.save_id("E:/proj/b", "ses_b")
  eq(sessions.saved_id("E:/proj/a"), "ses_a")
  eq(sessions.saved_id("E:/proj/b"), "ses_b")
  sessions.save_id("E:/proj/a", "ses_a2")
  eq(sessions.saved_id("E:/proj/a"), "ses_a2")
  sessions.save_id("E:/proj/a", nil)
  eq(sessions.saved_id("E:/proj/a"), nil)
  eq(sessions.saved_id("E:/proj/b"), "ses_b")
  util.write_file(path, "not json")
  eq(sessions.saved_id("E:/proj/a"), nil)
  os.remove(path)
  config.get().state_file = nil
end)

-- ------------------------------------------------------------------ agents

test("model references and labels", function()
  local model = {
    id = "deepseek-v4.1-flash",
    modelID = "deepseek-v4.1-flash",
    providerID = "opencode-go",
  }
  eq(agents.model_ref(model), { id = "deepseek-v4.1-flash", providerID = "opencode-go" })
  eq(agents.model_ref_string(model), "opencode-go/deepseek-v4.1-flash")
  local with_variant = vim.tbl_extend("force", agents.model_ref(model), { variant = "low" })
  eq(agents.model_ref_string(with_variant), "opencode-go/deepseek-v4.1-flash#low")
end)

-- ------------------------------------------------------------------ pins file

test("pins_file appends, parses and round-trips PINS.md entries", function()
  local dir = vim.fs.joinpath(vim.env.TEMP or "/tmp", "companion-unit-pins-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000)))
  vim.fn.mkdir(dir, "p")
  local written, err = pins_file.append(dir, "first?", "answer one")
  eq(written, true, err)
  local path = pins_file.path(dir)
  eq(util.read_file(path), "# Pinned answers\n\n## first?\n\nanswer one\n\n---\n\n")

  local appended = pins_file.append(dir, "# hash question", "two\nlines")
  eq(appended, true)
  local content = util.read_file(path)
  ok(content:find("##  # hash question\n\ntwo\nlines\n\n---\n\n", 1, true) ~= nil, content)

  local entries = pins_file.entries(dir)
  eq(#entries, 2)
  eq(entries[1].question, "first?")
  eq(entries[1].answer, "answer one")
  eq(entries[2].question, " # hash question")
  eq(entries[2].answer, "two\nlines")
  local keys = pins_file.keys(dir)
  ok(keys[pins_file.key("first?", "answer one")], "saved key present")
  ok(keys[pins_file.key("first?", "answer one\n")], "trailing answer whitespace ignored")

  -- Existing file without a trailing newline gets separated.
  util.write_file(path, "# Pinned answers\n\n## old\n\nold answer\n\n---")
  appended = pins_file.append(dir, "new?", "fresh")
  eq(appended, true)
  content = util.read_file(path)
  ok(content:find("---\n\n## new?\n\nfresh\n\n---\n\n", 1, true) ~= nil, content)
  eq(#pins_file.entries(dir), 2)
  vim.fn.delete(dir, "rf")
end)

-- ------------------------------------------------------------------ forms

test("form field visibility, options and validation", function()
  local form = form_model
  eq(form.field_visible({ hidden = true }, {}), false)
  eq(form.field_visible({ when = { { key = "a", op = "eq", value = "x" } } }, { a = "x" }), true)
  eq(form.field_visible({ when = { { key = "a", op = "eq", value = "x" } } }, { a = "y" }), false)
  eq(form.field_visible({ when = { { key = "a", op = "neq", value = "x" } } }, { a = "y" }), true)
  eq(
    form.first_field({
      { key = "hidden", hidden = true },
      { key = "q0" },
      { key = "q1" },
    }, {}),
    2
  )
  eq(form.next_field({ { key = "q0" }, { key = "q1" } }, 1, {}), 2)
  eq(form.needs_input({ type = "string" }), true)
  eq(form.needs_input({ type = "string", options = { { value = "x" } } }), false)
  eq(form.needs_input({ type = "number" }), true)
  eq(form.needs_input({ type = "integer" }), true)
  eq(form.needs_input({ type = "boolean" }), false)

  local opts = form.build_options({
    type = "string",
    options = {
      { value = "Casual", label = "Casual", description = "informal" },
      { value = "Formal", label = "Formal" },
    },
    custom = true,
  })
  eq(#opts, 3)
  eq(opts[1].value, "Casual")
  eq(opts[2].label, "Formal")
  eq(opts[3].custom, true)

  local bool = form.build_options({ type = "boolean" })
  eq(bool[1].value, true)
  eq(bool[2].value, false)

  local multi = form.build_options({
    type = "multiselect",
    options = { { value = "a", label = "A" } },
    custom = true,
  }, { "own" })
  eq(multi[1].value, "a")
  eq(multi[2].value, "own")
  eq(multi[3].opens_input, true)
  eq(multi[4].sentinel, "done")
  local picked = form.collect_multiselect(multi, { a = true, own = true })
  eq(#picked, 2)
  eq(picked[1], "a")
  eq(picked[2], "own")

  local value, verr = form.validate_input({ type = "string" }, " hello ")
  eq(value, "hello")
  eq(verr, nil)
  local empty, empty_err = form.validate_input({ type = "string" }, "  ")
  eq(empty, nil)
  ok(empty_err ~= nil, "empty input rejected")
  local num, nerr = form.validate_input({ type = "integer", minimum = 1, maximum = 5 }, "3")
  eq(num, 3)
  eq(nerr, nil)
  local _, bad = form.validate_input({ type = "integer" }, "2.5")
  ok(bad ~= nil, "non-integer rejected")
  local _, small = form.validate_input({ type = "number", minimum = 2 }, "1")
  ok(small ~= nil, "below minimum rejected")
end)

-- ------------------------------------------------------------------ runner

for _, t in ipairs(tests) do
  local success, err = pcall(t.fn)
  if success then
    print("ok   " .. t.name)
  else
    failed = failed + 1
    print("FAIL " .. t.name .. "\n     " .. tostring(err):gsub("\n", "\n     "))
  end
end

print(string.format("\n%d passed, %d failed", #tests - failed, failed))
if failed > 0 then
  os.exit(1)
end
