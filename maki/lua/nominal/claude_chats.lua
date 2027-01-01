-- /resume-claude: go on with a chat of Claude Code from this folder. Claude Code keeps them in ~/.claude/projects/<folder>/<id>.jsonl;
-- the one that is picked becomes a chat of nominal with all its messages, on the model that is chosen now. Claude goes on in
-- that very chat of Claude Code, so Claude Code has all that is said in nominal, and the other way round.
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")
local info = require("nominal.info")

local M = {}
local on = {} -- session -> its model, as last seen: another chat coming to the front changes the model too
-- Which chat of nominal each chat of Claude Code became: { [path] = { session, size, touched, direct } }. size: how big the
-- file was when nominal last had it; direct: Claude goes on in it, so the file has all of nominal's chat
local IMPORTS = maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "claude-chats.json")
local function imports()
  return util.read_json(IMPORTS) or {}
end
-- Is the chat of nominal still there?
local function stored(id)
  for _, s in ipairs(maki.session.list() or {}) do
    if s.id == id then
      return true
    end
  end
  for _, s in ipairs(maki.session.live() or {}) do
    if s.id == id then
      return true
    end
  end
  return false
end
local TAIL = 256 * 1024 -- the title and the last prompt are written again and again, so the end of the file has them
-- Where the bridge learns which chat of Claude Code to go on in
local function hint(session)
  return maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "bridge", "claude-chat-" .. session:gsub("[^%w%-]", ""):sub(1, 80) .. ".json")
end
local function forget(session)
  maki.session.delete(session)
  maki.fs.rm(hint(session))
end

-- Where Claude Code keeps the chats of a folder: every character that is not a letter or a digit becomes "-"
function M.folder(cwd)
  local base = util.env("CLAUDE_CONFIG_DIR") or maki.fs.joinpath(maki.uv.os_homedir(), ".claude")
  return maki.fs.joinpath(base, "projects", (cwd:gsub("[^%w]", "-")))
end

local function decode(line)
  local ok, v = pcall(maki.json.decode, line)
  return ok and type(v) == "table" and v or nil
end

-- What a chat is about: its title, else the last thing that was asked
local function title_of(path, size)
  local bytes = maki.fs.read_bytes(path, { offset = size > TAIL and -TAIL or 0 })
  local text = bytes and buffer.tostring(bytes) or ""
  local custom, title, prompt
  for line in text:gmatch("[^\n]+") do
    if line:find('"custom-title"', 1, true) or line:find('"ai-title"', 1, true) or line:find('"last-prompt"', 1, true) then
      local e = decode(line)
      if e then
        custom, title = e.customTitle or custom, e.aiTitle or title
        prompt = e.lastPrompt or prompt
      end
    end
  end
  -- Like Claude Code: a name the chat was given goes before the one it made up
  return util.short(custom or title or prompt or "", 70)
end

-- The Claude the chat was on last, as nominal names it
local function claude_of(path, size)
  local bytes = maki.fs.read_bytes(path, { offset = size > TAIL and -TAIL or 0 })
  local model
  for id in (bytes and buffer.tostring(bytes) or ""):gmatch('"model":"(claude%-[%w%-]+)"') do
    model = id
  end
  return model and "claude-sub/" .. model or nil
end

-- How the chat was started: "cli" in Claude Code itself, "sdk-cli" with `claude -p`, as nominal starts it for its own
-- chats and workers. Every entry says it; the end is read first, as it is read for the title
-- How it began: one that nominal went on with has `claude -p`'s mark further on
local function entrypoint(path, size)
  local function find(offset, len)
    local bytes = maki.fs.read_bytes(path, { offset = offset, len = len })
    return (bytes and buffer.tostring(bytes) or ""):match('"entrypoint"%s*:%s*"([^"]*)"')
  end
  local found
  local at = 0
  while not found and at < size and at < 8 * 1024 * 1024 do
    found = find(at, 1024 * 1024)
    at = at + 1024 * 1024 - 64
  end
  return found
end

function M.list(cwd)
  local dir = M.folder(cwd)
  local out = {}
  for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
    if e[2] == "file" and e[1]:find("%.jsonl$") then
      local path = maki.fs.joinpath(dir, e[1])
      local meta = maki.fs.metadata(path)
      -- Those Claude Code itself doesn't list either
      if meta and meta.size > 0 and not (entrypoint(path, meta.size) or ""):find("^sdk") then
        out[#out + 1] = { path = path, id = e[1]:gsub("%.jsonl$", ""), mtime = meta.mtime or 0, size = meta.size }
      end
    end
  end
  table.sort(out, function(a, b)
    return a.mtime > b.mtime
  end)
  return out
end

-- Claude Code's tools as nominal has them: name and fields. A call to any other one, and its result, become text, so the
-- model doesn't learn to call tools that don't exist here
local function path_of(i)
  return i.file_path or i.path
end
local TOOLS = {
  Bash = function(i)
    return "bash", { command = i.command, description = i.description, timeout = tonumber(i.timeout) and math.ceil(i.timeout / 1000) or nil }
  end,
  Read = function(i)
    return "read", { path = path_of(i), offset = i.offset, limit = i.limit }
  end,
  Write = function(i)
    return "write", { path = path_of(i), content = i.content }
  end,
  Edit = function(i)
    return "edit", { path = path_of(i), old_string = i.old_string, new_string = i.new_string, replace_all = i.replace_all }
  end,
  MultiEdit = function(i)
    return "multiedit", { path = path_of(i), edits = i.edits }
  end,
  Grep = function(i)
    return "grep", { pattern = i.pattern, path = i.path }
  end,
  Glob = function(i)
    return "glob", { pattern = i.pattern, path = i.path }
  end,
  WebFetch = function(i)
    return "webfetch", { url = i.url }
  end,
  WebSearch = function(i)
    return "websearch", { query = i.query }
  end,
  TodoWrite = function(i)
    local todos = {}
    for _, t in ipairs(type(i.todos) == "table" and i.todos or {}) do
      todos[#todos + 1] = { content = t.content, status = t.status }
    end
    return #todos > 0 and "todo_write" or nil, { todos = todos }
  end,
}

local function result_text(content)
  if type(content) ~= "table" then
    return tostring(content or "")
  end
  local parts = {}
  for _, p in ipairs(content) do
    if p.type == "text" then
      parts[#parts + 1] = p.text
    elseif p.type == "image" then
      parts[#parts + 1] = "[a picture]"
    end
  end
  return table.concat(parts, "\n")
end

-- seen: per chat, which calls became text (their results follow them) and the agents of Claude Code by the call that started them
local function blocks(content, seen)
  if type(content) == "string" then
    return content ~= "" and { { type = "text", text = content } } or {}
  end
  local out = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if b.type == "text" and type(b.text) == "string" and b.text ~= "" then
      out[#out + 1] = { type = "text", text = b.text }
    elseif b.type == "tool_use" then
      local input = type(b.input) == "table" and b.input or {}
      local name, fields
      if TOOLS[b.name] then
        name, fields = TOOLS[b.name](input)
      end
      if name and next(fields) then
        out[#out + 1] = { type = "tool_use", id = b.id, name = name, input = fields }
      else
        seen.text[b.id or ""] = b.name
        local agent = seen.agents[b.id or ""]
        local what = agent and ("started agent %s of Claude Code (%s): %s"):format(agent.id, agent.description, util.short(input.prompt or "", 2000))
          or ("called %s: %s"):format(tostring(b.name), util.short(maki.json.encode(input), 2000))
        out[#out + 1] = { type = "text", text = "[In Claude Code: " .. what .. "]" }
      end
    elseif b.type == "tool_result" then
      local text = result_text(b.content)
      local called = seen.text[b.tool_use_id or ""]
      if called then
        out[#out + 1] = { type = "text", text = ("[Result of %s in Claude Code]\n%s"):format(called, text) }
      else
        -- The result as text; pictures in it are left out
        out[#out + 1] = { type = "tool_result", tool_use_id = b.tool_use_id, content = text, is_error = b.is_error == true or nil }
      end
    elseif b.type == "image" and type(b.source) == "table" and b.source.type == "base64" then
      out[#out + 1] = { type = "image", source = b.source }
    end
    -- thinking is bound to Claude's own system prompt and goes
  end
  return out
end

-- The agents a chat of Claude Code started: <chat>/subagents/agent-<id>.meta.json, by the call that started each
function M.agents(path)
  local dir = path:gsub("%.jsonl$", "") .. "/subagents"
  local out, list = {}, {}
  for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
    local id = e[1]:match("^agent%-(%w+)%.meta%.json$")
    local meta = id and decode(maki.fs.read(maki.fs.joinpath(dir, e[1])) or "")
    if meta then
      local a = { id = id, description = tostring(meta.description or meta.agentType or "agent"), finished = meta.finished == true }
      list[#list + 1] = a
      if type(meta.toolUseId) == "string" then
        out[meta.toolUseId] = a
      end
    end
  end
  table.sort(list, function(x, y)
    return x.id < y.id
  end)
  return out, list
end

-- What the model has to know at the start of a chat that comes from Claude Code
local function note(list)
  local lines = {
    "[nominal: this chat was begun in Claude Code and goes on here. Its tool calls are shown with nominal's tools where there is one "
      .. "(bash, read, write, edit, grep, ...), the others as text. Agents of Claude Code do not run any more and nothing reaches them.",
  }
  if #list > 0 then
    lines[#lines + 1] = "Its agents:"
    for _, a in ipairs(list) do
      lines[#lines + 1] = ("- %s: %s, %s"):format(a.id, a.description, a.finished and "finished" or "not finished")
    end
    lines[#lines + 1] = "One of them goes on with all it did, in Claude Code, as a worker with claude_agent set to its id and a task "
      .. "that says what to do now. Only when the user wants it or the work needs it."
  end
  return table.concat(lines, "\n") .. "]"
end

local CHUNK = 8 * 1024 * 1024 -- a chat of Claude Code can be hundreds of MB, more than maki reads at once

-- Every line of the file with the byte where it starts, read a piece at a time
local function each_line(path, size, fn)
  local offset, carry, carry_at = 0, "", 0
  while offset < size do
    local bytes = maki.fs.read_bytes(path, { offset = offset, len = CHUNK })
    if not bytes then
      return false
    end
    local text = buffer.tostring(bytes)
    if text == "" then
      break
    end
    local pos = 1
    while true do
      local nl = text:find("\n", pos, true)
      if not nl then
        break
      end
      if carry ~= "" then
        fn(carry .. text:sub(pos, nl - 1), carry_at)
        carry = ""
      else
        fn(text:sub(pos, nl - 1), offset + pos - 1)
      end
      pos = nl + 1
    end
    if pos <= #text then
      if carry == "" then
        carry_at = offset + pos - 1
      end
      carry = carry .. text:sub(pos)
    end
    offset = offset + #text
  end
  if carry ~= "" then
    fn(carry, carry_at)
  end
  return true
end

-- The messages of the chat as it was last: from its newest message back along parentUuid, through the notes Claude Code
-- puts in between (attachments, timings). Branches that were left (a rewind) and side chats of subagents stay out. A
-- compaction ends it: its summary is the first message. Only the lines of that chain are decoded a second time.
function M.messages(path)
  local agents, list = M.agents(path)
  local seen = { text = {}, agents = agents }
  local meta = maki.fs.metadata(path)
  if not meta then
    return nil, "can't read " .. path
  end
  local by, results, last = {}, {}, nil
  local ok = each_line(path, meta.size, function(line, at)
    if line:find('"uuid":', 1, true) then
      local e = decode(line)
      if e and type(e.uuid) == "string" and not e.isSidechain then
        by[e.uuid] = { uuid = e.uuid, parent = e.parentUuid, at = at, len = #line, compact = e.subtype == "compact_boundary" }
        if e.type == "user" or e.type == "assistant" then
          last = e.uuid
        end
        -- Calls made at the same time: each result hangs on its own call, beside the chain
        if e.type == "user" and type(e.parentUuid) == "string" and line:find('"tool_result"', 1, true) then
          results[e.parentUuid] = results[e.parentUuid] or {}
          table.insert(results[e.parentUuid], by[e.uuid])
        end
      end
    end
  end)
  if not ok then
    return nil, "can't read " .. path
  end
  local back, on, u, guard = {}, {}, last, 0
  while u and by[u] and not by[u].compact and guard < 1000000 do
    back[#back + 1] = by[u]
    on[u] = true
    u, guard = by[u].parent, guard + 1
  end
  -- Oldest first (chain[#chain] is the oldest, as the loop below expects), with the results beside the chain right after their call
  local forward = {}
  for i = #back, 1, -1 do
    forward[#forward + 1] = back[i]
    for _, r in ipairs(results[back[i].uuid] or {}) do
      if not on[r.uuid] then
        forward[#forward + 1] = r
      end
    end
  end
  local chain = {}
  for i = #forward, 1, -1 do
    chain[#chain + 1] = forward[i]
  end
  by, results, back, forward = nil, nil, nil, nil
  for i = 1, #chain do
    local bytes = maki.fs.read_bytes(path, { offset = chain[i].at, len = chain[i].len })
    local e = bytes and decode(buffer.tostring(bytes))
    chain[i] = e or {}
  end
  local messages = {}
  for i = #chain, 1, -1 do
    local x = chain[i]
    local m = type(x.message) == "table" and x.message
    if m and (x.type == "user" or x.type == "assistant") and not x.isMeta and not x.isApiErrorMessage then
      local role = x.type == "assistant" and "assistant" or "user"
      local content = blocks(m.content, seen)
      if #content > 0 then
        local prev = messages[#messages]
        -- One answer of Claude is written in several lines, one per block; and one role after another becomes one message
        if prev and prev.role == role then
          for _, b in ipairs(content) do
            prev.content[#prev.content + 1] = b
          end
        else
          messages[#messages + 1] = { role = role, content = content }
        end
      end
    end
  end
  -- A tool call at the very end without its result is closed by maki itself
  if #messages == 0 then
    return nil, "this chat has no messages"
  end
  -- In the first message, so that user and assistant still take turns
  if messages[1].role == "user" then
    table.insert(messages[1].content, 1, { type = "text", text = note(list) })
  else
    table.insert(messages, 1, { role = "user", content = { { type = "text", text = note(list) } } })
  end
  return messages
end

local function ago(seconds)
  local d = os.time() - seconds
  if d < 3600 then
    return math.max(d // 60, 1) .. " min ago"
  elseif d < 86400 then
    return d // 3600 .. " h ago"
  end
  return d // 86400 .. " days ago"
end

local function size(bytes)
  return bytes < 1024 ^ 2 and ("%d KB"):format(bytes // 1024) or ("%.1f MB"):format(bytes / 1024 ^ 2)
end

function M.resume(arg)
  local cwd = maki.uv.cwd() or ""
  local chats = M.list(cwd)
  if #chats == 0 then
    return maki.ui.flash("Claude Code has no chats for " .. cwd)
  end
  local pick
  if arg ~= "" then
    for _, c in ipairs(chats) do
      if c.id:sub(1, #arg) == arg then
        pick = c
        break
      end
    end
    if not pick then
      return maki.ui.flash("No chat of Claude Code here starts with " .. arg)
    end
  else
    local items = {}
    for _, c in ipairs(chats) do
      local title = title_of(c.path, c.size)
      items[#items + 1] = { label = title ~= "" and title or c.id, detail = ago(c.mtime) .. "  " .. size(c.size), chat = c }
    end
    local r = ListPicker.open(items, { title = " Chats of Claude Code in this folder " })
    if r.type ~= "choice" or not r.item then
      return
    end
    pick = r.item.chat
  end
  -- Opened before: that chat of nominal again. Unless nobody wrote in it and Claude Code's chat went on since
  local all = imports()
  local known = all[pick.path]
  local before -- the chat of nominal it was: it goes once the new one is in front
  if known and stored(known.session) then
    -- Claude Code went on with it since: it is read again, nothing of nominal's is lost, the file has it all
    if known.size == pick.size or known.touched and not known.direct then
      local ok, ferr = maki.session.focus(known.session)
      if ok then
        return
      end
      return maki.ui.flash("Could not open it: " .. tostring(ferr))
    end
    before = known.session
  end
  maki.ui.flash("Loading the chat of Claude Code …")
  local messages, err = M.messages(pick.path)
  if not messages then
    return maki.ui.flash(err)
  end
  local title = title_of(pick.path, pick.size)
  -- It goes on in Claude Code's chat, so on Claude: the one in use, else the one it was on. Without Claude it becomes a
  -- chat of nominal with the first answer
  local model = util.model()
  if not (model or ""):match("^claude%-sub/") then
    local was, first = claude_of(pick.path, pick.size), nil
    for _, spec in ipairs(maki.model.available() or {}) do
      if spec == was then
        first = spec
        break
      end
      first = first or spec:match("^claude%-sub/") and spec or nil
    end
    model = first or model
  end
  local id, nerr = maki.session.new({ messages = messages, title = title ~= "" and title or nil, model = model, focus = true })
  if not id then
    return maki.ui.flash("Could not open it: " .. tostring(nerr))
  end
  if before then
    forget(before)
  end
  util.write_json(hint(id), { session = pick.id })
  on[id] = model
  all = imports()
  all[pick.path] = { session = id, size = pick.size, direct = true }
  util.write_json(IMPORTS, all)
  maki.ui.flash(("Went on with the chat of Claude Code: %d messages"):format(#messages))
end

-- A chat that was only opened and left without a word of the user's is no chat of nominal: it goes again
maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    if (ev.data.text or "") == "" then
      return
    end
    local all = imports()
    for path, known in pairs(all) do
      if known.session == ev.data.session_id and not known.touched then
        known.touched = true
        all[path] = known
        util.write_json(IMPORTS, all)
      end
    end
  end,
})
local function sweep(left)
  local all, live = imports(), {}
  for _, s in ipairs(maki.session.live() or {}) do
    live[s.id] = s.id ~= left
  end
  local changed = false
  for path, known in pairs(all) do
    if not known.touched and not live[known.session] then
      forget(known.session)
      all[path], changed = nil, true
    end
  end
  if changed then
    util.write_json(IMPORTS, all)
  end
end
-- A chat that goes on in Claude Code's is no chat of nominal: it stays out of /resume until it is migrated
local function adopted(session)
  for path, known in pairs(imports()) do
    if known.session == session and not known.migrated then
      return path, known
    end
  end
end
maki.api.set_slot("sessions.shown", function(prev, s)
  return not adopted(s.id) and prev(s)
end)

-- Another model than Claude in such a chat: what it says is nominal's only, so the chat becomes one of nominal. Asked
-- first; Claude Code's chat is named so that it says where it went on.
local MIGRATED = " » Nominal migrated"
local function migrate(session)
  local all = imports()
  for path, known in pairs(all) do
    if known.session == session then
      local name = title_of(path, (maki.fs.metadata(path) or {}).size or 0)
      name = (name:gsub(MIGRATED:gsub("%p", "%%%0") .. "$", ""))
      local id = path:match("([^/\\]+)%.jsonl$")
      maki.fs.append(path, maki.json.encode({ type = "custom-title", customTitle = name .. MIGRATED, sessionId = id }) .. "\n")
      known.migrated, known.direct, known.touched = true, false, true
      known.size = (maki.fs.metadata(path) or {}).size or known.size
      maki.fs.rm(hint(session))
    end
  end
  util.write_json(IMPORTS, all)
end
-- What Claude said in nominal is in the file now: it is no news of Claude Code's
local began = {} -- session -> how big its file of Claude Code was when the turn began
local function file_of(session)
  for path, known in pairs(imports()) do
    if known.session == session and known.direct then
      return path
    end
  end
end
maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    local path = file_of(ev.data.session_id)
    local meta = path and maki.fs.metadata(path)
    began[ev.data.session_id] = meta and meta.size or nil
  end,
})
maki.api.create_autocmd("TurnEnd", {
  callback = function(ev)
    local session = ev.data.session_id
    local start = began[session]
    began[session] = nil
    maki.async.spawn(function()
      maki.async.sleep(2000) -- claude writes its last lines after the answer
      local all = imports()
      for path, known in pairs(all) do
        local meta = known.session == session and known.direct and maki.fs.metadata(path)
        if meta then
          -- Another model answered: that is in nominal only, so it is a chat of nominal now
          known.size = math.max(meta.size, known.size or 0)
          util.write_json(IMPORTS, all)
          if meta.size <= (start or known.size) and not known.migrated then
            migrate(session)
          end
        end
      end
    end)
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    local reason = ev.data.reason
    if reason == "load" or reason == "delete" or reason == "reset" then
      local left = ev.data.session_id
      maki.async.spawn(function()
        maki.async.sleep(500) -- once another chat is in front
        sweep(left)
      end)
    end
  end,
})
maki.async.spawn(function()
  maki.async.sleep(2000) -- those left at the last end
  sweep()
end)

local asking = false
maki.api.create_autocmd("SessionFocusChanged", {
  callback = function(ev)
    local session = ev.data.session_id
    if session then
      on[session] = util.model(session)
    end
  end,
})
maki.api.create_autocmd("ModelChanged", {
  callback = function(ev)
    local session, spec = ev.data.session_id, ev.data.model and ev.data.model.spec
    if not session or not spec then
      return
    end
    local before = on[session]
    on[session] = spec
    if asking or not before or not before:match("^claude%-sub/") or spec:match("^claude%-sub/") or not adopted(session) then
      return
    end
    asking = true
    maki.async.run(function()
      local r = ListPicker.open({
        { label = "Stay on Claude", detail = "the chat goes on in Claude Code's", stay = true },
        { label = "Switch and make it a chat of nominal", detail = "Claude Code's chat stays as it is now" },
      }, { title = " " .. info.name(spec) .. " can't go on in Claude Code's chat " })
      asking = false
      if r and r.item and not r.item.stay then
        migrate(session)
        return maki.ui.flash("A chat of nominal now; in Claude Code it is named …" .. MIGRATED)
      end
      if maki.session.current() == session then
        maki.model.set({ spec = before, thinking = require("nominal.think").with(before) })
      end
    end)
  end,
})

maki.api.register_command({
  name = "/resume-claude",
  description = "Go on with a chat of Claude Code from this folder, on the model chosen now (/resume-claude [id])",
  nargs = "*",
  handler = function(opts)
    M.resume(util.trim(opts.args or ""))
  end,
})

return M
