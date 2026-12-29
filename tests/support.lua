-- Shared harness helpers for the integration and UI tests.

local M = {}

local passed, failed = 0, 0

function M.check(name, cond, detail)
  if cond then
    passed = passed + 1
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. (detail ~= nil and (" :: " .. tostring(detail)) or ""))
  end
  io.stdout:flush()
end

function M.finish()
  print(string.format("\n%d passed, %d failed", passed, failed))
  io.stdout:flush()
  return failed
end

function M.wait(pred, timeout)
  return vim.wait(timeout or 120000, pred, 50)
end

function M.await(fn, timeout)
  local done, ra, rb, rc = false, nil, nil, nil
  fn(function(a, b, c)
    ra, rb, rc = a, b, c
    done = true
  end)
  if not M.wait(function()
    return done
  end, timeout or 120000) then
    error("await timed out")
  end
  return ra, rb, rc
end

function M.bmap(lhs, mode)
  local m = vim.fn.maparg(lhs, mode or "n", false, true)
  assert(m and m.callback, "no mapping " .. tostring(lhs) .. " in " .. tostring(mode))
  return m.callback
end

function M.press(lhs, mode)
  M.bmap(lhs, mode)()
end

function M.title_of(win)
  local t = vim.api.nvim_win_get_config(win).title
  if type(t) == "string" then
    return t
  end
  local out = ""
  for _, chunk in ipairs(t or {}) do
    out = out .. tostring(type(chunk) == "table" and chunk[1] or chunk)
  end
  return out
end

function M.find_win_by_title(text)
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) and M.title_of(w):find(text, 1, true) then
      return w
    end
  end
  return nil
end

function M.win_lines(win)
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
end

-- Create a scratch project with the shipped OpenCode assets and sample files.
-- opts.learning adds learning/concepts.md.
function M.setup_scratch(repo, prefix, opts)
  opts = opts or {}
  local util = require("companion.util")
  local base = vim.fs.joinpath(vim.env.TEMP or "/tmp", "opencode", prefix .. "-" .. os.date("%Y%m%d-%H%M%S"))
  vim.fn.mkdir(vim.fs.joinpath(base, "src"), "p")
  local function copy(rel_src, rel_dst)
    vim.fn.mkdir(vim.fs.dirname(vim.fs.joinpath(base, rel_dst)), "p")
    util.write_file(vim.fs.joinpath(base, rel_dst), assert(util.read_file(vim.fs.joinpath(repo, rel_src))))
  end
  copy("opencode/agents/companion.md", ".opencode/agents/companion.md")
  copy("opencode/agents/companion-ask.md", ".opencode/agents/companion-ask.md")
  copy("opencode/skills/project-plan/SKILL.md", ".opencode/skills/project-plan/SKILL.md")
  util.write_file(vim.fs.joinpath(base, "opencode.json"), "{}\n")
  util.write_file(
    vim.fs.joinpath(base, "src", "sample.lua"),
    "local M = {}\n\nfunction M.add(a, b)\n  return a + b\nend\n\nreturn M\n"
  )
  if opts.learning then
    vim.fn.mkdir(vim.fs.joinpath(base, "learning"), "p")
    util.write_file(vim.fs.joinpath(base, "learning", "concepts.md"), "# Concepts\n")
  end
  return base
end

return M
