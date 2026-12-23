-- What a click in the chat does: a picture opens in the desktop's own app, a file in the viewer at the line that was named, and
-- the result below an answer opens its changes. Alt+Up and Alt+Down go from question to question.
local util = require("nominal.util")
local view = require("nominal.view")

local PICTURES = { png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true, svg = true }

local function on(event, fn)
  maki.api.create_autocmd(event, {
    callback = function(ev)
      maki.async.spawn(function()
        fn(ev.data or {})
      end)
    end,
  })
end

-- The path as it was written. With spaces around it the text before may have come along: then only the last word counts.
local function find(raw)
  raw = raw:gsub("^file://", "")
  if raw:find("^/%a:[/\\]") then
    raw = raw:sub(2)
  end
  for _, p in ipairs({ raw, raw:match("(%S+)$") or raw }) do
    local ok, path = pcall(util.path, p)
    if ok and path and maki.fs.metadata(path) then
      return path
    end
  end
end

on("PathClicked", function(data)
  local path = find(data.path or "")
  if not path then
    return maki.ui.flash("There is no file " .. tostring(data.path) .. " any more")
  end
  if PICTURES[(maki.fs.ext(path) or ""):lower()] and not (util.env("SSH_CONNECTION") or util.env("SSH_TTY")) then
    if util.helper("_open", path) then
      return maki.ui.flash("Opened " .. maki.fs.basename(path))
    end
  end
  view.show(path, (data.line or 0) > 0 and data.line or nil)
end)

on("ChatItemClicked", function(data)
  if tostring(data.id):find("result%-") then
    maki.api.run_command("/diff")
  end
end)

maki.keymap.set({ "n", "i" }, "<M-Up>", function()
  maki.async.spawn(function()
    maki.ui.action("prev_message")
  end)
end, { desc = "To your message before" })
maki.keymap.set({ "n", "i" }, "<M-Down>", function()
  maki.async.spawn(function()
    maki.ui.action("next_message")
  end)
end, { desc = "To your next message, then to the end" })
