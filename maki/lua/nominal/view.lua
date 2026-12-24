-- /view <path> and Alt+V: look at a file, an image or a folder without leaving the terminal, so it works over SSH too.
-- Without a path it lists the files this chat read, changed or mentioned.
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")

local MAX_TEXT = 1024 * 1024
local IMAGES = { png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true }

local function human(size)
  if size < 1024 then
    return size .. " B"
  elseif size < 1024 ^ 2 then
    return ("%.1f KB"):format(size / 1024)
  elseif size < 1024 ^ 3 then
    return ("%.1f MB"):format(size / 1024 ^ 2)
  end
  return ("%.1f GB"):format(size / 1024 ^ 3)
end

local function open_desktop(path)
  local ok, err = util.helper("_open", path)
  maki.ui.flash(ok and "Opened on the desktop" or tostring(err))
end

-- Shows lines or a picture. Returns "back" for Backspace.
local function window(path, note, fill)
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = " " .. path .. (note and "  " .. note or "") .. " ",
    width = "90%",
    height = "90%",
    footer = { { "↑↓", "scroll" }, { "o", "open on desktop" }, { "Backspace", "folder" }, { "Esc", "close" } },
  })
  local total = fill(buf, win) or buf:len()
  local top, page = 1, math.max(win.height - 2, 1)
  local result
  while true do
    local ev = win:recv()
    if not ev or ev.type == "close" then
      break
    end
    local key = ev.key
    if key == "<Esc>" or key == "q" or key == "<CR>" then
      break
    elseif key == "<BS>" or key == "<Left>" then
      result = "back"
      break
    elseif key == "o" then
      open_desktop(path)
    elseif ev.type == "resize" then
      total = fill(buf, win) or buf:len()
    elseif key then
      local step = ({ ["<Down>"] = 1, j = 1, ["<Up>"] = -1, k = -1, ["<PageDown>"] = page, ["<Space>"] = page, ["<PageUp>"] = -page })[key]
      if key == "<Home>" or key == "g" then
        top = 1
      elseif key == "<End>" or key == "G" then
        top = total
      elseif step then
        top = math.clamp(top + step, 1, math.max(total, 1))
      end
      win:set_cursor(top)
    end
  end
  win:close()
  return result
end

local function image(path)
  return window(path, nil, function(buf, win)
    local w, h = math.max(win.width - 2, 10), math.max(win.height - 2, 5) * 2
    local dir = maki.session.data_dir()
    maki.fs.mkdir(dir, { parents = true })
    local file = maki.fs.joinpath(dir, "view.rgb")
    local out, err = util.helper("_pixels", path, tostring(w), tostring(h), file)
    local iw, ih = (out or ""):match("(%d+) (%d+)")
    local pixels = iw and maki.fs.read_bytes(file)
    maki.fs.rm(file)
    if pixels then
      buf:blit(pixels, tonumber(iw), tonumber(ih))
    else
      buf:set_lines({ "Can't show this image: " .. tostring(err) })
    end
  end)
end

local function text(path, size, line)
  local bytes, err = maki.fs.read_bytes(path, { len = MAX_TEXT })
  local content = bytes and buffer.tostring(bytes)
  if not content or content:find("\0", 1, true) then
    return window(path, human(size), function(buf)
      buf:set_lines({ "This is not a text file" .. (err and ": " .. err or "."), "Press o to open it on the desktop." })
    end)
  end
  content = maki.text.to_utf8(content):gsub("\27%[[0-?]*[ -/]*[@-~]", "") -- colour codes of logs
  return window(path, size > MAX_TEXT and "first 1 MB" or nil, function(buf, win)
    local lines = maki.ui.highlight(content, maki.fs.ext(path) or "")
    local digits = #tostring(#lines)
    for i, spans in ipairs(lines) do
      table.insert(spans, 1, { ("%" .. digits .. "d  "):format(i), "dim" })
    end
    buf:set_lines(lines)
    if line then
      win:set_cursor(line)
    end
  end)
end

local show

local function folder(path)
  local entries, err = maki.fs.dir(path)
  if not entries then
    return maki.ui.flash(tostring(err))
  end
  local items = {}
  for _, e in ipairs(entries) do
    local full = maki.fs.joinpath(path, e[1])
    local dir = e[2] == "directory"
    local meta = not dir and #entries <= 500 and maki.fs.metadata(full)
    items[#items + 1] =
      { label = e[1] .. (dir and "/" or ""), detail = meta and meta.is_file and human(meta.size) or nil, path = full, dir = dir }
  end
  table.sort(items, function(a, b)
    if a.dir ~= b.dir then
      return a.dir
    end
    return a.label:lower() < b.label:lower()
  end)
  local up = maki.fs.dirname(path)
  if up and up ~= path then
    table.insert(items, 1, { label = "../", path = up, dir = true })
  end
  local r = ListPicker.open(items, { title = " " .. path .. " " })
  if r.type == "choice" and r.item then
    show(r.item.path)
  end
end

function show(path, line)
  local meta = maki.fs.metadata(path)
  if not meta then
    return maki.ui.flash("Not found: " .. path .. ". /view . lists this folder.")
  end
  local result
  if meta.is_dir then
    return folder(path)
  elseif IMAGES[(maki.fs.ext(path) or ""):lower()] then
    result = image(path)
  else
    result = text(path, meta.size, line)
  end
  if result == "back" then
    folder(maki.fs.dirname(path))
  end
end

-- Paths in a text that exist, with the line number after them
local function mentioned(content, add)
  for word in content:gmatch("[^%s`\"'<>|()%[%]*]+") do
    word = word:gsub("[.,;:!?]+$", "")
    local path, line = word:match("^(.+%.%w+):(%d+)")
    path = path or word
    -- A plain word like "config" isn't meant as a path, even if there is a folder of that name
    if #path > 2 and #path < 1000 and not path:find("://") and (path:find("[/\\]") or path:find("%.%w+$")) then
      add(path, tonumber(line))
    end
  end
end

local function from_chat()
  local found, order, tried = {}, {}, 0
  local function add(raw, line)
    tried += 1
    if #order >= 100 or tried > 3000 then
      return
    end
    local ok, path = pcall(util.path, raw)
    if ok and path and not found[path] and maki.fs.metadata(path) then
      found[path] = true
      order[#order + 1] = { label = maki.fs.relpath(maki.uv.cwd() or "", path) or path, path = path, line = line }
    end
  end
  local messages = maki.session.messages() or {}
  for i = #messages, 1, -1 do
    local m = messages[i]
    for _, block in ipairs(type(m.content) == "table" and m.content or {}) do
      if block.type == "tool_use" and type(block.input) == "table" then
        local p = block.input.path or block.input.file_path
        if type(p) == "string" then
          add(p, tonumber(block.input.offset))
        end
      elseif block.type == "text" and (m.kind or "turn") == "turn" then
        mentioned(block.text, add)
      end
    end
  end
  return order
end

local function view(arg)
  if arg ~= "" then
    local path, line = arg:match("^(.+%.%w+):(%d+)$")
    return show(util.path(path or arg), tonumber(line))
  end
  local items = from_chat()
  if #items == 0 then
    return folder(maki.uv.cwd())
  end
  local r = ListPicker.open(items, { title = " Files in this chat " })
  if r.type == "choice" and r.item then
    show(r.item.path, r.item.line)
  end
end

maki.api.register_command({
  name = "/view",
  description = "Look at a file, image or folder: /view <path>, without a path the files of this chat (Alt+V)",
  nargs = "*",
  handler = function(opts)
    view(util.trim(opts.args))
  end,
})
maki.keymap.set({ "n", "i" }, "<M-v>", function()
  -- Not in the key handler itself: keys wait for that one
  maki.async.spawn(function()
    view("")
  end)
end, { desc = "Files of this chat" })

return { show = show }
