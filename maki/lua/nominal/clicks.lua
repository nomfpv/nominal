-- What a click in the chat does: a file, folder or picture opens here in nominal's viewer; with Ctrl held it opens in the
-- desktop's own app (folders in the file manager). The result below an answer opens its changes. Alt+Up and Alt+Down go from
-- question to question.
local util = require("nominal.util")
local view = require("nominal.view")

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
  -- Ctrl: on the desktop, folders in the file manager, files in their app, scripts in the text editor. Other programs
  -- would run there, so they and everything over SSH stay here.
  if data.ctrl and not (util.env("SSH_CONNECTION") or util.env("SSH_TTY")) then
    local ok, err = util.helper("_open", "--edit", path)
    if ok then
      return maki.ui.flash("Opened " .. maki.fs.basename(path))
    elseif err ~= "a program" then
      maki.ui.flash(tostring(err))
    end
  end
  view.show(path, (data.line or 0) > 0 and data.line or nil)
end)

-- The model decides which pictures the user sees in the chat
maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = "- To show the user a picture in the chat, write it as `![what it shows](path)` in your answer: it is drawn below "
    .. "the answer. A path you only name stays a link they can click. Show what they should look at (a result, a plot, a screenshot "
    .. "that matters), not every picture you read.",
})

on("ChatItemClicked", function(data)
  local live = tostring(data.id):match("^live%-(.+)$")
  if live then -- a command still running in the background: its output, live beside the chat
    return require("nominal.live").show(data.session_id or maki.session.current(), live)
  elseif tostring(data.id):find("result%-") then
    maki.api.run_command("/diff")
  end
end)

-- nominal: Ctrl+arrows arrive in every terminal, Option+arrows only with Option as Meta on a Mac
local function message(dir, action, desc)
  for _, mod in ipairs({ "M-", "C-" }) do
    maki.keymap.set({ "n", "i" }, "<" .. mod .. dir .. ">", function()
      maki.async.spawn(function()
        maki.ui.action(action)
      end)
    end, { desc = desc })
  end
end
message("Up", "prev_message", "To your message before")
message("Down", "next_message", "To your next message, then to the end")
