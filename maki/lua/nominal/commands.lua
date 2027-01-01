-- /clear /effort /go /bg, sending right away, and what the model should know about nominal
local util = require("nominal.util")
local meter = require("nominal.meter")
local providers = require("nominal.providers")
local motion = require("nominal.motion")
local M = {}

local function alias(name, target, description)
  maki.api.register_command({
    name = name,
    description = description,
    nargs = "*",
    handler = function(opts)
      local args = util.trim(opts.args)
      local ok, err = maki.api.run_command(target .. (args ~= "" and " " .. args or ""))
      if not ok then
        maki.ui.flash(tostring(err))
      end
    end,
  })
end
alias("/clear", "/new", "Start a new chat, like /new")
alias("/effort", "/thinking", "Thinking level: /effort low|high|max|off, or pick from a list")
alias("/resume", "/sessions", "Earlier chats, like /sessions")
alias("/quit", "/exit", "Quit, like /exit")

-- /go and Alt+G: continue after an interruption. maki keeps the unfinished answer in the conversation.
local function go(extra)
  local session = maki.session.current()
  if util.status(session) ~= "idle" then
    return maki.ui.flash("The model is still working. Press Esc twice to stop it first.")
  end
  if #(maki.session.messages({ last = 1 }) or {}) == 0 then
    return maki.ui.flash("Nothing to continue yet. Just type your message.")
  end
  maki.api.exec_autocmds("User", { pattern = "NominalGo", data = { session_id = session } })
  local text = "Continue exactly where you stopped. Don't start over, repeat what is done or comment on the interruption. "
    .. "If a command was interrupted, check its state and run it again only if it is still needed."
  if extra ~= "" then
    text = text .. "\n\nThe user adds: " .. extra
  end
  maki.session.notify(text, { session = session, wake = true, display = "▸ continue " .. extra })
end
maki.api.register_command({
  name = "/go",
  description = util.keys("Continue after an interruption (Alt+G); /go <text> adds a remark"),
  nargs = "*",
  handler = function(opts)
    go(util.trim(opts.args))
  end,
})
util.alt("g", function()
  go("")
end, "Continue after an interruption")
M.go = go -- /handoff sends the failed turn on with the new model the same way

-- A message sent while a command blocks moves that command to the background, so the model can answer
local running = {} -- session -> tool id -> true, for bash calls of the main chat
local busy = {} -- session -> true while a turn runs
local waiting = {} -- session -> true while a sent message waits for that turn
local queued = {} -- session -> texts sent while a turn runs; the turn may have taken some of them since
local stopping = {} -- session -> what to do once its turn is stopped
function M.stopping(session)
  return stopping[session] ~= nil
end
local function make_way(session, ms)
  maki.defer_fn(function()
    -- Only the tab in front can be moved
    if waiting[session] and running[session] and next(running[session]) and maki.session.current() == session then
      waiting[session] = nil
      maki.ui.action("background")
    end
  end, ms)
end
maki.api.create_autocmd({ "ToolStart", "ToolDone" }, {
  callback = function(ev)
    local d = ev.data
    if d.tool ~= "bash" and d.tool ~= "workers" then
      return
    end
    running[d.session_id] = running[d.session_id] or {}
    running[d.session_id][d.tool_id] = ev.event == "ToolStart" or nil
    if ev.event == "ToolDone" then
      waiting[d.session_id] = nil -- the model gets the message now
    elseif waiting[d.session_id] then
      make_way(d.session_id, 1500) -- the model was still writing when it was sent
    end
  end,
})
maki.api.create_autocmd({ "TurnStart", "TurnEnd", "TurnError", "SessionEnd" }, {
  callback = function(ev)
    local session = ev.data.session_id
    busy[session] = ev.event == "TurnStart" or nil
    running[session], waiting[session], queued[session] = nil, nil, nil
  end,
})
-- A cancelled turn may end without TurnEnd
maki.api.create_autocmd("SessionStatusChanged", {
  pattern = "*",
  callback = function(ev)
    if ev.data.status == "idle" then
      local session = ev.data.session_id
      busy[session], running[session], waiting[session], queued[session] = nil, nil, nil, nil
      if stopping[session] then
        stopping[session]()
      end
    end
  end,
})
-- st: the input as it was sent. A message while the model is idle just starts a turn.
local function sent(st, ms)
  if busy[st.session_id] and util.trim(st.text) ~= "" and not st.text:find("^%s*/") then
    waiting[st.session_id] = true
    queued[st.session_id] = queued[st.session_id] or {}
    table.insert(queued[st.session_id], st.text)
    make_way(st.session_id, ms)
  end
end
-- A message for a Claude that works goes into the work that runs: the bridge hands it over, and claude takes it after the tool
-- it is at, without being interrupted. maki would keep it until the whole answer is done. False where that isn't possible.
local steered = {} -- session -> texts handed over in this turn
local hand
local function steer(st)
  local now = st and meter.chat(st.session_id).now
  local text = st and util.trim(st.text) or ""
  if not now or now.subscription ~= "claude-sub" or text == "" or text:find("^[/!]") or #(st.images or {}) > 0 then
    return false
  end
  local session = st.session_id
  local ok = maki.ui.input_edit({ start = 0, stop = #st.text, text = "", version = st.version, session_id = session })
  if not ok then
    return false
  end
  return hand(session, text)
end
-- The bridge passes {text} on to the claude that works in {session}
hand = function(session, text)
  local all = steered[session] or {}
  steered[session] = all
  all[#all + 1] = text
  local file = maki.fs.joinpath(meter.bridge_file(session, "steer"), ("%013d-%03d.txt"):format(math.floor(motion.clock()), #all))
  local c = meter.chat(session)
  c.steered = all
  c.handing = (c.handing or 0) + 1 -- shown at once, before the bridge says it has it
  local name = maki.fs.basename(file)
  c.writing = c.writing or {}
  c.writing[name] = true -- counted like the file it becomes, so it is never counted twice
  maki.async.spawn(function()
    maki.fs.mkdir(maki.fs.dirname(file), { parents = true })
    maki.fs.atomic_write(file, text)
    c.writing[name] = nil
    require("nominal.stage").wake()
    -- The bridge takes it within a moment. If it doesn't, it isn't listening: then it waits in maki's queue, where it is seen
    maki.async.sleep(3000)
    c.handing = math.max((c.handing or 1) - 1, 0)
    if maki.fs.rm(file) then
      for i, t in ipairs(steered[session] or {}) do
        if t == text then
          table.remove(steered[session], i)
          break
        end
      end
      local st = maki.ui.input()
      if not st or st.session_id ~= session then -- another tab is in front: its input is not ours
        maki.session.prompt(text, { session = session })
        sent({ session_id = session, text = text }, 1500)
      else
        local typed = st.text -- what was typed meanwhile goes back into the input afterwards
        maki.ui.input_edit({ start = 0, stop = #typed, text = text, version = st.version, session_id = session })
        st = maki.ui.input()
        maki.ui.input_submit({ version = st.version, session_id = session })
        sent({ session_id = session, text = text }, 1500)
        if typed ~= "" then
          st = maki.ui.input()
          maki.ui.input_edit({ start = 0, stop = #st.text, text = typed, version = st.version, session_id = session })
        end
      end
    end
    require("nominal.stage").wake()
  end)
  return true
end

-- The answer was over before claude took them: sent as the next message, or back into the input after a stop
local function unsteer(session, stopped)
  local all = steered[session]
  steered[session] = nil
  meter.chat(session).steered = nil
  if not all then
    return
  end
  maki.async.spawn(function()
    local dir, left = meter.bridge_file(session, "steer"), {}
    for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
      left[#left + 1] = maki.fs.joinpath(dir, e[1])
    end
    for _, f in ipairs(left) do
      maki.fs.rm(f)
    end
    local n = math.min(#left + (stopped and meter.steer(session) or 0), #all)
    if n == 0 then
      return
    end
    local st = maki.ui.input()
    if not st or st.session_id ~= session then -- only the tab in front has an input
      maki.session.prompt(table.concat(all, "\n\n", #all - n + 1), { session = session })
      return
    end
    local text = table.concat(all, "\n\n", #all - n + 1) .. (util.trim(st.text) ~= "" and "\n\n" or "")
    maki.ui.input_edit({ start = 0, stop = 0, text = text, version = st.version, session_id = session })
    if not stopped then
      st = maki.ui.input()
      maki.ui.input_submit({ version = st.version, session_id = session })
    end
  end)
end
maki.api.create_autocmd({ "TurnEnd", "TurnError" }, {
  callback = function(ev)
    unsteer(ev.data.session_id, ev.data.reason ~= "finished")
  end,
})
maki.api.create_autocmd("SessionStatusChanged", {
  pattern = "*",
  callback = function(ev)
    if ev.data.status == "idle" then -- a cancelled turn may end without TurnEnd
      unsteer(ev.data.session_id, true)
    end
  end,
})

-- What Enter does, for text that a plugin put there
local function submit()
  local st = maki.ui.input()
  if st and not steer(st) and maki.ui.input_submit({ version = st.version, session_id = st.session_id }) then
    sent(st, 1500)
  end
end

maki.keymap.set("i", "<CR>", function(ev)
  local st = ev.input
  -- While recording, Enter finishes it and then sends
  if require("nominal.voice").enter(submit) or steer(st) then
    return
  end
  ev.fallback()
  if st then
    sent(st, 1500)
  end
end, { desc = "Send" })

-- A message from the phone for a session that works (`nominal remote`): it goes the way Enter takes it. Hidden, as /_ commands are.
maki.api.register_command({
  name = "/_add",
  description = "",
  nargs = "*",
  handler = function(opts)
    local session, text = opts.args:match("^(%S+) (.*)$")
    if not session then
      return
    end
    local now = meter.chat(session).now
    if now and now.subscription == "claude-sub" and not text:find("^%s*[/!]") then
      hand(session, util.trim(text))
    elseif maki.session.prompt(text, { session = session }) then
      sent({ session_id = session, text = text }, 1500)
    end
  end,
})

-- The messages that still wait, oldest first
local function still_queued(session)
  local all = queued[session] or {}
  local info = maki.session.read({ session = session })
  local q = info and info.queue or {}
  if q.texts then -- Up can take any of them back into the input
    return table.move(q.texts, 1, #q.texts, 1, {})
  end
  local n = math.min(q.count or 0, #all)
  return table.move(all, #all - n + 1, #all, 1, {})
end

-- Stops the answer and sends what is typed, and what still waited, as the next message. maki has no call for stopping, so
-- the launcher presses Esc twice in its console. Returns false where that isn't possible.
local function stop_and_send(session)
  if not util.env("NOMINAL_CONSOLE") or stopping[session] then
    return false
  end
  local before = still_queued(session)
  local function send()
    stopping[session] = nil
    local st = maki.ui.input()
    if not st or st.session_id ~= session then
      return
    end
    if #before > 0 then -- stopping empties the queue
      local text = table.concat(before, "\n\n") .. (util.trim(st.text) ~= "" and "\n\n" or "")
      maki.ui.input_edit({ start = 0, stop = 0, text = text, version = st.version, session_id = session })
      st = maki.ui.input()
    end
    local ok, err = maki.ui.input_submit({ version = st.version, session_id = session })
    if not ok then
      maki.ui.flash(tostring(err))
    end
  end
  stopping[session] = function()
    maki.defer_fn(send, 1)
  end
  local ok = util.helper("_stop")
  if not ok then
    stopping[session] = nil
    return false
  end
  maki.defer_fn(function()
    if stopping[session] then
      stopping[session] = nil
      maki.ui.flash("The answer could not be stopped. Press Esc twice, then Enter.")
    end
  end, 3000)
  return true
end

-- Ctrl+X Ctrl+S (like Claude Code), Alt+S or Ctrl+Enter (where the terminal tells it from Enter): a running command goes to the background, so that the message gets there now.
local function send_now(ev)
  local st = ev.input
  if not st then
    return
  end
  local session, empty = st.session_id, util.trim(st.text) == ""
  local now = meter.chat(session).now
  -- What waits in maki's queue goes into Claude's work too
  local waits = empty and now and now.subscription == "claude-sub" and still_queued(session) or {}
  if #waits > 0 then
    maki.async.spawn(function()
      for _, text in ipairs(waits) do
        if not maki.ui.action("pop_queue") then
          return
        end
        local mine = queued[session] or {}
        for i, t in ipairs(mine) do
          if t == text then
            table.remove(mine, i)
            break
          end
        end
        hand(session, util.trim(text))
      end
      if next(now.running) then
        meter.to_background(session)
      end
    end)
    return
  end
  if steer(st) or (empty and now and (now.steer or 0) > 0) then
    if next(now.running) then -- it takes the message when the command is out of the way
      maki.async.spawn(function()
        meter.to_background(session)
      end)
    end
    return
  end
  if empty and #still_queued(session) == 0 then
    return
  end
  -- Only agy has to be stopped: it hears nothing until its whole answer is done. All others get it with their next step.
  if now and now.subscription == "antigravity" and not st.text:find("^%s*/") and stop_and_send(session) then
    return
  end
  if empty then -- already sent, so only the command is in its way
    waiting[session] = true
    return make_way(session, 50)
  end
  local ok, err = maki.ui.input_submit({ version = st.version, session_id = st.session_id })
  if not ok then
    return maki.ui.flash(tostring(err))
  end
  sent(st, 50)
end
-- nominal: on a Mac Option+S types "ß", there the chord Ctrl+X Ctrl+S below is the key
if not util.MAC then
  maki.keymap.set("i", "<M-s>", send_now, { desc = "Send now, without waiting for the answer or command" })
end
maki.keymap.set("i", "<C-CR>", send_now, { desc = "Send now, without waiting for the answer or command" })
if util.MAC then -- maki binds only Alt+T itself
  util.alt("t", function()
    maki.api.run_command("/thinking")
  end, "Thinking effort")
end

-- Ctrl+X opens the tasks. With a message typed or waiting it first waits a moment for Ctrl+S.
local chord_timer
local function tasks()
  chord_timer = nil
  maki.api.run_command("/tasks")
end
local function chord()
  maki.keymap.set("i", "<C-x>", function(ev)
    if chord_timer then
      chord_timer:stop()
    end
    if ev.input and (util.trim(ev.input.text) ~= "" or #still_queued(ev.input.session_id) > 0) then
      chord_timer = maki.defer_fn(tasks, 1000)
    else
      tasks()
    end
  end, { desc = util.keys("Tasks; Ctrl+X Ctrl+S sends now") })
  maki.keymap.set("i", "<C-s>", function(ev)
    if chord_timer then
      chord_timer:stop()
      chord_timer = nil
      send_now(ev)
    else
      maki.ui.action("file_picker")
    end
  end, { desc = "File picker" })
  if util.MAC then -- like in the shell. maki has these on Alt+Z and Alt+O, which type "Ω" and "ø"
    for key, action in pairs({ u = "undo", e = "edit_input" }) do
      maki.keymap.set("i", "<C-" .. key .. ">", function(ev)
        if not chord_timer then
          return ev.fallback()
        end
        chord_timer:stop()
        chord_timer = nil
        maki.ui.action(action)
      end, { desc = key == "u" and "After ⌃X: undo typing" or "After ⌃X: edit the message in your editor" })
    end
  end
end
-- maki's own plugins load after this file and the last binding of a key wins, so bind once the chat is there
local bound = false
maki.api.create_autocmd("SessionFocusChanged", {
  callback = function()
    if not bound then
      bound = true
      chord()
    end
  end,
})

-- Ctrl+B, also for commands that run inside the Claude subscription
function M.to_background()
  maki.async.spawn(function() -- keys wait for their handler
    local r = meter.to_background(maki.session.current())
    maki.ui.flash(r == true and "Moved to the background" or r)
  end)
end
maki.keymap.set({ "n", "i" }, "<C-b>", M.to_background, { desc = "Move the running command to the background" })

-- /bg <command>: your own command in the background, with its output in the live panel
local jobs = {} -- its log -> the job of maki that runs it, for a stop by click
-- Whether a command of /bg writes this log and still runs
function M.runs_bg(log)
  return jobs[log] ~= nil
end
-- Stops a command of /bg, named by its log. Whether it was one.
function M.stop_bg(log)
  local job = jobs[log]
  if not job then
    return false
  end
  maki.fn.jobstop(job)
  return true
end
maki.api.register_command({
  name = "/bg",
  description = "/bg <command> runs it in the background, /bg lists what runs there",
  nargs = "*",
  handler = function(opts)
    local command = util.trim(opts.args)
    if command == "" then
      return maki.api.run_command("/tasks")
    end
    local session = maki.session.current()
    local dir = maki.session.data_dir({ session = session })
    maki.fs.mkdir(dir, { parents = true })
    local log = maki.fs.joinpath(dir, ("bg-%d-%d.log"):format(os.time(), math.random(1000, 9999)))
    maki.fs.write(log, "")
    local title = util.short(command, 70)
    -- The shell writes the log itself: Git Bash on Windows can't write to a file maki opened. Valid in cmd.exe too.
    local close = command:find("#") and "\n)" or ")" -- a comment must not swallow the bracket
    local id, err = maki.fn.jobstart(('(%s%s >> "%s" 2>&1'):format(command, close, (log:gsub("\\", "/"))), {
      scope = { session = session },
      shared = true,
      on_exit = function(_, code)
        jobs[log] = nil
        local result = code == 0 and "done" or ("exit code " .. code)
        maki.ui.chat_item({
          id = log,
          session = session,
          label = "bg",
          title = title,
          status = code == 0 and "done" or "failed",
          detail = title .. "  " .. result,
        })
        require("nominal.live").finished(log, code)
        meter.job(session, log, title, code == 0 and "done" or "failed")
        -- For the model to know, without waking it up
        maki.session.notify(
          ("The user's own background command ended (%s).\nCommand: %s\nOutput: %s"):format(result, command, log),
          { session = session }
        )
      end,
    })
    if not id then
      return maki.ui.flash("Could not start it: " .. tostring(err))
    end
    jobs[log] = id
    maki.ui.chat_item({ id = log, session = session, label = "bg", title = title, status = "running" })
    require("nominal.live").add(log, title, session)
    meter.job(session, log, title)
    require("nominal.stage").wake()
  end,
})

local MODELS = {
  vibe = "- mistral-vibe/: deepseek-v4-1-flash-1017, mistral-5-flash, mistral-5-nano, zai-glm-5-3, zai-glm-5-3-flash, mistral-large-4, mistral-medium-3-5, mistral-small-2603, codestral-2508, ministral-14b-2512",
  api = "- mistral-api/: deepseek-v4-1-flash-1017, mistral-5-flash, mistral-5-nano, zai-glm-5-3, zai-glm-5-3-flash, zai-glm-5-4, mistral-large-4, mistral-medium-3-5, mistral-small-2603, codestral-2508, ministral-14b-2512",
  freepi = "- freepi/: deepseek-v4.1-flash",
  google = "- google/: gemini-4-neon, gemini-4-carbon, gemini-4-hydrogen, gemini-3.8-flash",
  claude = "- anthropic/: claude-opus-5-6, claude-sonnet-5-6, claude-haiku-5-5",
  ["claude-sub"] = "- claude-sub/ (the user's Claude subscription): claude-opus-5-6, claude-sonnet-5-6, claude-haiku-5-5, claude-fable-5-2",
  antigravity = "- antigravity/ (the user's Antigravity subscription): gemini-4-neon, gemini-4-carbon, gemini-helium, gemini-4-hydrogen; "
    .. "all with `\"$NOMINAL_BIN\" agent models`",
}

-- Those on the user's own computer, as the launcher found them at the start: the hint stays the same during a run
for id, server in pairs(providers.FOUND) do
  local names = {}
  for i = 1, math.min(#server.models, 20) do
    names[i] = server.models[i].id
  end
  table.sort(names) -- what is loaded comes first and changes, this list shouldn't
  MODELS[id] = ("- %s/ (%s on the user's own computer: free but slower, and several at once share it. "
    .. "Each other model has to be loaded first, so prefer one that is in use): %s"):format(id, server.name, table.concat(names, ", "))
end

function M.instructions(name)
  return maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", name)
end

-- AGENTS.md is written for DeepSeek V4.1 Flash and must not reach any other model. The bridge does the same for the
-- subscriptions (system() in bridge.rs).
local FLASH = { ["mistral-vibe"] = true, ["mistral-api"] = true, freepi = true }
local function instructions_for(model)
  local provider, id = model:match("^([^/]+)/(.+)$")
  if FLASH[provider] and id:find("^deepseek%-v4[.-]1%-flash") then
    return "AGENTS.md"
  elseif provider == "anthropic" or provider == "claude-sub" then
    return "CLAUDE.md"
  end
  return "OTHER.md"
end

-- maki keeps the system prompt a chat started with and only adds to it, so after a switch in /model the old file would
-- still be read. It starts a new one when a tool changes: goal_set ends in other spaces for each file (goal.lua).
-- maki asks for the instructions of a run first and for its tools right after.
local MARKS = { ["AGENTS.md"] = "", ["CLAUDE.md"] = " ", ["OTHER.md"] = "  " }
local mark = ""
function M.instructions_mark()
  return mark
end

function M.setup(keys)
  -- The model can't find this out itself: its commands don't get the keys
  local list = {}
  for _, id in ipairs({ "vibe", "api", "freepi", "google", "claude", "claude-sub", "antigravity", "local", "ollama" }) do
    if keys[id] then
      list[#list + 1] = MODELS[id]
    end
  end
  if #list > 0 then
    maki.api.register_prompt_hint({
      slot = "tool_usage",
      content = "- Models the user can use here, by provider:\n  "
        .. table.concat(list, "\n  ")
        .. "\n  To ask another model or give it work, use the **task** tool with `model` = `<provider>/<id>` from this list. "
        .. "Never run `nominal` or `maki` in bash for that. If a model fails, tell the user which one and why. "
        .. "anthropic/ models are expensive: give them work only when the user asks for Claude and there is no claude-sub/.",
    })
  end

  -- The user's own standing instructions. Asked before every run, so a switch in /model and a change in the file both
  -- work at once.
  if not util.env("NOMINAL_NO_AGENTS_MD") then
    maki.api.register_prompt_hint({
      slot = "after_instructions",
      prompt = "system",
      content = function(ctx)
        local session = ctx and ctx.session_id
        local file = instructions_for(util.model(session))
        local text = maki.fs.read(M.instructions(file)) or ""
        if session then
          mark = MARKS[file]
        end
        return text
      end,
    })
  end
end

return M
