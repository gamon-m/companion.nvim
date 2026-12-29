-- Structured errors shared by transport and controller modules.

local M = {}

local mt = {
  __tostring = function(self)
    return tostring(self.message or self.kind or "error")
  end,
}

function M.new(kind, message, extra)
  local e = { kind = kind, message = message }
  if extra then
    for k, v in pairs(extra) do
      e[k] = v
    end
  end
  return setmetatable(e, mt)
end

function M.message(err, fallback)
  if type(err) == "table" then
    return tostring(err.message or err.type or fallback or "unknown error")
  end
  if err == nil then
    return tostring(fallback or "unknown error")
  end
  return tostring(err)
end

function M.is(err, kind)
  return type(err) == "table" and err.kind == kind
end

function M.status(err)
  return type(err) == "table" and err.status or nil
end

return M
