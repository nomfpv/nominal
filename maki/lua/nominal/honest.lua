-- Against made-up answers. A model can always be wrong, so there are two parts: a short rule that asks for proof, and checks that
-- nominal does by itself after every answer. The checks read the disk, not the model: they cost no tokens and no time.
local util = require("nominal.util")
local meter = require("nominal.meter")
local M = {}

local EDITS = { write = true, edit = true, multiedit = true, edit_lines = true, insert_lines = true }
local RUNS = { bash = true, code_execution = true }
local PROSE = { md = true, txt = true, rst = true, adoc = true }
local MAX = 3

local unproved = {} -- session -> code was changed and nothing was run since
local notes = {} -- session -> lines about the last answer

function M.notes(session)
  return notes[session] or {}
end

maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = "- Facts before claims: read a file before you describe or change it, and look up an API, flag or version you are not sure of. "
    .. "Say that something works or passes only if you ran it and saw it; otherwise say it is untested. "
    .. "If you don't know or can't find something, say so. Never invent paths, names, output, numbers or sources.",
})

-- Files the text names in `code marks` that are not there. Only what is clearly a path: a folder and an ending.
function M.missing(text)
  local out, seen = {}, {}
  text = ("\n" .. text):gsub("```.-```", ""):gsub("\n▸ [^\n]*", "") -- examples, and the tools claude used
  for name in text:gmatch("`([^`\n]+)`") do
    local path = name:gsub(":%d[%d:%-]*$", "")
    local clear = path:find("[/\\]") and path:find("[%w_%-]%.%a%w?%w?%w?%w?$") and not path:find("[%s*?<>|{}$\"'()%[%]=,;]")
    if clear and not path:find("://") and not path:find("^%w+%.%w+/") and not path:find("^@") and not path:find("%.%.%.") and not seen[path] then
      seen[path] = true
      if not maki.fs.metadata(util.path(path)) then
        out[#out + 1] = path
      end
    end
  end
  return out
end

maki.api.create_autocmd("ToolDone", {
  callback = function(ev)
    local d = ev.data
    if RUNS[d.tool] then
      unproved[d.session_id] = nil
    elseif EDITS[d.tool] and not d.is_error then
      local path = type(d.input) == "table" and d.input.path or ""
      if not PROSE[(maki.fs.ext(path) or ""):lower()] then
        unproved[d.session_id] = true
      end
    end
  end,
})
maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    notes[ev.data.session_id] = nil
  end,
})

-- The same for what claude did inside: maki has no events for that
local function inside(session)
  local turn = meter.chat(session).last
  for _, s in ipairs(turn and turn.subscription and turn.steps or {}) do
    if s.name == "Bash" or s.name == "PowerShell" then
      unproved[session] = nil
    elseif (s.name == "Edit" or s.name == "Write" or s.name == "MultiEdit") and not s.failed and not PROSE[(maki.fs.ext(s.what) or ""):lower()] then
      unproved[session] = true
    end
  end
end

-- Called by the side column at the end of a turn, so that it draws the result
function M.check(session)
  local out = {}
  inside(session)
  local last = (maki.session.messages({ session = session, last = 1 }) or {})[1]
  if last and last.role == "assistant" then
    local text = {}
    for _, part in ipairs(last.content or {}) do
      text[#text + 1] = part.type == "text" and part.text or nil
    end
    for i, path in ipairs(M.missing(table.concat(text, "\n"))) do
      if i <= MAX then
        out[#out + 1] = "not on disk: " .. path
      end
    end
  end
  local turn = meter.chat(session).last
  if unproved[session] and not (turn and (turn.checked or ""):find("passed$")) then
    out[#out + 1] = "code changed, nothing run since"
    unproved[session] = nil -- said once
  end
  notes[session] = out
  return out
end

maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    unproved[ev.data.session_id], notes[ev.data.session_id] = nil, nil
  end,
})

return M
