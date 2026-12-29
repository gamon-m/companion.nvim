-- PINS.md format: append and parse saved answers in one place.

local util = require("companion.util")

local M = {}

function M.path(root)
  return vim.fs.joinpath(root, "PINS.md")
end

function M.key(question, answer)
  return (question or "") .. "\n" .. ((answer or ""):gsub("%s+$", ""))
end

-- Append one answer block. Returns ok, err, path.
function M.append(root, question, answer)
  local path = M.path(root)
  local exists = util.file_readable(path)
  local content = exists and (util.read_file(path) or "") or ""
  if content == "" then
    content = "# Pinned answers\n\n"
  elseif content:sub(-1) ~= "\n" then
    content = content .. "\n\n"
  end
  local q = (question and question ~= "") and question or "(no question)"
  if q:sub(1, 1) == "#" then
    q = " " .. q
  end
  local entry = "## " .. q .. "\n\n" .. ((answer or ""):gsub("%s+$", "")) .. "\n\n---\n\n"
  local ok, err = pcall(util.write_file, path, content .. entry)
  if not ok then
    return false, err
  end
  return true, nil, path
end

function M.entries(root)
  local content = util.read_file(M.path(root))
  local out = {}
  if not content then
    return out
  end
  local pos = 1
  while true do
    local s, e, question = content:find("## ([^\r\n]*)\r?\n", pos)
    if not s then
      break
    end
    local next_header = content:find("\n## ", e + 1, true) or (#content + 1)
    local body = content:sub(e + 1, next_header - 1)
    body = body:gsub("\n%-%-%-\n?%s*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    out[#out + 1] = { question = question, answer = body }
    pos = e + 1
  end
  return out
end

function M.keys(root)
  local set = {}
  for _, entry in ipairs(M.entries(root)) do
    set[M.key(entry.question, entry.answer)] = true
  end
  return set
end

return M
