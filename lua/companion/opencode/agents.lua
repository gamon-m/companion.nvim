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
  -- OpenCode scans skills lazily per location: the first lookups for a brand-new
  -- project return partial lists (0, then a few, then everything). Keep polling
  -- until two responses agree, then remember that this location has settled.
  local attempts = 0
  local previous = nil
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
      -- Only trust a stable, non-empty list: a fresh location can return an
      -- empty or partial list for a few hundred milliseconds before settling.
      if not (signature == previous and #data > 0) and attempts < 8 then
        previous = signature
        vim.defer_fn(fetch, 250)
        return
      end
      skills_settled[root] = true
      cb(nil, data)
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
