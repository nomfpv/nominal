-- The bottom bar: what /bar chose (~/.nominal/bar.json) out of nominal.baritems, told to maki in one piece. maki fits it
-- into the window and draws it (patches/maki-zz-bar.patch). Frames are only made while something moves.
local util = require("nominal.util")
local info = require("nominal.info")
local motion = require("nominal.motion")
local items = require("nominal.baritems")
local M = {}

local FILE = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "bar.json")
local SEPS = { "line", "dot", "space" }
local METERS = { "bar", "percent" }
M.SEPS, M.METERS = SEPS, METERS

-- ---- What was chosen

-- What the default was when bar.json came: a file that doesn't say which defaults it has seen has seen these
local FIRST = { "mode", "folder", "branch", "changes", "model", "context", "cost", "five_hour", "seven_day", "budget", "hint" }

function M.default()
  return { items = { table.unpack(items.DEFAULT) }, short = {}, sep = SEPS[1], meters = METERS[1], version = true, seen = { table.unpack(items.DEFAULT) } }
end

-- Items that a newer nominal has added to the default are put on the bar once, behind the one before them there
local function add_new(list, seen, default)
  for i, id in ipairs(default) do
    if not table.find(seen, id) then
      seen[#seen + 1] = id
      if not table.find(list, id) then
        local at = list[#list] == "hint" and #list or #list + 1
        for k = i - 1, 1, -1 do
          local before = table.find(list, default[k])
          if before then
            at = before + 1
            break
          end
        end
        table.insert(list, at, id)
      end
    end
  end
end

-- A broken file is the default. Ids nobody knows are kept: a newer nominal may have written them.
function M.parse(saved, default)
  local c = M.default()
  if type(saved) ~= "table" or type(saved.items) ~= "table" then
    return c
  end
  local list, seen = {}, {}
  for _, id in ipairs(saved.items) do
    if type(id) == "string" and not seen[id] then
      list[#list + 1], seen[id] = id, true
    end
  end
  c.items = list
  for id, on in pairs(type(saved.short) == "table" and saved.short or {}) do
    c.short[id] = on == true or nil
  end
  c.sep = table.find(SEPS, saved.sep) and saved.sep or c.sep
  c.meters = table.find(METERS, saved.meters) and saved.meters or c.meters
  c.version = saved.version ~= false
  c.seen = { table.unpack(type(saved.seen) == "table" and saved.seen or FIRST) }
  add_new(c.items, c.seen, default or items.DEFAULT)
  return c
end

local function stamp()
  local m = maki.fs.metadata(FILE)
  return m and (m.mtime or 0) .. ":" .. m.size or ""
end

-- config: what the bar shows. saved: the choice while something else is only tried out
local config, saved, read_at
local function load()
  read_at = stamp()
  local c = M.parse(util.read_json(FILE))
  if saved then
    saved = c
  else
    config = c
  end
end
load()

function M.config()
  return saved or config
end

-- ---- This chat, as the items see it. Each thing is asked once, and only if an item wants it.

function M.look()
  local x = { session = maki.session.current() }
  local function once(fn)
    local value
    return function()
      if value == nil then
        value = fn() or false
      end
      return value or nil
    end
  end
  local read = once(function()
    return x.session and maki.session.read({ session = x.session })
  end)
  x.read = function()
    return read() or {}
  end
  local model = maki.model.get() or {}
  x.spec = x.read().model or model.spec or ""
  x.thinking = function()
    local t = model.spec == x.spec and model.supports_thinking and (model.thinking_shown or model.thinking)
    return t and tostring(t) or nil
  end
  local limits = once(function()
    return info.limits(x.spec)
  end)
  x.limits = function()
    return limits() or {}
  end
  x.git = info.git
  x.chat = function()
    return x.session and require("nominal.meter").chat(x.session) or { turns = {} }
  end
  x.total = once(function()
    local meter = require("nominal.meter")
    local all = x.session and meter.total(x.session) or { s = 0, up = 0, down = 0 }
    local now = x.chat().now
    if now then
      all.s, all.up, all.down = all.s + now.s, all.up + now.up, all.down + now.down
    end
    return all
  end)
  x.context = function()
    local now = x.chat().now
    return now and now.context or x.read().context_size or 0
  end
  return x
end

function M.value(item, x)
  local ok, v = pcall(item.value, x)
  if not ok then
    maki.log.warn("bar " .. item.id .. ": " .. tostring(v))
    return nil
  end
  if type(v) == "string" then
    return { text = v }
  end
  return v or nil
end

-- ---- An item as spans, longest form first

local LEVELS = { [0] = "accent", "warm", "tool_error" }
function M.level(share, warm)
  return share and share >= 0.9 and 2 or (warm or share and share >= 0.75) and 1 or 0
end

-- The colour of a theme style, to mix two of them
local function hex(name)
  local fg = (maki.ui.theme_style(name) or {}).fg
  return fg and fg:sub(1, 1) == "#" and fg or nil
end
local function mix(from, to, k)
  local a, b = hex(from), hex(to)
  if k >= 1 or not a or not b then
    return k < 0.5 and from or to
  end
  return motion.mix(a, b, k)
end

-- cells of a meter, lit up to share. at: how it stands between two levels (from, to, k), with one light going
-- over it while it does
local function cells(share, width, at)
  local lit = math.ceil(math.clamp(share, 0, 1) * width - 1e-9)
  local color = mix(LEVELS[at.from], LEVELS[at.to], at.k)
  local spans = {}
  for i = 1, width do
    local style = i <= lit and color or "track"
    if at.k < 1 and i <= lit then
      local glow = math.max(1 - math.abs(i - at.k * (width + 4) + 2) / 2.5, 0)
      local a, b = hex(color) or color, hex("foreground")
      if glow > 0 and b and a:sub(1, 1) == "#" then
        style = motion.mix(a, b, glow * 0.8)
      end
    end
    local last = spans[#spans]
    if last and last[2] == style then
      last[1] ..= "━"
    else
      spans[#spans + 1] = { "━", style }
    end
  end
  return spans
end

-- value: what the item said. shown: its number and meter where they are right now, and the level colour
function M.forms(v, opts, shown)
  shown = shown or { n = v.n, meter = v.meter, at = { from = M.level(v.meter, v.warm), to = M.level(v.meter, v.warm), k = 1 } }
  local at = shown.at
  local plain = v.dim and "dim" or v.color or "foreground"
  local tone = M.level(v.meter, v.warm) > 0 and mix(at.from > 0 and LEVELS[at.from] or "foreground", at.to > 0 and LEVELS[at.to] or "foreground", at.k) or plain
  local body = v.parts
  if not body then
    local text = v.fmt and v.fmt(shown.n) or v.text
    body = { { text, tone } }
  end
  local meter = v.meter and opts.meters ~= "percent"
  -- label, gap, cells of the meter, gap, the value, and what only the long form says
  local function form(name, width, more)
    local out = {}
    if name and name ~= "" then
      out[1] = { name .. (meter and width > 0 and "  " or " "), "dim" }
    end
    if meter and width > 0 then
      for _, s in ipairs(cells(shown.meter, width, at)) do
        out[#out + 1] = s
      end
      out[#out + 1] = { " ", "dim" }
    end
    for i, s in ipairs(body) do
      out[#out + 1] = { (i > 1 and " " or "") .. s[1], s[2] }
    end
    if more and v.more then
      out[#out + 1] = { (v.tight and " " or "  ") .. v.more, "dim" }
    end
    return out
  end
  -- A tight extra is half of the value ("34% of 400k"): it stays as long as the meter does
  local forms = { form(v.label, 10, true), form(v.tag or v.label, 10, v.tight), form(v.tag or v.label, 5, v.tight), form(v.tag or v.label, 0) }
  -- Meters step together, so each of them keeps all four steps; one set to short starts with the second
  if v.meter then
    forms[1] = opts.short and forms[2] or forms[1]
    return forms
  end
  local out, last = {}, nil
  for i = opts.short and 2 or 1, #forms do
    local key = {}
    for _, s in ipairs(forms[i]) do
      key[#key + 1] = s[1]
    end
    key = table.concat(key)
    if key ~= last then
      out[#out + 1], last = forms[i], key
    end
  end
  return out
end

-- ---- Telling maki

local tw = motion.tweens()
local values, levels, delays = {}, {}, {}
local slide -- { id, side }: the one that was moved, and on which side its neighbour is
local order = {} -- as last told, so one that goes stays where it was while it goes
local started, sent, ticking, lit = false, nil, false, false
local pump

local function working(session)
  return session and require("nominal.meter").chat(session).now ~= nil
end

local function shown_of(id, v)
  local shown = { n = v.n and tw.get("n:" .. id, v.n, 220), meter = v.meter and tw.get("m:" .. id, v.meter, 250) }
  -- Crossing 75% or 90% blends over, once
  local level, l = M.level(v.meter, v.warm), levels[id]
  if not l then
    l = { from = level, to = level }
    levels[id] = l
  elseif l.to ~= level then
    l.from, l.to = l.to, level
    tw.drop("lv:" .. id)
    tw.get("lv:" .. id, 1, 300, 0, 0)
  end
  local _, k = tw.get("lv:" .. id, 1, 300)
  shown.at = { from = l.from, to = l.to, k = k }
  return shown
end

local function record(item, v, show, light, slid)
  local builtin = item.builtin and item.id or ""
  -- With the thinking level standing on its own, the model doesn't say it too
  if item.id == "model" and table.find(config.items, "thinking") then
    builtin = "model-name"
  end
  -- maki knows a new window before we are asked again: it then draws the context itself
  if item.id == "context" and v and v.window then
    builtin = "context:" .. v.window
  end
  local kind = (item.id == "context" or v and v.meter) and "meter" or ""
  local fields = { builtin, item.rank, math.floor(show * 100 + 0.5), light or -1, item.group or "", kind, slid or "" }
  -- maki draws its own parts itself. The context is ours, so its meter can move
  if v and (not item.builtin or item.id == "context") then
    for _, form in ipairs(M.forms(v, { meters = config.meters, short = config.short[item.id] }, shown_of(item.id, v))) do
      local spans = {}
      for _, s in ipairs(form) do
        spans[#spans + 1] = s[2] .. "\28" .. tostring(s[1]):gsub("[%c]", " ")
      end
      fields[#fields + 1] = table.concat(spans, "\29")
    end
  end
  return table.concat(fields, "\31")
end

local function render()
  tw.start()
  local on = {}
  for _, id in ipairs(config.items) do
    on[id] = items.by_id[id] ~= nil
  end
  local list = {}
  for _, id in ipairs(config.items) do
    if on[id] then
      list[#list + 1] = id
    end
  end
  -- Those that were switched off stay at their place while they go
  local before
  for _, id in ipairs(order) do
    if not on[id] then
      -- behind the one that stood before it, wherever that is now
      table.insert(list, (table.find(list, before) or 0) + 1, id)
    end
    before = id
  end
  local slid
  if slide then
    local k = tw.get("slide", 1, 150, 0, 0)
    if k < 1 then
      slid = slide.side .. ":" .. math.floor(k * 100)
    else
      slide = nil
    end
  end

  local session = maki.session.current()
  lit = motion.smooth() and working(session) or false
  local runner = on.rate and values.rate and "rate" or "model"
  local out = { "\1bar\30sep=" .. config.sep .. (config.version and "" or " version=0") }
  local told = {}
  for _, id in ipairs(list) do
    local item, v = items.by_id[id], values[id]
    -- maki knows itself whether its own parts have something to say
    local there = on[id] and (item.builtin or v ~= nil)
    local show = tw.get("show:" .. id, there and 1 or 0, 200, delays[id], started and 0 or (there and 1 or 0))
    if show > 0 or there then
      local light = lit and id == runner and math.floor(motion.clock() % 2400 / 24) or nil
      out[#out + 1] = record(item, v or item.last, show, light, slide and slide.id == id and slid or nil)
      told[#told + 1] = id
      item.last = v or item.last
    else
      item.last = nil
      if on[id] then
        told[#told + 1] = id
      end
    end
  end
  order, delays = told, {}
  started = started or session ~= nil
  local text = table.concat(out, "\30")
  if text ~= sent then
    sent = text
    maki.ui.status_segment({ id = "bar", text = text })
  end
  if tw.busy or lit then
    pump()
  end
end

function pump()
  if ticking then
    return
  end
  ticking = true
  maki.async.spawn(function()
    local ok, err = pcall(function()
      repeat
        maki.async.sleep(tw.busy and 33 or 66)
        render()
      until not (tw.busy or lit)
    end)
    ticking = false
    if not ok then
      maki.log.warn("bar: " .. tostring(err))
    end
  end)
end

-- Asks the items that are on, then draws. git is only asked if one of them needs it.
local function refresh()
  local x = M.look()
  local git, age = false, false
  local new = {}
  for _, id in ipairs(config.items) do
    local item = items.by_id[id]
    if item then
      git, age = git or item.git, age or item.age
      new[id] = M.value(item, x)
    end
  end
  values = new
  render()
  return git, age
end

local function ask()
  maki.async.spawn(function()
    local git, age = refresh()
    if git then
      info.want_age = age
      info.ask_git(refresh)
    end
  end)
end
M.draw = ask

local function show(new, opts)
  if opts.moved then
    local from, to = table.find(config.items, opts.moved), table.find(new.items, opts.moved)
    if from and to and from ~= to and motion.smooth() then
      slide = { id = opts.moved, side = to < from and 1 or -1 }
      tw.drop("slide")
      tw.get("slide", 0, 0)
    end
  end
  if opts.together then
    local step = math.min(25, 100 / math.max(#opts.together, 1)) -- all there within 300 ms
    for i, id in ipairs(opts.together) do
      delays[id] = (i - 1) * step
    end
  end
  config = new
  ask()
end

-- Takes a new choice and keeps it. moved: the id that changed its place. together: those that come one after another
function M.set(new, opts)
  new.seen = new.seen or {}
  add_new({}, new.seen, items.DEFAULT) -- the file knows every default of today
  saved = nil
  util.write_json(FILE, new)
  read_at = stamp()
  show(new, opts or {})
end

-- Shows a choice without keeping it, and with nil what was there before
function M.preview(new, opts)
  if new then
    saved = saved or config
    show(new, opts or {})
  elseif saved then
    local back = saved
    saved = nil
    show(back, {})
  end
end

function M.finish()
  if tw.busy then
    tw.finish()
    slide = nil
    render()
  end
end

-- Once a second, from the side column's look at the window: another window may have chosen anew, and what works moves on
function M.tick()
  if stamp() ~= read_at then
    load()
    ask()
  else
    local session = maki.session.current()
    if working(session) or session and #require("nominal.meter").behind(session) > 0 then
      ask()
    end
  end
end

maki.api.create_autocmd(
  { "SessionFocusChanged", "ToolDone", "TurnStart", "TurnComplete", "TurnEnd", "TurnError", "ModelChanged", "SessionStatusChanged", "SessionTitleChanged", "TaskStatusChanged" },
  { callback = function()
    if stamp() ~= read_at then
      load()
    end
    ask()
  end }
)
maki.api.create_autocmd("InputChanged", { callback = M.finish }) -- typing ends a movement at once
maki.async.spawn(function()
  while true do
    ask()
    local clock = false
    for _, id in ipairs(config.items) do
      clock = clock or (items.by_id[id] or {}).minute
    end
    maki.async.sleep(clock and (60 - os.time() % 60) * 1000 or 60000)
  end
end)

return M
