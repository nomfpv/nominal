-- A panel on the right with the live output of log files, and desktop notifications from the model.
-- The model decides what is shown (live_log), files its commands write to are found by themselves, and /logs <file> links one
-- by hand. Alt+L folds the panel to a narrow strip. Alt+R opens a log in a big window, to scroll back, fold it or take it out:
-- maki gives clicks and the wheel only to a window that has the keyboard, never to the panel.
local util = require("nominal.util")
local M = {}

local POLL = 400
local CHUNK = 256 * 1024 -- read at most this much at once; a log that grows faster skips ahead
local MAX_LINES = 2000
local READ_LINES = 10000 -- in the big window
local MAX_LOGS = 6
local LINGER = 30 -- a finished command stays this long, a failed one until it is closed
local MIN_COLUMNS = 90
local FORGET = 60 -- a file found by itself goes when its command is done and it was quiet this long

-- session -> { logs, folded, win, buf, polling }
local panels = {}

-- What a terminal would show of the line: no escape sequences, and progress bars only in their last state
local function clean(line)
  line = maki.text.to_utf8(line) -- logs of Windows programs often aren't UTF-8
  line = line:gsub("\27%][^\7\27]*[\7\27]\\?", ""):gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("\27[ -/]*[0-~]", "")
  line = line:gsub("\r+$", ""):gsub("^.*\r", ""):gsub("\t", "    "):gsub("[%z\1-\31\127]", "")
  return line
end

local function new_log(path, title, max)
  return {
    path = path,
    title = title or maki.fs.basename(path),
    lines = {},
    rest = "",
    offset = 0,
    state = "waiting",
    changed = os.time(),
    started = os.time(),
    max = max or MAX_LINES,
  }
end

-- Reads what is new. Returns true if there was something.
local function poll(log)
  local meta = maki.fs.metadata(log.path)
  if not meta or not meta.is_file then
    log.state = log.state == "waiting" and "waiting" or "gone"
    return
  end
  log.state = "open"
  if meta.size < log.offset then -- emptied or replaced: start over
    log.offset, log.lines, log.rest = 0, {}, ""
  end
  if meta.size == log.offset then
    return
  end
  local cut = meta.size - log.offset > CHUNK
  if cut then
    log.offset, log.lines, log.rest = meta.size - CHUNK, {}, ""
  end
  local bytes = maki.fs.read_bytes(log.path, { offset = log.offset, len = CHUNK })
  if not bytes then
    return
  end
  log.offset += buffer.len(bytes)
  log.changed = os.time()
  local parts = (log.rest .. buffer.tostring(bytes)):split("\n")
  log.rest = table.remove(parts):sub(-CHUNK)
  if cut then
    table.remove(parts, 1) -- starts in the middle of a line
  end
  for _, p in ipairs(parts) do
    log.lines[#log.lines + 1] = clean(p)
  end
  if #log.lines > log.max then
    log.lines = table.move(log.lines, #log.lines - log.max + 1, #log.lines, 1, {})
  end
  return true
end

local function wrap(text, width)
  local pieces = {}
  text = text:sub(1, 4000)
  repeat
    local cut = maki.ui.truncate_text(text, width)
    -- A character wider than the panel: don't loop on it
    pieces[#pieces + 1] = cut.head ~= "" and cut.head or text
    text = cut.head ~= "" and cut.tail or ""
  until text == ""
  return pieces
end

-- The last rows of a log, wrapped
local function tail(log, width, rows)
  local all = log.lines
  local last = clean(log.rest)
  local out = {}
  local i = last ~= "" and #all + 1 or #all
  while i > 0 and #out < rows do
    local pieces = wrap(i > #all and last or all[i], width)
    for n = #pieces, 1, -1 do
      if #out < rows then
        table.insert(out, 1, pieces[n])
      end
    end
    i -= 1
  end
  return out
end

local function draw(p)
  local size = maki.ui.terminal_size()
  local cols, rows = size.cols, size.rows
  local width = p.folded and 6 or math.clamp(math.floor(cols * 0.4), 30, 90)
  if cols < MIN_COLUMNS then
    p.win:hide()
    return
  end
  if p.width ~= width then
    p.win:set_config({ width = width, title = p.folded and "" or " Live output " })
    p.width = width
  end
  p.win:show()
  if p.folded then
    p.buf:set_lines({ { { "◂ " .. #p.logs, "tool_path" } } })
    return
  end
  local inner = (p.win.width and p.win.width > 0 and p.win.width or width) - 2
  local space = math.max(rows - 6 - #p.logs, #p.logs)
  local out = {}
  local open = 0
  for _, log in ipairs(p.logs) do
    open += log.folded and 0 or 1
  end
  for _, log in ipairs(p.logs) do
    local quiet = os.time() - log.changed
    local info = log.code and (log.code == 0 and "done" or "error " .. log.code) .. " in " .. util.time((log.ended or os.time()) - log.started)
      or log.state == "gone" and "deleted"
      or log.state == "open" and quiet >= 5 and util.time(os.time() - log.started) .. ", quiet " .. util.age(quiet)
      or util.time(os.time() - log.started)
    out[#out + 1] = {
      { log.folded and "▸ " or "▾ ", "tool_path" },
      { util.short(log.title, math.max(inner - 6 - maki.ui.display_width(info), 8)), "bold" },
      { "  " .. info, log.code and log.code ~= 0 and "tool_error" or "dim" },
    }
    if not log.folded then
      local share = math.floor(space / open)
      space -= share
      open -= 1
      local body = log.state == "waiting" and wrap("Waiting for " .. log.path, inner) or tail(log, inner, share)
      for r = 1, share do
        if open == 0 and r > #body then
          break
        end
        out[#out + 1] = body[r] or ""
      end
    end
  end
  p.buf:set_lines(out)
end

local function close(session)
  local p = panels[session]
  panels[session] = nil
  if p and p.win then
    p.win:close()
  end
end

local function remove(session, path)
  local p = panels[session]
  for i, log in ipairs(p and p.logs or {}) do
    if log.path == path then
      table.remove(p.logs, i)
      if #p.logs == 0 then
        close(session)
      end
      return true
    end
  end
  return false
end

local function watch(session, p)
  maki.async.spawn(function()
    while panels[session] == p and p.win:is_open() do
      for i = #p.logs, 1, -1 do
        local log = p.logs[i]
        poll(log)
        local done = log.code == 0 and os.time() - log.ended > LINGER
        local forgotten = log.running and not log.running() and os.time() - log.changed > FORGET
        if done or forgotten then
          remove(session, log.path)
        end
      end
      if panels[session] ~= p then
        return
      end
      draw(p)
      maki.async.sleep(POLL)
    end
    if panels[session] == p then
      panels[session] = nil
    end
  end)
end

-- All of a log in a big window, also while it is being written. Returns "next" for Tab.
local function read(session, log)
  local several = #panels[session].logs > 1
  local own = new_log(log.path, log.title, READ_LINES)
  local buf = maki.ui.buf()
  local win = maki.ui.open_win(buf, {
    title = " " .. log.title .. " ",
    width = "90%",
    height = "90%",
    footer = {
      { "↑↓ PgUp PgDn", "scroll" },
      { "End", "newest" },
      several and { "Tab", "next log" } or { "Home", "start" },
      { "f", log.folded and "unfold in the panel" or "fold in the panel" },
      { "x", "take out" },
      { "o", "open on desktop" },
      { "Esc", "close" },
    },
  })
  local total, width = 1, math.max(win.width - 3, 10)
  local function fill()
    local out = {}
    local function add(line)
      for _, piece in ipairs(wrap(line, width)) do
        out[#out + 1] = piece
      end
    end
    for _, line in ipairs(own.lines) do
      add(line)
    end
    if own.rest ~= "" then
      add(clean(own.rest))
    end
    if #out == 0 then
      out[1] = own.state == "open" and "Nothing in it yet." or "Waiting for " .. own.path
    end
    total = #out
    buf:set_lines(out)
  end
  poll(own)
  fill()
  local top = total
  win:set_cursor(top)
  maki.async.spawn(function()
    while win:is_open() do
      maki.async.sleep(POLL)
      if win:is_open() and poll(own) then
        fill()
      end
    end
  end)
  local page = math.max(win.height - 3, 1)
  local result
  while true do
    local ev = win:recv()
    if not ev or ev.type == "close" then
      break
    end
    local key = ev.key
    local step = key and ({ ["<Down>"] = 1, j = 1, ["<Up>"] = -1, k = -1, ["<PageDown>"] = page, ["<Space>"] = page, ["<PageUp>"] = -page })[key]
    if key == "<Esc>" or key == "q" or key == "<CR>" then
      break
    elseif key == "<Tab>" and several then
      result = "next"
      break
    elseif key == "f" then
      log.folded = not log.folded
      break
    elseif key == "x" then
      remove(session, log.path)
      break
    elseif key == "o" then
      local ok, err = util.helper("_open", log.path)
      maki.ui.flash(ok and "Opened on the desktop" or tostring(err))
    elseif key == "<Home>" or key == "g" then
      top = 1
      win:set_cursor(top)
    elseif key == "<End>" or key == "G" then
      top = total
      win:set_cursor(top)
    elseif step then
      -- The first step up from the end has to leave the screen, not only move in it
      if step < 0 and top > total - page then
        top = math.max(total - page, 1)
      end
      top = math.clamp(top + step, 1, total)
      win:set_cursor(top)
    end
  end
  win:close()
  return result
end

-- Whether the panel is there; it and the side column share the right edge
function M.open(session)
  return panels[session] ~= nil
end

function M.width(session)
  local p = panels[session]
  return p and (maki.ui.terminal_size() or { cols = 0 }).cols >= MIN_COLUMNS and p.width or nil
end

-- running: only for a file found by itself, tells whether its command still runs
function M.add(path, title, session, running)
  require("nominal.start").hide() -- it would leave the panel no room
  local p = panels[session]
  if not p then
    p = { logs = {}, folded = false }
    p.buf = maki.ui.buf()
    p.win = maki.ui.open_win(p.buf, {
      split = "right",
      width = 40,
      focus = false,
      title = " Live output ",
      footer = { { "Alt+L", "fold" }, { "Alt+R", "read" } },
      session = session,
    })
    panels[session] = p
    watch(session, p)
  end
  for _, log in ipairs(p.logs) do
    if log.path == path then
      log.title = title or log.title
      log.running = running and log.running -- asked for by name now: it stays
      return
    end
  end
  if #p.logs >= MAX_LOGS then
    table.remove(p.logs, 1)
  end
  local log = new_log(path, title)
  log.running = running
  p.logs[#p.logs + 1] = log
end

-- The command that writes this log ended
function M.finished(path, code)
  for _, p in pairs(panels) do
    for _, log in ipairs(p.logs) do
      if log.path == path then
        log.code, log.ended = code, os.time()
      end
    end
  end
end

local function toggle()
  local p = panels[maki.session.current()]
  if not p then
    return maki.ui.flash("No live output yet. Show a file with /logs <file>, or run /bg <command>")
  end
  p.folded = not p.folded
  draw(p)
end

-- Alt+R, /logs read. Starts with the newest log that is not folded.
local function reader()
  local session = maki.session.current()
  local p = panels[session]
  if not p then
    return maki.ui.flash("No live output yet. Show a file with /logs <file>, or run /bg <command>")
  end
  local i = #p.logs
  while i > 1 and p.logs[i].folded do
    i -= 1
  end
  while p.logs[i] and read(session, p.logs[i]) == "next" do
    i = i % #p.logs + 1
  end
end
maki.keymap.set({ "n", "i" }, "<M-r>", function()
  maki.async.spawn(reader) -- keys wait for their handler
end, { desc = "Read the live output, scroll back" })

-- Files a command of the model writes to: "> x.log", "2> x", "| tee x.log". Shown once the command takes a while.
local TEXT = { [""] = true, log = true, txt = true, out = true, err = true }
local function targets(input)
  local command = input.command:gsub("<<%-?%s*['\"]?(%w+)['\"]?.-\n%1", "") -- the text of a heredoc is no command
  local dir = input.workdir or command:match("^%s*cd%s+([^%s;&|]+)%s*&&")
  local out = {}
  local function add(p)
    p = p:gsub("^[\"']", ""):gsub("[\"']$", "")
    if p == "" or p:find("[$`*&]") or p:find("^/dev/") or p:lower() == "nul" or not TEXT[(maki.fs.ext(p) or ""):lower()] then
      return
    end
    local absolute = p:find("^[/~\\]") or p:find("^%a:")
    out[#out + 1] = util.path(dir and not absolute and util.path(dir) .. "/" .. p or p)
  end
  for _, word in ipairs({ '"[^"\n]+"', "'[^'\n]+'", "[^%s\"'&|;<>()]+" }) do
    for p in command:gmatch(">%s*(" .. word .. ")") do
      add(p)
    end
    for p in command:gmatch("%f[%w]tee%s+(" .. word .. ")") do
      add(p)
    end
    for p in command:gmatch("%f[%w]tee%s+%-a%s+(" .. word .. ")") do
      add(p)
    end
  end
  return out
end
local ended = {} -- tool id -> true
maki.api.create_autocmd("ToolDone", {
  callback = function(ev)
    if ev.data.tool == "bash" then
      ended[ev.data.tool_id] = true
    end
  end,
})
local function find(input, session, id)
  local paths = targets(input)
  if #paths == 0 or not maki.ui.terminal_size() then
    return
  end
  local start, sizes = os.time(), {}
  local function running()
    return id ~= nil and id ~= "" and not ended[id]
  end
  maki.async.spawn(function()
    -- A command moved to the background counts as ended, but its file still grows
    while #paths > 0 and (running() or os.time() - start < 15) do
      maki.async.sleep(2000)
      for i = #paths, 1, -1 do
        local meta = maki.fs.metadata(paths[i])
        local now = os.time()
        if meta and meta.is_file and meta.size > 0 and now - start >= 3 and (meta.mtime or 0) >= start - 1 then
          local grew = sizes[paths[i]] and sizes[paths[i]] ~= meta.size
          if (running() or grew) and util.status(session) then
            M.add(paths[i], nil, session, running)
            table.remove(paths, i)
          end
        end
        if paths[i] then
          sizes[paths[i]] = meta and meta.size
        end
      end
    end
  end)
end
maki.api.set_slot("tool.bash.input", function(prev, input, ctx)
  if type(input.command) == "string" and ctx.session_id and not ctx.task_id then
    local ok, err = pcall(find, input, ctx.session_id, ctx.tool_id)
    if not ok then
      maki.log.warn("live output: " .. tostring(err))
    end
  end
  return prev(input, ctx)
end)

maki.keymap.set({ "n", "i" }, "<M-l>", toggle, { desc = "Fold or unfold the live output" })
maki.api.register_command({
  name = "/logs",
  description = "Live output on the right: /logs <file> links one, /logs folds, /logs read opens all of it, /logs off closes it",
  nargs = "*",
  handler = function(opts)
    local arg = util.trim(opts.args)
    if arg == "" then
      toggle()
    elseif arg == "read" then
      reader()
    elseif arg == "off" then
      close(maki.session.current())
    else
      M.add(util.path(arg), nil, maki.session.current())
    end
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    panels[ev.data.session_id] = nil
  end,
})

local function shown(session)
  local names = {}
  for _, log in ipairs(panels[session] and panels[session].logs or {}) do
    names[#names + 1] = ("%s (%s)"):format(log.title, log.path)
  end
  return #names > 0 and "Now in the panel: " .. table.concat(names, ", ") or "The panel is empty."
end

maki.api.register_tool({
  name = "live_log",
  audiences = { "main" },
  permission = "fs_read",
  description = "Show the live output of a log file to the user in a panel next to the chat, while it is being written. "
    .. "The file doesn't have to exist yet. Only for the user: the content is not returned to you.",
  schema = {
    type = "object",
    properties = {
      path = { type = "string", description = "The log file" },
      title = { type = "string", description = 'Short name for the panel, like "Kernel build"' },
      action = { type = "string", enum = { "show", "hide" }, description = "Default show" },
    },
    required = { "path" },
  },
  header = function(input)
    return util.short(input.title or input.path, 80) .. (input.action == "hide" and " (hide)" or "")
  end,
  handler = function(input, ctx)
    local session = ctx:session_id()
    local size = maki.ui.terminal_size()
    if not size or not util.status(session) then
      return "There is no panel in this session; carry on without it."
    end
    local path = util.path(input.path)
    if input.action == "hide" then
      local was = remove(session, path)
      return (was and "Removed. " or "It is not in the panel. ") .. shown(session)
    end
    M.add(path, input.title, session)
    return shown(session)
  end,
})
maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = "- The user wants to watch long work live in the side panel, and you decide what is worth showing there. "
    .. "Commands that may take longer than 15 seconds (builds, installs, tests, downloads, waiting loops): write the output to a log file too "
    .. "(`2>&1 | tee <file>` with pipefail) and call **live_log** for it before you start the command. The same for output that lands in some other file "
    .. "(the log of a program, VM, game, service or remote job). Show only the one or two that matter now, hide the others.",
})

maki.api.register_tool({
  name = "notify_user",
  audiences = { "main" },
  permission = "run",
  description = "Send the user a desktop notification. They see it even when they look at another window. It doesn't wait for an answer.",
  schema = {
    type = "object",
    properties = {
      message = { type = "string", description = "What to do or know, one or two short sentences, in the user's language" },
      title = { type = "string", description = "Default: nominal and the folder" },
      needs_action = {
        type = "boolean",
        description = "The user must do something now: the notification stays until they close it",
      },
    },
    required = { "message" },
  },
  header = function(input)
    return util.short(input.message, 100)
  end,
  handler = function(input)
    local title = input.title or "nominal · " .. maki.fs.basename(maki.uv.cwd() or "")
    -- Over SSH a desktop notification would open on the wrong computer: the terminal shows it instead
    if util.env("SSH_CONNECTION") or util.env("SSH_TTY") then
      maki.notify(title .. ": " .. input.message, "warn")
      return "Shown in the terminal, since the user is connected over SSH."
    end
    local args = { "_notify", title, input.message }
    if input.needs_action then
      args[4] = "stay"
    end
    local ok, err = util.helper(table.unpack(args))
    if not ok then
      maki.notify(title .. ": " .. input.message, "warn")
      return "Shown in the terminal only: " .. tostring(err)
    end
    return "Sent."
  end,
})
maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = "- Whenever the user has to do something while you keep working or waiting (click a button, plug something in, confirm a dialog, log in, "
    .. "test something), you must call **notify_user** with needs_action: the user is usually looking at another window. Say exactly what to do and where. "
    .. "Call it before the command that waits for them. Don't use it for routine progress or for your final answer.",
})

return M
