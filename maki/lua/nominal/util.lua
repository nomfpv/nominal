local M = {}

function M.env(name)
  local v = maki.uv.os_getenv(name)
  return v ~= "" and v or nil
end

-- One line, cut to a length in characters
function M.short(text, max)
  text = tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  local cut = utf8.offset(text, max + 1)
  return cut and cut <= #text and text:sub(1, utf8.offset(text, max) - 1) .. "…" or text
end

function M.trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- A path as the user or the model writes it: "~/x", @x, "x", relative to the session's folder
function M.path(text)
  local p = M.trim(text):gsub("^@", ""):gsub("^([\"'])(.*)%1$", "%2")
  if M.env("OS") == "Windows_NT" then -- the model writes paths like Git Bash does
    p = p:gsub("^/(%a)/", "%1:/"):gsub("^/tmp/", function()
      return (M.env("TEMP") or "/tmp"):gsub("\\", "/") .. "/"
    end)
  end
  return maki.fs.abspath(maki.fs.normalize(p))
end

-- A path for the eye: without the folder the session is in, and with / on every system
function M.inside(path)
  local cwd = (maki.uv.cwd() or ""):gsub("\\", "/") .. "/"
  path = tostring(path):gsub("\\", "/")
  return path:sub(1, #cwd):lower() == cwd:lower() and path:sub(#cwd + 1) or path
end

function M.read_json(file)
  local text = maki.fs.read(file)
  local ok, v = pcall(maki.json.decode, text or "")
  return ok and type(v) == "table" and v or nil
end

function M.write_json(file, value)
  maki.fs.mkdir(maki.fs.dirname(file), { parents = true })
  local ok, err = maki.fs.atomic_write(file, maki.json.encode(value))
  if not ok then
    maki.log.warn("could not write " .. file .. ": " .. tostring(err))
  end
end

-- The nominal program, for what a plugin can't do itself
function M.helper(...)
  local bin = M.env("NOMINAL_BIN")
  if not bin then
    return nil, "this needs nominal: start it with the command nominal"
  end
  local id, err = maki.fn.jobstart({ bin, ... })
  if not id then
    return nil, err
  end
  local r, werr = maki.fn.jobwait(id, 30000)
  if not r then
    return nil, werr
  end
  if r.exit_code ~= 0 then
    return nil, (M.trim(r.stderr):gsub("^nominal: ", ""))
  end
  return r.stdout
end

-- How long something took: 0.4s, 12s, 3m 07s, 1h 02m
function M.time(seconds)
  if seconds < 9.95 and seconds % 1 ~= 0 then -- a running one counts whole seconds
    return ("%.1fs"):format(seconds)
  end
  seconds = math.floor(seconds + 0.5)
  if seconds < 60 then
    return seconds .. "s"
  elseif seconds < 3600 then
    return ("%dm %02ds"):format(seconds // 60, seconds % 60)
  end
  return ("%dh %02dm"):format(seconds // 3600, seconds % 3600 // 60)
end

-- How long ago, roughly
function M.age(seconds)
  seconds = math.floor(seconds)
  if seconds < 60 then
    return seconds .. "s"
  elseif seconds < 3600 then
    return math.floor(seconds / 60) .. "m"
  end
  return math.floor(seconds / 3600) .. "h"
end

-- "working", "needs_input" or "idle"
function M.status(session)
  for _, s in ipairs(maki.session.live() or {}) do
    if s.id == session or (not session and s.focused) then
      return s.status
    end
  end
end

-- maki only tells the model of the session in front, so the others are remembered
local models = {}
function M.is_claude(session)
  local front = maki.session.current()
  if not session or session == front then
    local model = maki.model.get()
    local spec = model and model.spec or M.env("NOMINAL_MODEL") or ""
    models[session or ""] = spec:find("^anthropic/") ~= nil or spec:find("^claude%-sub/") ~= nil
  end
  return models[session or ""] or false
end

return M
