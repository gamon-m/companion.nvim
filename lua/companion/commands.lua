-- Ask box commands: /new, /sessions, /model.

local agents = require("companion.opencode.agents")
local app = require("companion.app")
local errors = require("companion.errors")
local notify = require("companion.ui.notify")
local picker = require("companion.ui.picker")
local sessions = require("companion.opencode.sessions")

local M = {}

local function run_new(svc, ctx)
  sessions.create_new(svc, ctx.root, function(err, _active)
    if err then
      notify.error("Could not start a new session: " .. errors.message(err))
      return
    end
    app.session_changed("new", svc)
    notify.info("New session started.")
  end)
end

local function run_sessions(svc, ctx)
  sessions.list_sessions(svc, ctx.root, function(err, list)
    if err then
      notify.error("Could not list sessions: " .. errors.message(err))
      return
    end
    if not list or #list == 0 then
      notify.info("No sessions for this project yet.")
      return
    end
    local current_id = sessions.current() and sessions.current().id
    local items = {}
    for _, s in ipairs(list) do
      local title = s.title or "(untitled)"
      local model = s.model and agents.model_ref_string(s.model) or "default model"
      local updated = ""
      if s.time and type(s.time.updated) == "number" then
        updated = os.date("%Y-%m-%d %H:%M", math.floor(s.time.updated / 1000))
      end
      items[#items + 1] = {
        id = s.id,
        title = title,
        label = (s.id == current_id and "* " or "  ") .. title .. "  |  " .. model .. "  |  " .. updated,
        filter_text = title .. " " .. model,
      }
    end
    picker.open({
      title = " Project sessions ",
      items = items,
      footer = " j/k move  Enter switch  / filter  q close ",
      render = function(item)
        return item.label
      end,
      on_select = function(item)
        sessions.switch(svc, ctx.root, item.id, function(err2, _active)
          if err2 then
            notify.error("Could not switch session: " .. errors.message(err2))
            return
          end
          app.session_changed("switch", svc)
          notify.info("Switched to: " .. item.title)
        end)
      end,
    })
  end)
end

local function run_model(svc, ctx)
  sessions.ensure_session(svc, ctx.root, function(err, active)
    if err then
      notify.error("Could not load the session: " .. errors.message(err))
      return
    end
    agents.models(svc, ctx.root, function(merr, models)
      if merr then
        notify.error("Could not list models: " .. errors.message(merr))
        return
      end
      local items = {}
      for _, m in ipairs(models or {}) do
        local id = m.id or m.modelID
        local variants = m.variants
        if type(variants) == "table" and #variants > 0 then
          for _, variant in ipairs(variants) do
            local ref = { id = id, providerID = m.providerID, variant = variant.id }
            local label = agents.model_ref_string(ref)
            items[#items + 1] = {
              ref = ref,
              label = label,
              filter_text = (m.name or "") .. " " .. label,
            }
          end
        else
          local ref = { id = id, providerID = m.providerID }
          local label = agents.model_ref_string(ref)
          items[#items + 1] = {
            ref = ref,
            label = label,
            filter_text = (m.name or "") .. " " .. label,
          }
        end
      end
      table.sort(items, function(a, b)
        return a.label < b.label
      end)
      local current_model = active.session and active.session.model
      local current_label = current_model and agents.model_ref_string(current_model) or ""
      picker.open({
        title = " Models ",
        items = items,
        footer = " j/k move  Enter select  / filter  q close ",
        render = function(item)
          return (item.label == current_label and "* " or "  ") .. item.label
        end,
        on_select = function(item)
          sessions.set_model(svc, active.id, item.ref, function(serr)
            if serr then
              notify.error("Could not switch model: " .. errors.message(serr))
              return
            end
            notify.info("Model set to " .. item.label)
          end)
        end,
      })
    end)
  end)
end

function M.run(name, ctx)
  app.with_service(function(svc)
    if name == "new" then
      run_new(svc, ctx)
    elseif name == "sessions" then
      run_sessions(svc, ctx)
    elseif name == "model" then
      run_model(svc, ctx)
    else
      notify.error("Unknown command: /" .. tostring(name))
    end
  end)
end

return M
