-- /undo takes back what the model did to files, /diff shows what changed.
-- Every file is copied right before the model's edit tools touch it, grouped by the message that led to it. An undo is saved
-- the same way, so it can be undone too. Changes made by shell commands are not covered; git is there for those.
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")
local parse = require("nominal.diff").parse

local MAX_SIZE = 20 * 1024 * 1024
local KEEP = 100 -- messages with changes, per chat

local chats = {} -- session -> list of { text, time, files = { { path, copy = name|nil, missing = bool } } }
local last -- the main chat that got a message last: a subagent's changes belong to it

local function dir(session)
  return maki.fs.joinpath(maki.session.data_dir({ session = session }), "undo")
end
local function steps(session)
  if not chats[session] then
    chats[session] = util.read_json(maki.fs.joinpath(dir(session), "steps.json")) or {}
  end
  return chats[session]
end
local function begin(session, text)
  local list = steps(session)
  -- A message that changed nothing makes room for the next one
  if #list > 0 and #list[#list].files == 0 then
    table.remove(list)
  end
  if #list >= KEEP then
    for _, f in ipairs(table.remove(list, 1).files) do
      if f.copy then
        maki.fs.rm(maki.fs.joinpath(dir(session), f.copy))
      end
    end
  end
  list[#list + 1] = { text = util.short(text, 200), time = os.time(), files = {} }
end

-- Copies a file into the running step, unless the step has it already. Returns false if that was not possible.
local function keep(session, path)
  local list = steps(session)
  if #list == 0 then
    begin(session, "(start)")
  end
  local step = list[#list]
  for _, f in ipairs(step.files) do
    if f.path == path then
      return true
    end
  end
  local meta = maki.fs.metadata(path)
  local entry = { path = path }
  if not meta then
    entry.missing = true
  elseif not meta.is_file then
    return true -- a folder: the edit itself fails, there is nothing to keep
  elseif meta.size > MAX_SIZE then
    return false
  else
    local bytes = maki.fs.read_bytes(path)
    if not bytes then
      return false
    end
    entry.copy = ("%d-%06d"):format(os.time(), math.random(0, 999999))
    maki.fs.mkdir(dir(session), { parents = true })
    if not maki.fs.write(maki.fs.joinpath(dir(session), entry.copy), bytes) then
      return false
    end
  end
  step.files[#step.files + 1] = entry
  util.write_json(maki.fs.joinpath(dir(session), "steps.json"), list)
  return true
end

maki.api.set_slot("agent.user_message", function(prev, msg, ctx)
  if not ctx.task_id and ctx.session_id then
    last = ctx.session_id
    begin(last, msg.text)
  end
  return prev(msg, ctx)
end)
for _, tool in ipairs({ "write", "edit", "multiedit", "edit_lines", "insert_lines" }) do
  maki.api.set_slot("tool." .. tool .. ".input", function(prev, input, ctx)
    local session = chats[ctx.session_id] and ctx.session_id or last or ctx.session_id
    if type(input.path) == "string" and session then
      -- An edit is never held up by this
      local ok, done = pcall(function()
        return keep(session, maki.fs.abspath(input.path))
      end)
      if not (ok and done) then
        maki.log.warn("no undo for " .. input.path .. ": " .. tostring(done))
      end
    end
    return prev(input, ctx)
  end)
end
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    chats[ev.data.session_id] = nil
  end,
})

local function names(files)
  local out = {}
  for _, f in ipairs(files) do
    out[#out + 1] = maki.fs.basename(f.path)
  end
  return #out > 3 and ("%s and %d more"):format(table.concat(out, ", ", 1, 2), #out - 2) or table.concat(out, ", ")
end

-- The files as they were before step `from`: its own copy, or the first one of a later step
local function before(list, from)
  local files, seen = {}, {}
  for i = from, #list do
    for _, f in ipairs(list[i].files) do
      if not seen[f.path] then
        seen[f.path] = true
        files[#files + 1] = f
      end
    end
  end
  return files
end

local function undo()
  local session = maki.session.current()
  if util.status(session) ~= "idle" then
    return maki.ui.flash("The model is still working. Stop it first with Esc Esc.")
  end
  local list, items = steps(session), {}
  for i = #list, 1, -1 do
    if #list[i].files > 0 then
      items[#items + 1] = { label = list[i].text, detail = names(list[i].files) .. " · " .. util.age(os.time() - list[i].time), step = i }
    end
  end
  if #items == 0 then
    return maki.ui.flash("Nothing to undo: no files were changed in this chat.")
  end
  local r = ListPicker.open(items, { title = " Files back to before which message? " })
  if r.type ~= "choice" or not r.item then
    return
  end
  local files = before(list, r.item.step)
  -- Read the old contents first: with many steps, the new one below may drop the oldest copies
  local old = {}
  for _, f in ipairs(files) do
    old[f] = f.copy and maki.fs.read_bytes(maki.fs.joinpath(dir(session), f.copy))
  end
  begin(session, "Undo: " .. r.item.label)
  local done, failed = {}, {}
  for _, f in ipairs(files) do
    -- First the copy of what is there now, and without one the file is left alone
    local ok = keep(session, f.path)
    if ok and f.missing then
      ok = not maki.fs.metadata(f.path) or maki.fs.rm(f.path)
    elseif ok then
      ok = old[f] and maki.fs.write(f.path, old[f])
    end
    table.insert(ok and done or failed, f.path)
  end
  if #done > 0 then
    maki.session.notify(
      "The user took back changes. These files are as they were earlier, read them again before you edit them:\n" .. table.concat(done, "\n"),
      { session = session, display = ("↶ %d file%s restored"):format(#done, #done == 1 and "" or "s") }
    )
  end
  if #done > 0 then
    require("nominal.stage").tell(session, "undo", ("%d file%s as before: "):format(#done, #done == 1 and " is" or "s are") .. names(files))
  end
  maki.ui.flash(
    #failed > 0 and "Could not restore: " .. table.concat(failed, ", ") or ("%d restored. /undo again brings the changes back."):format(#done)
  )
end

-- The exit code and the whole output: jobwait alone only keeps the last lines
local function run(cmd)
  local out = {}
  local id = maki.fn.jobstart(cmd, {
    on_stdout = function(_, line)
      out[#out + 1] = line
    end,
  })
  local r = id and maki.fn.jobwait(id, 20000)
  return r and r.exit_code, table.concat(out, "\n")
end

local function git_diffs(session)
  local out = {}
  local git = { "git", "-c", "core.quotepath=off", "--no-pager" }
  local function with(...)
    local cmd = table.clone(git)
    for _, a in ipairs({ ... }) do
      cmd[#cmd + 1] = a
    end
    return run(cmd)
  end
  if with("rev-parse", "--verify", "HEAD") == 0 then
    local _, text = with("diff", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", "--relative", "HEAD")
    out = parse(text)
    -- Files git doesn't know yet are compared with nothing. Many of them are rarely meant to be read.
    local _, new = with("ls-files", "--others", "--exclude-standard")
    local n = 0
    for path in new:gmatch("[^\n]+") do
      n += 1
      if n <= 30 then
        local empty = maki.fs.joinpath(dir(session), "empty")
        maki.fs.mkdir(dir(session), { parents = true })
        maki.fs.write(empty, "")
        local _, all = with("diff", "--no-ext-diff", "--no-index", "--", empty, path)
        local f = parse(all)[1]
        if f then
          f.path, f.new = path, true
          out[#out + 1] = f
        end
      end
    end
  else
    -- No git here: compare with the copies
    local empty = maki.fs.joinpath(dir(session), "empty")
    local files = before(steps(session), 1)
    -- Tools run at the same time, so the order they came in means nothing
    table.sort(files, function(a, b)
      return a.path < b.path
    end)
    for _, f in ipairs(files) do
      maki.fs.write(empty, "")
      local old = f.copy and maki.fs.joinpath(dir(session), f.copy) or empty
      local _, text = with("diff", "--no-index", "--", old, maki.fs.metadata(f.path) and f.path or empty)
      local one = parse(text)[1]
      if one then
        one.path, one.new, one.gone = f.path, f.missing, not maki.fs.metadata(f.path)
        out[#out + 1] = one
      end
    end
  end
  return out
end

local function diff(at)
  local files = git_diffs(maki.session.current())
  if #files == 0 then
    return maki.ui.flash("No changes.")
  end
  require("nominal.diff").show(files, at)
end

maki.api.register_command({ name = "/undo", description = "Take back what the model did to files, message by message", handler = undo })
maki.api.register_command({ name = "/diff", description = "Show what changed in the files", handler = function()
  diff()
end })

local M = {}

-- Files that claude or agy changed inside, as the bridge reports them: { path, copy = file with the old contents, missing }
function M.adopt(session, files)
  local list = steps(session)
  if #list == 0 then
    begin(session, "(start)")
  end
  local step, new = list[#list], false
  for _, f in ipairs(files) do
    local path, known = maki.fs.abspath(f.path), false
    for _, k in ipairs(step.files) do
      known = known or k.path == path
    end
    if not known then
      local entry = { path = path, missing = f.missing }
      local bytes = f.copy and maki.fs.read_bytes(f.copy)
      if bytes then
        entry.copy = ("%d-%06d"):format(os.time(), math.random(0, 999999))
        maki.fs.mkdir(dir(session), { parents = true })
        maki.fs.write(maki.fs.joinpath(dir(session), entry.copy), bytes)
        maki.fs.rm(f.copy)
      end
      step.files[#step.files + 1] = entry
      new = true
    end
  end
  if new then
    util.write_json(maki.fs.joinpath(dir(session), "steps.json"), list)
  end
  return new
end
-- All changes, beginning with those of one file
M.diff = diff

-- Lines added and taken out since the last message, or since the first one: path -> { plus, minus }
function M.count(session, whole)
  local list, out = steps(session), {}
  local from = whole and 1 or #list
  local empty = maki.fs.joinpath(dir(session), "empty")
  for i, f in ipairs(#list > 0 and before(list, from) or {}) do
    if i > 40 then
      break
    end
    maki.fs.write(empty, "")
    local old = f.copy and maki.fs.joinpath(dir(session), f.copy) or empty
    -- Without a count: a picture, and a file that was never there or is as it was
    local _, text = run({ "git", "--no-pager", "diff", "--no-index", "--numstat", "--", old, maki.fs.metadata(f.path) and f.path or empty })
    local plus, minus = text:match("^(%d+)%s+(%d+)")
    out[f.path] = plus and { tonumber(plus), tonumber(minus) } or nil
  end
  return out
end
-- The files the model changed in a chat, the newest first
function M.files(session)
  local out, seen = {}, {}
  local list = steps(session)
  for i = #list, 1, -1 do
    for n = #list[i].files, 1, -1 do
      local f = list[i].files[n]
      if not seen[f.path] then
        seen[f.path] = true
        out[#out + 1] = f.path
      end
    end
  end
  return out
end
return M
