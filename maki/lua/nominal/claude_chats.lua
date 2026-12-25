-- /resume-claude: go on with a chat of Claude Code from this folder. Claude Code keeps them in ~/.claude/projects/<folder>/<id>.jsonl;
-- the one that is picked becomes a chat of nominal with all its messages, on the model that is chosen now.
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")

local M = {}
local TAIL = 256 * 1024 -- the title and the last prompt are written again and again, so the end of the file has them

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
  local title, prompt
  for line in text:gmatch("[^\n]+") do
    if line:find('"custom-title"', 1, true) or line:find('"ai-title"', 1, true) or line:find('"last-prompt"', 1, true) then
      local e = decode(line)
      if e then
        title = e.customTitle or e.aiTitle or title
        prompt = e.lastPrompt or prompt
      end
    end
  end
  return util.short(title or prompt or "", 70)
end

function M.list(cwd)
  local dir = M.folder(cwd)
  local out = {}
  for _, e in ipairs(maki.fs.metadata(dir) and maki.fs.dir(dir) or {}) do
    if e[2] == "file" and e[1]:find("%.jsonl$") then
      local path = maki.fs.joinpath(dir, e[1])
      local meta = maki.fs.metadata(path)
      if meta and meta.size > 0 then
        out[#out + 1] = { path = path, id = e[1]:gsub("%.jsonl$", ""), mtime = meta.mtime or 0, size = meta.size }
      end
    end
  end
  table.sort(out, function(a, b)
    return a.mtime > b.mtime
  end)
  return out
end

local function blocks(content)
  if type(content) == "string" then
    return content ~= "" and { { type = "text", text = content } } or {}
  end
  local out = {}
  for _, b in ipairs(type(content) == "table" and content or {}) do
    if b.type == "text" and type(b.text) == "string" and b.text ~= "" then
      out[#out + 1] = { type = "text", text = b.text }
    elseif b.type == "tool_use" then
      out[#out + 1] = { type = "tool_use", id = b.id, name = b.name, input = type(b.input) == "table" and next(b.input) and b.input or maki.json.decode("{}") }
    elseif b.type == "tool_result" then
      -- The result as text; pictures in it are left out
      local text = b.content
      if type(text) == "table" then
        local parts = {}
        for _, p in ipairs(text) do
          if p.type == "text" then
            parts[#parts + 1] = p.text
          elseif p.type == "image" then
            parts[#parts + 1] = "[a picture]"
          end
        end
        text = table.concat(parts, "\n")
      end
      out[#out + 1] = { type = "tool_result", tool_use_id = b.tool_use_id, content = tostring(text or ""), is_error = b.is_error == true or nil }
    elseif b.type == "image" and type(b.source) == "table" and b.source.type == "base64" then
      out[#out + 1] = { type = "image", source = b.source }
    end
    -- thinking is bound to Claude's own system prompt and goes
  end
  return out
end

-- The messages of the chat as it was last: from its newest message back along parentUuid. Branches that were left
-- (a rewind) and side chats of subagents stay out. A summary after a compaction starts it.
function M.messages(path)
  local text = maki.fs.read(path)
  if not text then
    return nil, "can't read " .. path
  end
  local by, last = {}, nil
  for line in text:gmatch("[^\n]+") do
    if line:find('"type":%s*"user"') or line:find('"type":%s*"assistant"') or line:find('"compact_boundary"', 1, true) then
      local e = decode(line)
      if e and e.uuid and not e.isSidechain and (e.type == "user" or e.type == "assistant" or e.subtype == "compact_boundary") then
        by[e.uuid] = e
        if e.type ~= "system" then
          last = e
        end
      end
    end
  end
  local chain, e, guard = {}, last, 0
  while e and guard < 200000 do
    chain[#chain + 1] = e
    e, guard = e.parentUuid and by[e.parentUuid], guard + 1
  end
  local messages = {}
  for i = #chain, 1, -1 do
    local x = chain[i]
    local m = type(x.message) == "table" and x.message
    if m and not x.isMeta and not x.isApiErrorMessage then
      local role = x.type == "assistant" and "assistant" or "user"
      local content = blocks(m.content)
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
  maki.ui.flash("Loading the chat of Claude Code …")
  local messages, err = M.messages(pick.path)
  if not messages then
    return maki.ui.flash(err)
  end
  local title = title_of(pick.path, pick.size)
  local id, nerr = maki.session.new({ messages = messages, title = title ~= "" and title or nil, focus = true })
  if not id then
    return maki.ui.flash("Could not open it: " .. tostring(nerr))
  end
  maki.ui.flash(("Went on with the chat of Claude Code: %d messages"):format(#messages))
end

maki.api.register_command({
  name = "/resume-claude",
  description = "Go on with a chat of Claude Code from this folder, on the model chosen now (/resume-claude [id])",
  nargs = "*",
  handler = function(opts)
    M.resume(util.trim(opts.args or ""))
  end,
})

return M
