-- /voice and Alt+M: dictation. Press, speak, press again, and the words are in the input, not sent. maki does the
-- recording and the recognition itself (maki.voice), all on this computer; nothing runs while you don't dictate.
local util = require("nominal.util")
local ListPicker = require("maki.list_picker")

local M = {}
if not (maki.voice and maki.voice.start) then
  function M.enter()
    return false
  end
  return M
end

local LEVELS = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
local busy -- "recording" (also while it is written down) or "download"
local session -- the chat that was in front when the recording started
local send -- set by Enter: how to send the input once the words are there
local shown
local round = 0 -- which watch is the current one
maki.voice.cancel() -- after /reload nothing may go on unseen

local function dir()
  return maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "voice", "parakeet-tdt-0.6b-v3-int8")
end

local function show(text)
  if shown ~= text then
    shown = text
    maki.ui.status_segment(text and { id = "voice", text = text, style = "status_dim" } or { id = "voice", remove = true })
  end
end

local function over()
  if busy == "recording" then
    maki.keymap.del("i", "<Esc>")
  end
  busy, send = nil, nil
  show(nil)
end

function M.cancel()
  if busy then
    local download = busy == "download"
    maki.voice.cancel()
    over()
    maki.ui.flash(download and "Download stopped. What is there is kept for the next time." or "Recording thrown away")
  end
end

-- The words go in at the cursor. Returns the chat they went into.
local function insert(text)
  for _ = 1, 50 do
    local st = maki.ui.input()
    if st then
      local before, after = st.text:sub(1, st.cursor), st.text:sub(st.cursor + 1)
      local add = (before == "" or before:find("%s$")) and text or " " .. text
      if after ~= "" and not after:find("^%s") then
        add = add .. " "
      end
      if maki.ui.input_edit({
        start = st.cursor,
        stop = st.cursor,
        text = add,
        cursor = st.cursor + #add,
        version = st.version,
        session_id = st.session_id,
      }) then
        return st.session_id
      end
    end
    maki.async.sleep(100)
  end
  maki.ui.flash("The input could not take the dictated text")
end

-- Shows how it goes until it is over. Runs only while something is going on, in a task of its own.
local function follow()
  round = round + 1
  local mine = round
  while busy and round == mine do
    local s = maki.voice.poll()
    if s.state == "recording" then
      local level = LEVELS[math.min(s.level * #LEVELS // 100 + 1, #LEVELS)]
      show(("● %d:%02d %s"):format(s.seconds // 60, s.seconds % 60, level))
    elseif s.state == "writing" then
      show("writing …")
    elseif s.state == "downloading" then
      show(util.keys(("voice model %d%% · Alt+M stops"):format(s.total > 0 and s.done * 100 // s.total or 0)))
    else
      local submit, from = send, session
      over()
      if s.state == "failed" then
        maki.ui.flash(s.error)
      elseif s.state == "downloaded" then
        maki.ui.flash(util.keys("Ready to dictate: press Alt+M"))
      elseif s.state == "done" then
        local to = s.text ~= "" and insert(s.text)
        if to and submit and to == from then
          submit()
        end
        if s.note or s.text == "" then
          maki.ui.flash(s.note or "Nothing heard")
        end
      end
      return
    end
    maki.async.sleep(100)
  end
end

local function watch()
  maki.async.spawn(follow)
end

local function download(bytes)
  local yes = ("Download %d MB from huggingface.co"):format(math.floor(bytes / 1e6 + 0.5))
  local r = ListPicker.open({
    { label = "Not now" },
    { label = yes, detail = "Parakeet TDT 0.6b v3 (NVIDIA, CC-BY-4.0), runs on this computer" },
  }, { title = " Dictation needs a speech model, once " })
  if r.type ~= "choice" or not r.item or r.item.label ~= yes or busy then
    return
  end
  local ok, err = maki.voice.download(dir())
  if not ok then
    return maki.ui.flash(err)
  end
  busy = "download"
  watch()
end

function M.toggle()
  if busy == "recording" then
    return maki.voice.stop()
  elseif busy then
    return M.cancel()
  end
  -- The microphone would be the one of the computer at the other end. MAKI_VOICE_WAV: a test's file instead of one
  if (util.env("SSH_CONNECTION") or util.env("SSH_TTY")) and not util.env("MAKI_VOICE_WAV") then
    return maki.ui.flash("No dictation over SSH: the microphone is at the other computer")
  end
  local bytes = maki.voice.missing(dir())
  if bytes > 0 then
    return download(bytes)
  end
  local st = maki.ui.input()
  local ok, err = maki.voice.start(dir())
  if not ok then
    return maki.ui.flash(err)
  end
  busy, session = "recording", st and st.session_id
  maki.keymap.set("i", "<Esc>", M.cancel, { desc = "Throw the recording away" })
  watch()
end

-- Enter while recording: finish, then send once. Returns false when nothing is being recorded.
function M.enter(submit)
  if busy ~= "recording" then
    return false
  end
  send = submit
  maki.voice.stop()
  return true
end

maki.api.register_command({
  name = "/voice",
  description = util.keys("Dictate into the input (Alt+M): again to finish, /voice off throws it away"),
  nargs = "*",
  handler = function(opts)
    if util.trim(opts.args) == "off" then
      return M.cancel()
    end
    M.toggle()
  end,
})
maki.keymap.set("i", "<M-m>", function()
  maki.async.spawn(M.toggle) -- keys wait for their handler
end, { desc = "Dictate: press, speak, press again" })

return M
