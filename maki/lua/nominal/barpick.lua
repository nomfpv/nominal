-- /bar (also in the F1 menu, and by a click on the bar): pick what stands on the bottom bar. The real bar below changes
-- while you choose.
local util = require("nominal.util")
local info = require("nominal.info")
local motion = require("nominal.motion")
local items = require("nominal.baritems")
local bar = require("nominal.bar")

local NAME = 22 -- cells of the name
local OPTIONS = {
  { "sep", "Separator", { line = "a line  a │ b", dot = "a dot  a · b", space = "space only" } },
  { "meters", "Meters", { bar = "bar and percent", percent = "percent only" } },
  { "version", "Version by the input", { [true] = "shown", [false] = "hidden" } },
}

local function copy(c)
  local out = { items = { table.unpack(c.items) }, short = {}, sep = c.sep, meters = c.meters, version = c.version, seen = { table.unpack(c.seen or {}) } }
  for k, v in pairs(c.short) do
    out.short[k] = v
  end
  return out
end

local function same(a, b)
  return table.concat(a, " ") == table.concat(b, " ")
end

-- The lines of the list: what is on the bar in its order, then by group what is not, then the whole bar. Each
-- line has an id it keeps wherever it goes, so it can be followed.
local function list(config, query)
  local rows = {}
  local function matches(...)
    return query == "" or table.concat({ ... }, " "):lower():find(query, 1, true) ~= nil
  end
  local function section(title, note, found)
    if #found > 0 then
      if #rows > 0 then
        rows[#rows + 1] = { id = "air:" .. title }
      end
      rows[#rows + 1] = { id = "head:" .. title, head = title, note = note }
      table.move(found, 1, #found, #rows + 1, rows)
    end
  end
  local found = {}
  for _, id in ipairs(config.items) do
    local e = items.by_id[id]
    if e and matches(e.name, e.desc, "on the bar") then
      found[#found + 1] = { id = id, key = id, item = e, on = true }
    end
  end
  section("On the bar", "left to right", found)
  for _, g in ipairs(items.groups) do
    found = {}
    for _, e in ipairs(g) do
      if not table.find(config.items, e.id) and matches(e.name, e.desc, g.name) then
        found[#found + 1] = { id = e.id, key = e.id, item = e }
      end
    end
    section(g.name, nil, found)
  end
  found = {}
  for _, o in ipairs(OPTIONS) do
    if matches(o[2], "whole bar") then
      found[#found + 1] = { id = "opt:" .. o[1], key = "opt:" .. o[1], opt = o }
    end
  end
  section("The whole bar", nil, found)
  return rows
end

local function selectable(rows)
  local out = {}
  for i, r in ipairs(rows) do
    if r.key then
      out[#out + 1] = i
    end
  end
  return out
end

local function cells_of(spans)
  local n = 0
  for _, s in ipairs(spans) do
    n += maki.ui.display_width(s[1])
  end
  return n
end

-- What an item says, without its name (that stands left of it): meter, value and what comes after
local function preview(v, config, id, room)
  local bare = {}
  for k, x in pairs(v) do
    bare[k] = x
  end
  bare.label, bare.tag, bare.tight = nil, nil, nil
  -- The bar pads numbers so nothing shifts; here they start in one column
  local fmt = bare.fmt
  if fmt and not bare.meter then
    bare.fmt = function(n)
      return util.trim(fmt(n))
    end
  end
  if bare.text then
    bare.text = util.trim(bare.text)
  end
  local forms = bar.forms(bare, { meters = config.meters, short = config.short[id] })
  local form
  for _, f in ipairs(forms) do
    form = f
    if cells_of(f) <= room then
      break
    end
  end
  return form
end

local function nothing() end

local opened = false
local function open()
  if opened then
    return
  end
  opened = true
  local function most()
    local size = maki.ui.terminal_size()
    return math.min(90, size.cols - 4), math.max(size.rows - 6, 8), size.cols
  end
  local wide, high, cols = most()
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = " Bottom bar · type to search ", anchor = "NW", width = wide, height = high + 2, row = 1,
    col = math.max((cols - wide) // 2, 0), closable = true,
    footer = {
      { "Space", "on/off" }, { "←→", "move" }, { "Tab", "long/short" }, { "^U", "undo" }, { "^R", "default" }, { "Esc", "done" },
    },
  })

  local tw = motion.tweens()
  tw.get("open", 1, 150, 0, 0)
  local query, cursor, from, history = "", nil, 1, {}
  local rows, values = {}, {}
  local set_at -- the ready-made set that is chosen in the row above, nil while in the list
  local tall = high

  local function read_values()
    local x = bar.look()
    for id, e in pairs(items.by_id) do
      values[id] = bar.value(e, x)
    end
  end
  info.want_age = true
  info.ask_git(nothing)

  local function on_bar(id)
    return table.find(bar.config().items, id) ~= nil
  end
  local function in_use()
    for i, s in ipairs(items.SETS) do
      if same(bar.config().items, s[3]) then
        return i
      end
    end
  end

  -- ---- Drawing

  local background = maki.ui.theme_color("background")
  local function hex(name)
    if type(name) == "string" and name:sub(1, 1) == "#" then
      return name
    end
    local fg = (maki.ui.theme_style(name) or {}).fg
    return fg and fg:sub(1, 1) == "#" and fg or nil
  end

  local function draw()
    tw.start()
    local smooth = motion.smooth() and background and background:sub(1, 1) == "#" and hex("foreground")
    local config = bar.config()
    rows = list(config, query)
    local picks = selectable(rows)
    local at = 1
    for i, r in ipairs(picks) do
      if rows[r].key == cursor then
        at = i
      end
    end
    local here = picks[at]
    cursor = here and rows[here].key

    -- As tall as what is in it: search, sets, a gap, the list, a gap, what the chosen one is
    local max_wide, max_high = most()
    wide = max_wide
    local room = math.min(math.max(#rows, 1), math.max(max_high - 6, 3))
    if here then
      local head = 0
      while rows[here - head - 1] and not rows[here - head - 1].key do
        head += 1
      end
      from = math.clamp(from, math.max(here - room + 1, 1), math.max(here - head, 1))
    end
    from = math.clamp(from, 1, math.max(#rows - room + 1, 1)) -- never past the end
    if room + 6 ~= tall then
      tall = room + 6
      win:set_config({ height = tall + 2 })
    end

    local open_at = tw.get("open", 1, 150)
    local alpha = 1
    local line, used, bg
    local function start(y)
      line, used, bg = {}, 0, nil
      alpha = smooth and math.clamp(open_at * 1.9 - y / tall * 0.9, 0, 1) or 1
    end
    local function put(text, style, bold)
      used += maki.ui.display_width(text)
      local faint = style == "faint"
      local fg = smooth and (faint and hex("dim") and motion.mix(background, hex("dim"), 0.6) or hex(style or "foreground"))
      if fg then
        line[#line + 1] = { text, { fg = alpha < 1 and motion.mix(bg or background, fg, alpha) or fg, bg = bg, bold = bold or nil } }
      else
        line[#line + 1] = { text, faint and "dim" or style or "foreground" }
      end
    end
    local lines = {}
    local function finish()
      lines[#lines + 1] = line
    end

    start(1)
    put("  ")
    put("› ", "accent")
    put(query)
    put(" ", "cursor")
    put(query == "" and " search" or "", "dim")
    finish()

    -- The ready-made sets. The one in use has its mark, the chosen one is lit
    start(2)
    local using = in_use()
    put(" ")
    for i, s in ipairs(items.SETS) do
      local chosen = set_at == i
      if used + #s[1] + 3 > wide then
        break
      end
      bg = chosen and smooth and motion.mix(background, hex("foreground"), 0.12) or nil
      put(i == using and "● " or "  ", "accent")
      put(s[1] .. " ", chosen and "foreground" or i == using and "foreground" or "dim", chosen)
      if chosen and not smooth then
        line[#line][2] = "selected"
      end
      bg = nil
    end
    finish()
    start(3)
    finish()

    -- The list. A line that goes elsewhere travels there cell by cell, the others make room
    local drawn = {}
    local moving = {}
    for i, r in ipairs(rows) do
      local key = "y:" .. query .. ":" .. r.id -- a search shows what it found at once
      local y = math.floor(tw.get(key, i, 150) + 0.5)
      if y ~= i then
        moving[#moving + 1] = { r, y, r.key == cursor and math.huge or math.abs(i - (tw.from[key] or i)) }
      else
        drawn[y] = r
      end
    end
    -- What travels lies on top, the chosen one and the one that was moved above all
    table.sort(moving, function(a, b)
      return a[3] < b[3]
    end)
    for _, m in ipairs(moving) do
      drawn[m[2]] = m[1]
    end
    local glide = here and not set_at and tw.get("cursor", here - from + 1, 120) or -1
    for y = 1, room do
      local r = drawn[from + y - 1]
      start(y + 3)
      local chosen = r and r.key and r.key == cursor and not set_at
      local lift = r and r.key and math.clamp(1 - math.abs(y - glide), 0, 1) or 0
      bg = smooth and lift > 0 and motion.mix(background, hex("foreground"), 0.1 * lift) or nil
      if not r or r.id:find("^air:") then
        put("")
      elseif r.head then
        put("  " .. r.head, "dim")
        put(r.note and "   " .. r.note or "", "faint")
      else
        put(chosen and "▌ " or "  ", "accent")
        local label, note
        if r.item then
          -- The tick draws itself
          local k = tw.get("tick:" .. r.id, on_bar(r.id) and 1 or 0, 160)
          if k >= 0.75 then
            put("✓ ", "accent")
          elseif k > 0.2 then
            put("╲ ", "accent")
          else
            put("· ", "dim")
          end
          label = r.item.name
        else
          put("↻ ", "dim")
          label, note = r.opt[2], r.opt[3][config[r.opt[1]]]
        end
        label = util.short(label, NAME - 1)
        put(label .. (" "):rep(NAME - maki.ui.display_width(label)), "foreground")
        local rest = wide - NAME - 7
        if r.item then
          local v = values[r.id]
          local tail = config.short[r.id] and "short" or ""
          rest -= #tail + 1
          local taken = 0
          local form = v and preview(v, config, r.id, rest)
          -- maki draws the model with how long it thinks
          if r.id == "model" and form and tail ~= "" then
            form = { form[1] }
          end
          for _, s in ipairs(form or { { "nothing to show right now", "faint" } }) do
            local text = maki.ui.truncate_text(s[1], math.max(rest - taken, 0)).head
            taken += maki.ui.display_width(text)
            put(text, s[2])
          end
          if tail ~= "" then
            put((" "):rep(math.max(rest - taken, 0) + 1) .. tail, "dim")
          end
        else
          put(util.short(note, math.max(rest, 1)), "dim")
        end
        if chosen then
          put((" "):rep(math.max(wide - used - 1, 0)))
        end
      end
      finish()
    end

    local r = here and rows[here]
    local set = set_at and items.SETS[set_at]
    local about = set and set[2] .. " · Enter takes it" or r and (r.item and r.item.desc or "Space changes it") or "Nothing found"
    start(tall - 1)
    finish()
    start(tall)
    put("  " .. util.short(about, wide - 4), "dim")
    finish()
    buf:set_lines(lines)
  end

  -- ---- Choosing

  local function choose(new, opts)
    history[#history + 1] = copy(bar.config())
    bar.set(new, opts)
  end

  -- Those of a set that are not there yet come one after another
  local function coming(set)
    local together = {}
    for _, id in ipairs(set[3]) do
      if not table.find(bar.config().items, id) then
        together[#together + 1] = id
      end
    end
    return together
  end

  -- The row of sets: the bar shows the chosen one as long as it is chosen. nil leaves the row
  local function pick_set(i)
    set_at = i
    if not i then
      return bar.preview(nil)
    end
    local set = items.SETS[i]
    local new = copy(bar.config())
    new.items = { table.unpack(set[3]) }
    bar.preview(new, { together = coming(set) })
  end

  local function take_set()
    local set = items.SETS[set_at]
    local new = copy(bar.config())
    new.items = { table.unpack(set[3]) }
    choose(new)
  end

  local function toggle(r)
    local new = copy(bar.config())
    if r.item then
      local id = r.id
      local at = table.find(new.items, id)
      if at then
        table.remove(new.items, at)
      else
        -- Before the F1 hint, which likes the right end
        local hint = new.items[#new.items] == "hint" and id ~= "hint"
        table.insert(new.items, #new.items + (hint and 0 or 1), id)
      end
      -- The line goes to its new place, the choice stays: on the one that was next
      local picks = selectable(rows)
      for i, p in ipairs(picks) do
        if rows[p].key == r.key then
          local after = picks[i + 1] or picks[i - 1]
          cursor = after and rows[after].key
        end
      end
      choose(new)
    else
      local name = r.opt[1]
      if name == "version" then
        new.version = not new.version
      else
        local all = name == "sep" and bar.SEPS or bar.METERS
        new[name] = all[table.find(all, new[name]) % #all + 1]
      end
      choose(new)
    end
  end

  local function move(r, dir)
    local id = r.on and r.id
    local new = copy(bar.config())
    local at = id and table.find(new.items, id)
    if not at then
      return
    end
    local to = at + dir
    while new.items[to] and not items.by_id[new.items[to]] do
      to += dir
    end
    if not new.items[to] then
      return
    end
    new.items[at], new.items[to] = new.items[to], new.items[at]
    choose(new, { moved = id })
  end

  local function undo()
    local last = table.remove(history)
    if last then
      bar.set(last)
    else
      maki.ui.flash("Nothing to undo")
    end
  end

  local function key(k)
    local picks = selectable(rows)
    local at = 1
    for i, p in ipairs(picks) do
      at = rows[p].key == cursor and i or at
    end
    local r = picks[at] and rows[picks[at]]
    local function go(i)
      if picks[1] then
        cursor = rows[picks[math.clamp(i, 1, #picks)]].key
      end
    end
    local n = #items.SETS
    if set_at then
      if k == "<Left>" or k == "<Right>" then
        pick_set((set_at - 1 + (k == "<Left>" and -1 or 1)) % n + 1)
        return
      elseif k == "<CR>" or k == "<Space>" or k == " " then
        take_set()
        return
      elseif k == "<Up>" then
        return
      end
      pick_set(nil) -- anything else leaves the row, and the old bar is back
      if k == "<Down>" or k == "<Tab>" then
        return
      end
    end
    if k == "<Esc>" then
      return true
    elseif (k == "<Up>" or k == "<C-p>") and at == 1 then
      from = 1
      pick_set(in_use() or 1)
    elseif k == "<Up>" or k == "<C-p>" then
      go(at - 1)
    elseif k == "<Down>" or k == "<C-n>" then
      go(at + 1)
    elseif k == "<PageUp>" then
      go(at - 8)
    elseif k == "<PageDown>" then
      go(at + 8)
    elseif k == "<Home>" then
      from = 1
      go(1)
    elseif k == "<End>" then
      go(#picks)
    elseif r and (k == "<Space>" or k == " " or k == "<CR>") then
      toggle(r)
    elseif r and (k == "<Left>" or k == "<S-Up>") then
      move(r, -1)
    elseif r and (k == "<Right>" or k == "<S-Down>") then
      move(r, 1)
    elseif r and r.item and k == "<Tab>" then
      local new = copy(bar.config())
      new.short[r.id] = not new.short[r.id] or nil
      choose(new)
    elseif k == "<C-r>" then
      choose(bar.default())
    elseif k == "<C-u>" then
      undo()
    elseif k == "<BS>" then
      query, from = query:sub(1, (utf8.offset(query, -1) or 1) - 1), 1
    elseif utf8.len(k) == 1 then
      query, cursor, from = query .. k:lower(), nil, 1
    end
  end

  local ok, err = pcall(function()
    read_values()
    local busy_session = maki.session.current()
    local settle = 500 -- once more soon: git may just have answered
    while true do
      draw()
      local working = require("nominal.meter").chat(busy_session).now ~= nil
      local ev = win:recv(tw.busy and 33 or settle or working and 1000 or 60000)
      if not ev or ev.type == "close" then
        return
      elseif ev.type == "timeout" then
        if not tw.busy then
          settle = nil
          read_values()
        end
      elseif ev.type ~= "resize" then
        -- A key is never held up: what still moves is there at once
        tw.finish()
        bar.finish()
        local done
        if ev.type == "key" then
          done = key(ev.key)
        elseif ev.type == "paste" then
          pick_set(nil)
          query, cursor, from = query .. util.trim(ev.text):lower(), nil, 1
        end
        if done then
          return
        end
        read_values()
      end
    end
  end)
  bar.preview(nil)
  opened = false
  win:close()
  info.want_age = false
  bar.draw()
  if not ok then
    maki.log.warn("bar picker: " .. tostring(err))
  end
end

maki.api.register_command({
  name = "/bar",
  description = "The bottom bar: choose what it shows, its order and its look",
  handler = function()
    open()
  end,
})

return { open = open, list = list }
