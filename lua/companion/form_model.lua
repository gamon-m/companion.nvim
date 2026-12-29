-- Pure choice-form logic: field visibility, ordering, options and validation.

local util = require("companion.util")

local M = {}

function M.wrap_text(text, width)
  width = math.max(10, width)
  local out = {}
  for _, raw in ipairs(vim.split(text or "", "\n", { plain = true })) do
    if raw == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for _, word in ipairs(vim.split(raw, " ", { plain = true })) do
        if word ~= "" then
          if line == "" then
            line = word
          elseif vim.fn.strchars(line) + 1 + vim.fn.strchars(word) <= width then
            line = line .. " " .. word
          else
            out[#out + 1] = line
            line = word
          end
        end
      end
      out[#out + 1] = line
    end
  end
  if #out == 0 then
    out[1] = ""
  end
  return out
end

function M.field_visible(field, answers)
  if field.hidden then
    return false
  end
  for _, cond in ipairs(field.when or {}) do
    local value = answers[cond.key]
    if cond.op == "eq" and value ~= cond.value then
      return false
    elseif cond.op == "neq" and value == cond.value then
      return false
    end
  end
  return true
end

function M.first_field(fields, answers)
  for i, field in ipairs(fields or {}) do
    if M.field_visible(field, answers) then
      return i
    end
  end
  return nil
end

function M.next_field(fields, pos, answers)
  for i = pos + 1, #(fields or {}) do
    if M.field_visible(fields[i], answers) then
      return i
    end
  end
  return nil
end

function M.field_position(form, pos, answers)
  local total, number = 0, 1
  for i, field in ipairs(form.fields or {}) do
    if M.field_visible(field, answers) then
      total = total + 1
      if i <= pos then
        number = total
      end
    end
  end
  return number, math.max(total, 1)
end

function M.needs_input(field)
  if field.type == "string" then
    return not (type(field.options) == "table" and #field.options > 0)
  end
  return field.type == "number" or field.type == "integer"
end

function M.build_options(field, multi_custom)
  local opts = {}
  if field.type == "boolean" then
    opts[#opts + 1] = { label = "Yes", value = true }
    opts[#opts + 1] = { label = "No", value = false }
    return opts
  end
  for _, option in ipairs(field.options or {}) do
    opts[#opts + 1] = {
      label = option.label or option.value or "?",
      description = option.description,
      value = option.value ~= nil and option.value or option.label,
    }
  end
  if field.type == "multiselect" then
    for _, text in ipairs(multi_custom or {}) do
      opts[#opts + 1] = {
        label = text,
        description = "Your own answer",
        value = text,
        custom_entry = true,
      }
    end
    if field.custom then
      opts[#opts + 1] = {
        label = "Type your own answer",
        description = "Write a custom choice.",
        opens_input = true,
      }
    end
    opts[#opts + 1] = { label = "Done", value = "__done__", sentinel = "done" }
  elseif field.custom then
    opts[#opts + 1] = {
      label = "Type your own answer",
      description = "Write a custom choice.",
      custom = true,
    }
  end
  return opts
end

function M.collect_multiselect(options, checked)
  local values = {}
  for _, opt in ipairs(options or {}) do
    if not opt.sentinel and not opt.opens_input and checked[opt.value] then
      values[#values + 1] = opt.value
    end
  end
  return values
end

-- Validate and normalize free-typed input for a field. Returns value, err_message.
function M.validate_input(field, text)
  local trimmed = util.trim(text)
  if trimmed == "" then
    return nil, "Type an answer first, or press Esc to go back."
  end
  if field.type == "number" or field.type == "integer" then
    local num = tonumber(trimmed)
    if not num then
      return nil, "Enter a number."
    end
    if field.type == "integer" and num % 1 ~= 0 then
      return nil, "Enter a whole number."
    end
    if type(field.minimum) == "number" and num < field.minimum then
      return nil, "Must be at least " .. tostring(field.minimum) .. "."
    end
    if type(field.maximum) == "number" and num > field.maximum then
      return nil, "Must be at most " .. tostring(field.maximum) .. "."
    end
    return num, nil
  end
  return trimmed, nil
end

return M
