-- F1 or /menu: everything nominal can do in one searchable list, each with its shortcut
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")

-- label, shortcut, and what it does: a "/command", "/command " to type the rest, or a function
local function launcher(...)
  local args = { ... }
  return function()
    local ok, err = util.helper(table.unpack(args))
    if not ok then
      maki.ui.flash(tostring(err))
    end
  end
end
local function action(name)
  return function()
    maki.ui.action(name)
  end
end

-- Opens a file with standing instructions in the user's editor, a new one if there is none yet
local function instructions(name)
  return function()
    local file = require("nominal.commands").instructions(name)
    if not maki.fs.metadata(file) then
      maki.fs.mkdir(maki.fs.dirname(file), { parents = true })
      maki.fs.write(file, "")
    end
    if not util.helper("_open", file) then
      maki.ui.flash("Edit this file in your editor: " .. file)
    end
  end
end

local MENU = {
  {
    "Chat",
    { "New chat", "/new", "/new" },
    { "Earlier chats", "Ctrl+P", "/sessions" },
    { "Go on with a chat of Claude Code from this folder", "/resume-claude", "/resume-claude" },
    { "Continue after an interruption", "Alt+G", "/go" },
    { "Work on a goal until it is done …", "/goal", "/goal " },
    { "Goal: show it", "/goal i", "/goal i" },
    { "Goal: pause", "/goal p", "/goal p" },
    { "Goal: resume", "/goal r", "/goal r" },
    { "Goal: end it", "/goal s", "/goal s" },
    { "Stop the model", "Esc Esc", function()
      maki.ui.flash("Press Esc twice to stop the model. A waiting message comes back with ↑.")
    end },
    { "Rename this chat …", "/rename", "/rename " },
    { "Ask a quick side question …", "/btw", "/btw " },
    { "Search in this chat", "Ctrl+F", action("search") },
    { "Copy this chat into a new one", "/fork", "/fork" },
    { "Summarize this chat to save tokens", "/compact", "/compact" },
  },
  {
    "Model",
    { "Choose the model", "Ctrl+L", "/model" },
    { "Go on with another model", "/handoff", "/handoff" },
    { "Choose how long it thinks", "Alt+T", "/thinking" },
    { "How long each model thinks at first", "/thinking-default", "/thinking-default" },
    { "Budget and tokens used", "/usage", "/usage" },
    { "Which of my models is the fastest", "/speed", "/speed" },
  },
  {
    "Files and commands",
    { "See what changed in the files", "/diff", "/diff" },
    { "Take back changes to files", "/undo", "/undo" },
    { "Look at files of this chat", "Alt+V", "/view" },
    { "Browse this folder", "/view .", "/view ." },
    { "Insert a file into the message", "Ctrl+S", action("file_picker") },
    { "Dictate: press, speak, press again", "Alt+M", "/voice" },
    { "Live output: fold or unfold", "Alt+L", "/logs" },
    { "Live output: read all of it", "Alt+R", "/logs read" },
    { "Live output: show a log file …", "/logs", "/logs " },
    { "Live output: close it", "/logs off", "/logs off" },
    { "Run a command in the background …", "/bg", "/bg " },
    { "Move the running command to the background", "Ctrl+B", require("nominal.commands").to_background },
    { "What is running in the background", "Ctrl+X", "/tasks" },
    { "Look inside the workers: steps, reports, stop", "Alt+W", "/workers" },
    { "Change the folder …", "/cd", "/cd " },
  },
  {
    "Settings",
    { "API keys", "nominal setup", launcher("setup") },
    { "Instructions for DeepSeek V4.1 Flash", "AGENTS.md", instructions("AGENTS.md") },
    { "Instructions for Claude", "CLAUDE.md", instructions("CLAUDE.md") },
    { "Instructions for all other models", "OTHER.md", instructions("OTHER.md") },
    { "MCP servers", "/mcp", "/mcp" },
    { "What it remembers", "/memory", "/memory" },
    { "Customize the bottom bar", "/bar", "/bar" },
    { "Side column: show or hide", "Alt+B", "/side" },
    { "Desktop notifications: on or off", "/notifications", "/notifications" },
    { "Light and movement: on or off", "/effects", "/effects" },
    { "Pictures by the graphics card: on or off", "/effects glow", "/effects glow" },
    { "Colors", "/theme", "/theme" },
    { "All shortcuts", "/help", "/help" },
    { "Quit", "/exit", "/exit" },
  },
}

local function menu()
  local items = {}
  for _, group in ipairs(MENU) do
    for i = 2, #group do
      local e = group[i]
      items[#items + 1] = { label = e[1], detail = util.keys(e[2]), section = group[1], run = e[3] }
    end
  end
  local r = ListPicker.open(items, { title = " Menu · type to search " })
  if r.type ~= "choice" or not r.item then
    return
  end
  local run = r.item.run
  if type(run) == "function" then
    run()
  elseif run:sub(-1) == " " then
    -- In front of what is already typed, so a draft becomes the rest of the command
    -- The input comes back a moment after the menu closes. Offsets are bytes from 0, the cursor goes to the end.
    for _ = 1, 20 do
      local st = maki.ui.input()
      if st and maki.ui.input_edit({
        start = 0,
        stop = 0,
        text = run,
        cursor = #run + #st.text,
        version = st.version,
        session_id = st.session_id,
      }) then
        return
      end
      maki.async.sleep(20)
    end
    maki.ui.flash("Type this yourself: " .. run)
  else
    local ok, err = maki.api.run_command(run)
    if not ok then
      maki.ui.flash(tostring(err))
    end
  end
end

maki.api.register_command({ name = "/menu", description = "Everything nominal can do, with search (" .. util.keys("F1") .. ")", handler = menu })
maki.keymap.set({ "n", "i" }, "<F1>", function()
  maki.async.spawn(menu) -- keys wait for their handler, the menu must not hold them up
end, { desc = "Menu" })
