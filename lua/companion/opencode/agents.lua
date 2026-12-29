-- Agents, skills and models lookups for a project location.

local http = require("companion.opencode.http")
local util = require("companion.util")

local M = {}

local function location_query(root, extra)
  local params = { ["location[directory]"] = root }
  for k, v in pairs(extra or {}) do
    params[k] = v
  end
  return util.query(params)
end

function M.agents(service, root, cb)
  http.request(service, "GET", "/api/agent?" .. location_query(root), nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data or {})
  end)
end

function M.agent(service, root, id, cb)
  local path = "/api/agent/" .. util.url_encode(id) .. "?" .. location_query(root)
  http.request(service, "GET", path, nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data)
  end)
end

local skills_settled = {}

local function skills_signature(list)
  local parts = {}
  for _, skill in ipairs(list) do
    parts[#parts + 1] = tostring(skill.id) .. "|" .. tostring(skill.path)
  end
  table.sort(parts)
  return table.concat(parts, ";")
end

function M.invalidate(root)
  if root then
    skills_settled[root] = nil
  else
    skills_settled = {}
  end
end

function M.skills(service, root, cb)
  -- OpenCode scans skills lazily per location: for a brand-new project the list
  -- grows from empty to a couple of built-ins to the full set over a few hundred
  -- milliseconds. Poll until the list is non-empty, unchanged for two checks and
  -- at least a second has passed, then remember that this location has settled.
  local uv = vim.uv or vim.loop
  local started = uv.hrtime()
  local attempts = 0
  local previous = nil
  local stable = 0
  local function fetch()
    attempts = attempts + 1
    http.request(service, "GET", "/api/skill?" .. location_query(root), nil, function(err, res)
      if err then
        cb(err)
        return
      end
      local data = res.json and res.json.data or {}
      if skills_settled[root] then
        cb(nil, data)
        return
      end
      local signature = skills_signature(data)
      if #data > 0 and signature == previous then
        stable = stable + 1
      else
        stable = 0
        previous = signature
      end
      local elapsed_ms = (uv.hrtime() - started) / 1e6
      if (#data > 0 and stable >= 2 and elapsed_ms >= 1000) or attempts >= 12 then
        skills_settled[root] = true
        cb(nil, data)
        return
      end
      vim.defer_fn(fetch, 250)
    end)
  end
  fetch()
end

function M.models(service, root, cb)
  local path = "/api/model?" .. location_query(root, { types = "chat" })
  http.request(service, "GET", path, nil, function(err, res)
    if err then
      cb(err)
      return
    end
    cb(nil, res.json and res.json.data or {})
  end)
end

function M.model_ref(model)
  if not model then
    return nil
  end
  local ref = {
    id = model.id or model.modelID,
    providerID = model.providerID,
  }
  if model.variant and model.variant ~= "" then
    ref.variant = model.variant
  end
  return ref
end

function M.model_ref_string(model)
  if not model then
    return ""
  end
  local provider = model.providerID or "?"
  local id = model.id or model.modelID or "?"
  local label = provider .. "/" .. id
  if model.variant and model.variant ~= "" then
    label = label .. "#" .. model.variant
  end
  return label
end

return M
