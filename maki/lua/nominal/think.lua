-- /thinking-default: how long each model thinks when a chat starts with it or changes to it (~/.nominal/thinking.json).
-- /thinking still changes the chat that is open. Without a setting nothing here does anything: "high", as ever.
local util = require("nominal.util")
local M = {}

local FILE = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "thinking.json")
local LEVELS = { "off", "low", "medium", "high", "xhigh", "max" }
local BASE = "high"
-- `nominal fast` and workers with an effort of their own: what was asked for stays. One that is no level is left out here, not
-- handed on: maki would send it to a model that refuses it (a level the model has not is taken as the nearest it has)
local function asked()
  if util.env("NOMINAL_FAST") then
    return "off"
  end
  local effort = util.env("NOMINAL_EFFORT")
  effort = effort and effort:lower()
  return effort and table.find(LEVELS, effort) and effort or nil
end
local ASKED = asked()

-- { all = level or nil, models = { ["provider/id"] = level } }, read every time: other windows change it too
local function read()
  local file = util.read_json(FILE) or {}
  local out = { all = table.find(LEVELS, file.all) and file.all or nil, models = {} }
  for spec, level in pairs(type(file.models) == "table" and file.models or {}) do
    if type(spec) == "string" and table.find(LEVELS, level) then
      out.models[spec] = level
    end
  end
  return out
end

local function level_in(config, spec)
  if config.models[spec] then
    return config.models[spec]
  end
  return config.all or next(config.models) and BASE or nil
end

-- What a model starts with, nil when nothing was ever set
function M.level(spec)
  return not ASKED and level_in(read(), spec) or nil
end

-- For the setup of maki, before there is a chat
function M.start()
  return ASKED or M.level(util.start_model()) or BASE
end

-- The same for maki.model.set together with the model: nil too for one that doesn't think, which would refuse it
function M.with(spec)
  local m = maki.model.info(spec)
  return m and m.supports_thinking and M.level(spec) or nil
end

-- ---- A chat gets it with its first model, and with every other one that is chosen

local known = {} -- chat -> the model it had when it was last looked at

local function look(session)
  if ASKED or not session then
    return
  end
  maki.async.spawn(function()
    -- Only the chat in front can be set. One that got another model behind it has its turn when it comes to the front
    if session ~= maki.session.current() then
      return
    end
    local m = maki.model.get()
    if not m or session ~= maki.session.current() or known[session] == m.spec then
      return
    end
    local before = known[session]
    known[session] = m.spec
    -- An earlier chat that was opened again goes on as it was
    if not before and #(maki.session.messages({ last = 1 }) or {}) > 0 then
      return
    end
    local level = m.supports_thinking and M.level(m.spec)
    if level and level ~= m.thinking then
      maki.model.set({ thinking = level })
    end
  end)
end

maki.api.create_autocmd({ "SessionFocusChanged", "ModelChanged" }, {
  callback = function(ev)
    look(ev.data.session_id)
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    known[ev.data.session_id or ""] = nil
  end,
})

-- ---- Choosing

-- spec nil: all models without a level of their own. level nil: none of its own any more
local function save(spec, level)
  local config = read()
  if spec then
    config.models[spec] = level
  else
    config.all = level
  end
  util.write_json(FILE, { all = config.all, models = next(config.models) and config.models or nil })
  -- The open chat has it at once
  local m = maki.model.get()
  if m and m.supports_thinking and (not spec or spec == m.spec) and not ASKED then
    local now = level_in(config, m.spec) or BASE
    if now ~= m.thinking then
      maki.model.set({ thinking = now })
    end
  end
end

-- The levels a model really has are only known of the one in use; another takes the nearest it has
local function pick_level(row, m)
  local levels = LEVELS
  if m and row.spec == m.spec then
    levels = {}
    for _, o in ipairs(m.thinking_options) do
      if table.find(LEVELS, o.name) and (o.sends or o.name) == o.name then
        levels[#levels + 1] = o.name
      end
    end
  end
  local items, cursor = {}, 1
  if row.spec then
    items[1] = { label = "like all others", detail = row.others }
  end
  for _, level in ipairs(levels) do
    items[#items + 1] = { label = level, level = level, detail = level == "off" and "no thinking" or nil }
    if level == row.level then
      cursor = #items
    end
  end
  local r = require("maki.list_picker").open(items, { title = " " .. row.label .. (row.spec and " starts" or " start") .. " with ", cursor = cursor })
  if r.type == "choice" and r.item then
    save(row.spec, r.item.level)
  end
end

local opened = false
local function open()
  if opened then
    return
  end
  opened = true
  local ok, err = pcall(function()
    local cursor = 1
    while true do
      local config, m = read(), maki.model.get()
      local others = config.all or BASE
      local items = { { label = "All other models", level = others, detail = others } }
      local function add(spec)
        local level = config.models[spec]
        items[#items + 1] = {
          label = spec, spec = spec, level = level, others = others,
          detail = (level or "like all others") .. (m and spec == m.spec and " · in use" or ""),
        }
      end
      if m and m.supports_thinking then
        add(m.spec)
      end
      for _, spec in ipairs(maki.model.available() or {}) do
        local i = (not m or spec ~= m.spec) and maki.model.info(spec)
        if i and i.supports_thinking then
          add(spec)
        end
      end
      local r = require("maki.list_picker").open(items, { title = " How long models think at first · type to search ", cursor = cursor })
      if r.type ~= "choice" or not r.item then
        return
      end
      cursor = table.find(items, r.item) or 1
      pick_level(r.item, m)
    end
  end)
  opened = false
  if not ok then
    error(err)
  end
end

maki.api.register_command({
  name = "/thinking-default",
  description = "How long each model thinks at first. With a level (off, low, medium, high, xhigh, max): for the model in use",
  nargs = "?",
  handler = function(opts)
    local level = util.trim(opts.args):lower()
    if level == "" then
      return open()
    end
    local m = maki.model.get()
    if not table.find(LEVELS, level) then
      return maki.ui.flash("/thinking-default " .. table.concat(LEVELS, "|") .. ", or without a level to choose")
    elseif not (m and m.supports_thinking) then
      return maki.ui.flash("This model doesn't think")
    end
    save(m.spec, level)
    maki.ui.flash(m.id .. " starts with thinking " .. level .. " from now on")
  end,
})

return M
