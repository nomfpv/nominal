-- Changes as they are read best: every file under its name, with line numbers, the colours of its language and the changed
-- words marked. /diff opens it with all files, a click on a changed file with that one.
local util = require("nominal.util")
local motion = require("nominal.motion")
local C = motion.COLORS

local M = {}
local GROUND = { added = "#1d3322", removed = "#3a1f20", same = "#0e0e10" }
local STRONG = { added = "#2c5a37", removed = "#6b2c2e" }
local SIGN = { added = C.green, removed = C.red }
local MOST = 4000 -- lines of one file

-- What git diff prints, as a list of { path, lines, plus, minus, new, gone }
function M.parse(text)
  local files, file, in_hunk = {}, nil, false
  for line in (text:gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    if line:find("^diff %-%-git ") then
      file = { path = line:match(" b/(.+)$") or line:sub(12), lines = {}, plus = 0, minus = 0 }
      files[#files + 1], in_hunk = file, false
    elseif file and line:find("^@@ ") then
      in_hunk = true
      file.lines[#file.lines + 1] = line
    elseif file and in_hunk then
      local sign = line:sub(1, 1)
      if sign == "+" then
        file.plus += 1
      elseif sign == "-" then
        file.minus += 1
      end
      if sign ~= "\\" then -- "\ No newline at end of file"
        file.lines[#file.lines + 1] = line
      end
    elseif file then
      file.new = file.new or line:find("^new file") ~= nil
      file.gone = file.gone or line:find("^deleted file") ~= nil
      file.binary = file.binary or line:find("^Binary files") ~= nil
    end
  end
  return files
end

-- One line of the renderer in the colours of a change, up to the right edge
local function paint(spans, width)
  local change = spans.change
  if not change then
    return spans
  end
  local out, used, signed = {}, 0, false
  for i, span in ipairs(spans) do
    local text, style = span[1], span[2]
    local new = { bg = span.changed and STRONG[change] or GROUND[change] }
    if type(style) == "table" then
      new.fg, new.bold = style.fg, style.bold
    elseif style == "code_gutter" then
      text = (" "):rep(maki.ui.display_width(text)) -- the colour of the line is enough
    elseif style == "horizontal_rule" then
      new.fg = "#7c7c7c"
    elseif not signed and SIGN[change] and (text == "+ " or text == "- ") then
      new.fg, new.bold, signed = SIGN[change], true, true
    else
      new.fg = C.text
    end
    out[i] = { text, new }
    used += maki.ui.display_width(text)
  end
  if used < width then
    out[#out + 1] = { (" "):rep(width - used), { bg = GROUND[change] } }
  end
  return out
end

local function render(files, width)
  local lines, starts = {}, {}
  for _, f in ipairs(files) do
    starts[#starts + 1] = #lines + 1
    local note = f.new and "new  " or f.gone and "deleted  " or ""
    local plus, minus = "+" .. f.plus, " -" .. f.minus
    local room = width - #note - #plus - #minus - 3
    local name = util.short(util.inside(f.path), math.max(room, 8))
    lines[#lines + 1] = {
      { " " .. name, { fg = C.bright, bg = "#1e1e22", bold = true } },
      { (" "):rep(math.max(room - maki.ui.display_width(name) + 1, 1)) .. note, { fg = C.dim, bg = "#1e1e22" } },
      { plus, { fg = C.green, bg = "#1e1e22" } },
      { minus .. " ", { fg = C.red, bg = "#1e1e22" } },
    }
    if f.binary or #f.lines == 0 then
      lines[#lines + 1] = { { f.binary and "  Not a text file" or "  Nothing to show", "dim" } }
    else
      local shown = #f.lines > MOST and table.move(f.lines, 1, MOST, 1, {}) or f.lines
      local fence = "````"
      local ending = (maki.fs.ext(f.path) or ""):match("^%w+$") or ""
      local text = table.concat(shown, "\n"):gsub("\n````", "\n '''")
      for _, spans in ipairs(maki.ui.markdown(fence .. "diff:" .. ending .. "\n" .. text .. "\n" .. fence, width)) do
        if #spans > 0 then
          lines[#lines + 1] = paint(spans, width)
        end
      end
      if #f.lines > MOST then
        lines[#lines + 1] = { { ("  and %d more lines"):format(#f.lines - MOST), "dim" } }
      end
    end
    lines[#lines + 1] = ""
  end
  return lines, starts
end

-- Opens the window. at: the path of the file to begin with
function M.show(files, at)
  local plus, minus = 0, 0
  for _, f in ipairs(files) do
    plus, minus = plus + f.plus, minus + f.minus
  end
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = (" %d file%s changed  +%d -%d "):format(#files, #files == 1 and "" or "s", plus, minus),
    width = "92%",
    height = "92%",
    closable = true,
    footer = #files > 1 and { { "↑↓ Space b", "scroll" }, { "Tab", "next file" }, { "e", "open file" }, { "Esc", "close" } }
      or { { "↑↓ Space b", "scroll" }, { "e", "open file" }, { "Esc", "close" } },
  })
  local lines, starts
  local function fill()
    lines, starts = render(files, math.max(win.width - 2, 20))
    buf:set_lines(lines)
  end
  fill()
  if lines[#lines] == "" then
    lines[#lines] = nil
    buf:set_lines(lines)
  end
  -- A small change gets a small window
  if #lines + 2 < win.height then
    win:set_config({ height = #lines + 2 })
  end
  local page = math.max(win.height - 3, 1)
  local top = 1
  local function file_at()
    local n = 1
    for i, start in ipairs(starts) do
      n = start <= top and i or n
    end
    return n
  end
  -- The cursor is what is kept on the screen: first the end of the page, then its beginning
  local function go(to)
    top = math.clamp(to, 1, math.max(#lines - page + 1, 1))
    win:set_cursor(math.min(top + page - 1, #lines))
    win:set_cursor(top)
  end
  for i, f in ipairs(files) do
    if at and (f.path == at or util.path(f.path) == util.path(at)) then
      go(starts[i])
    end
  end
  local open
  while true do
    local ev = win:recv()
    if not ev or ev.type == "close" then
      break
    end
    local key = ev.key
    if ev.type == "resize" then
      fill()
      page = math.max(win.height - 3, 1)
      go(top)
    elseif key == "<Esc>" or key == "q" or key == "<CR>" then
      break
    elseif key == "e" then
      open = files[file_at()].path
      break
    elseif key == "<Tab>" or key == "n" then
      go(starts[file_at() % #starts + 1])
    elseif key == "<S-Tab>" or key == "p" then
      go(starts[(file_at() - 2) % #starts + 1])
    elseif key == "<Home>" or key == "g" then
      go(1)
    elseif key == "<End>" or key == "G" then
      go(#lines)
    elseif key then
      local step = ({ ["<Down>"] = 1, j = 1, ["<Up>"] = -1, k = -1, ["<PageDown>"] = page, ["<Space>"] = page, ["<PageUp>"] = -page, b = -page })[key]
      if step then
        go(top + step)
      end
    end
  end
  win:close()
  if open then
    maki.api.run_command("/view " .. open)
  end
end

return M
