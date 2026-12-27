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

-- "2026-12-14T09:00:00Z" as seconds since the epoch, nil for anything else
function M.utc_time(text)
  local y, mo, d, h, mi, s = tostring(text or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
  if not y then
    return nil
  end
  local t = { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(s), isdst = false }
  -- os.time reads the fields as local time, so the offset to UTC comes from the epoch itself
  return os.time(t) + os.difftime(os.time(os.date("*t", 0)), os.time(os.date("!*t", 0)))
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

-- ---- Keys on macOS
-- Its Option key is Alt, but most terminals let it type a character: Option+W is "∑". So a shortcut there is bound to both.
-- Only characters that no Latin keyboard has as a key of its own, so nothing people type is lost. Two letters can't stay:
-- L is "@" on German keyboards, and Option+Left arrives as Alt+B.
M.MAC = maki.fn.executable("sw_vers") == 1
local TYPES = { d = "∂", g = "©", r = "®", t = "†", v = "√", w = "∑", x = "≈" }
local MOVED = { b = "d", l = "x" }

-- A text with shortcuts as this computer has them: "Alt+W" is "⌥W" on a Mac
function M.keys(text)
  if not M.MAC then
    return text
  end
  if text == "F1" then
    return "fn F1" -- alone it changes the brightness
  end
  text = text:gsub("Alt%+S", "Ctrl+X Ctrl+S"):gsub("Alt%+(%u)", function(c)
    return "⌥" .. (MOVED[c:lower()] or c):upper()
  end)
  return (text:gsub("Ctrl%+", "⌃"))
end

-- Binds Alt and a letter
function M.alt(letter, run, desc)
  letter = M.MAC and MOVED[letter] or letter
  maki.keymap.set({ "n", "i" }, "<M-" .. letter .. ">", run, { desc = desc })
  if M.MAC then
    maki.keymap.set({ "n", "i" }, TYPES[letter], run, { desc = desc })
  end
end

-- "working", "needs_input" or "idle"
function M.status(session)
  for _, s in ipairs(maki.session.live() or {}) do
    if s.id == session or (not session and s.focused) then
      return s.status
    end
  end
end

-- What /model offers ("provider/*") and the first choice of it, from init.lua. defaults: the provider of a pattern -> its default model
M.offered = { allowed = {}, default = nil, defaults = {} }

-- The model maki starts with: the one from -m, else the one chosen last if it is offered, else the first choice
function M.start_model()
  local asked = M.env("NOMINAL_MODEL")
  if asked then
    return asked
  end
  local dir = maki.env.state_dir()
  local saved = M.trim(dir and maki.fs.read(maki.fs.joinpath(dir, "model")))
  for _, pattern in ipairs(M.offered.allowed) do
    local provider = pattern:sub(1, -2)
    if saved:sub(1, #provider) == provider then
      return saved
    end
  end
  return M.offered.default or ""
end

-- The model of a chat as "provider/id". A run without a screen has no chat open yet when this is asked.
function M.model(session)
  local chat = maki.session.read(session and { session = session } or nil)
  if chat and chat.status ~= "stored" and chat.model then
    return chat.model
  end
  return M.start_model()
end

return M
