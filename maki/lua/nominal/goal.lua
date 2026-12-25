-- /goal keeps the agent working on one goal until it calls goal_done.
-- First the model clears up with the user what exactly is wanted, then writes the goal itself with goal_set. After every run
-- that ends without goal_done it is sent on with a reminder. Provider errors (budget, network) are retried with a growing
-- pause. Esc Esc pauses the goal; /goal r or /go picks it up again. After a restart it starts paused.
local util = require("nominal.util")
local M = {}

-- claude and agy, behind the subscriptions, have none of maki's tools: there the model writes in its answer what the tools do.

-- session -> { text, request, status = "draft"|"active"|"paused"|"done", rounds, started, summary }
local goals = {}
-- session -> { errors, timer, interrupted, reason }: not saved
local runs = {}

local function run(session)
  runs[session] = runs[session] or { errors = 0 }
  return runs[session]
end
local function file(session)
  local dir = maki.session.data_dir({ session = session })
  return dir and maki.fs.joinpath(dir, "goal.json")
end
local function get(session)
  if goals[session] == nil then
    local f = file(session)
    local g = f and util.read_json(f)
    if g and g.status == "active" then
      g.status = "paused"
    end
    goals[session] = g or false
  end
  return goals[session] or nil
end
local function save(session)
  local f = file(session)
  if f and goals[session] then
    util.write_json(f, goals[session])
  end
end
local function stop_timer(session)
  local r = run(session)
  if r.timer then
    r.timer:stop()
    r.timer = nil
  end
end

local function status(session, extra)
  local g = goals[session]
  if not g or g.status == "done" then
    return maki.ui.status_segment({ id = "goal", session = session, remove = true })
  end
  local text = g.status == "draft" and "◎ clarifying goal"
    or g.status == "active" and "◎ goal · round " .. g.rounds
    or "◎ goal paused · /goal r"
  maki.ui.status_segment({
    id = "goal",
    session = session,
    text = text .. (extra or ""),
    style = g.status == "active" and "tool_success" or "status_notice",
  })
end

local function by_text(session)
  local s = maki.session.read({ session = session })
  local spec = s and s.model or ""
  return spec:find("^claude%-sub/") ~= nil or spec:find("^antigravity/") ~= nil
end

-- For the strip above the input
function M.state(session)
  local g = goals[session]
  if not g or g.status == "done" then
    return
  end
  local r, info = run(session), "round " .. g.rounds
  if g.status == "draft" then
    return { state = "goal", text = "getting clear first: " .. g.request, hint = { "/goal s", "end" } }
  elseif g.status == "paused" then
    return { state = "paused", text = g.request, info = info, hint = { "/goal r", "go on" } }
  end
  if r.timer and r.again then
    info = "error, again in " .. util.time(math.max(r.again - os.time(), 0))
  end
  return { state = "goal", text = g.request, info = info, hint = { "/goal p", "pause" } }
end

local RULES = "Work on your own, without check-in questions. If something fails, find another way that still meets every requirement. "
  .. "The goal is binding as written: never replace it, or part of it, with an alternative, a workaround, a mock or a reduced version, "
  .. "even if that seems easier or just as good. If you become certain that a requirement cannot be met as written, first finish "
  .. "everything that doesn't depend on it, then ask the user with the question tool and record the answer with goal_set. "
  .. "Call goal_done only when every requirement is met AND verified (tests, build, the actual result)."

local function rules(session)
  if not by_text(session) then
    return RULES
  end
  return (RULES:gsub("ask the user with the question tool and record the answer with goal_set", function()
    return "ask the user in your answer and end it with the line GOAL WAITS"
  end):gsub("Call goal_done only when", function()
    return "End your answer with a line that starts with GOAL DONE: and a short summary, but only when"
  end))
end

local function reminder(g, session)
  return ("[/goal, round %d] You are working towards this goal until it is completely done:\n\n%s\n\n"):format(g.rounds, g.text)
    .. (g.request ~= g.text and ("The user's original request:\n%s\n\n"):format(g.request) or "")
    .. "It is not finished yet. Continue right away with the next useful step. "
    .. rules(session)
end

local function draft(request, session)
  if by_text(session) then
    return "[/goal] The user wants to give you a long-running goal:\n\n"
      .. request
      .. "\n\nDon't start working on it yet. First make sure you know exactly what they want:\n"
      .. "1. Take a quick read-only look at whatever is needed to ask good questions.\n"
      .. "2. Ask the user in your answer, in the language they wrote in, and end the answer there. Find out what the finished "
      .. "result should look like, which approach is required, which alternatives are not acceptable, and how to tell that it is "
      .. "done. Ask only what the request and the project don't already answer.\n"
      .. "3. When it is clear, end your answer with the full goal in English, with its requirements, what is not acceptable and "
      .. "when it is done, between a line ```goal and a line ```. That starts the autonomous work."
  end
  return "[/goal] The user wants to give you a long-running goal:\n\n"
    .. request
    .. "\n\nDon't start working on it yet. First make sure you know exactly what they want:\n"
    .. "1. Take a quick read-only look at whatever is needed to ask good questions.\n"
    .. "2. Ask the user with the question tool, in the language they wrote in. Find out what the finished result should look like, "
    .. "which approach or technology is required, which alternatives are not acceptable, and how to tell that it is done. "
    .. "Ask only what the request and the project don't already answer, but always ask at least once, "
    .. "and ask again if an answer leaves something important open.\n"
    .. "3. Then call goal_set with the full goal. Write every field in English, whatever language the user speaks "
    .. "(only quote literal text, names and paths as they are). That starts the autonomous work."
end

local function kick(session)
  local g = goals[session]
  if not g or g.status ~= "active" then
    return
  end
  g.rounds += 1
  save(session)
  status(session)
  maki.session.notify(reminder(g, session), { session = session, wake = true, display = "◎ goal, round " .. g.rounds })
end

local function finish(session, summary)
  local g = goals[session]
  g.status, g.summary = "done", summary
  save(session)
  stop_timer(session)
  status(session)
end

-- What the model wrote in place of the tools. Returns true if there is nothing more to do now.
local function read_answer(session, g)
  local last = (maki.session.messages({ session = session, last = 1 }) or {})[1]
  local text = "\n"
  for _, part in ipairs(last and last.role == "assistant" and last.content or {}) do
    text ..= part.type == "text" and part.text or ""
  end
  if g.status == "draft" then
    local goal = text:match("\n```goal%s*\n(.-)\n%s*```")
    if goal and util.trim(goal) ~= "" then
      g.text, g.status, g.started = util.trim(goal), "active", os.time()
    end
    return not goal
  end
  text = text:gsub("```.-```", "") -- what a program printed is not the model's word
  local summary = text:match("\n[%*%s]*GOAL DONE:%s*([^\n]*)")
  if summary then
    finish(session, summary)
    maki.ui.flash(("Goal finished after %d rounds and %s"):format(g.rounds, util.time(os.time() - g.started)))
  end
  return summary ~= nil or text:find("\n[%*%s]*GOAL WAITS") ~= nil
end

local function settled(session)
  local g, r = goals[session], run(session)
  local reason = r.reason
  r.reason = nil
  if reason then
    r.turn = false
  end
  if g and (g.status == "draft" or g.status == "active") and reason == "finished" and by_text(session) and read_answer(session, g) then
    return
  end
  if not g or g.status ~= "active" or not reason then
    return
  end
  if reason == "cancelled" or reason == "dropped" then
    -- The user takes over
    g.status = "paused"
    r.interrupted = true
    save(session)
    status(session)
    return maki.ui.flash("Goal paused. Continue with /go or /goal r, end it with /goal s")
  end
  if reason ~= "error" then
    r.errors = 0
    return kick(session)
  end
  -- NOMINAL_TEST_RETRY: the tests can't wait half a minute
  local wait = tonumber(util.env("NOMINAL_TEST_RETRY")) or math.min(15 * 60, 30 * 2 ^ r.errors)
  r.errors += 1
  status(session, " · error, retry in " .. util.age(wait))
  stop_timer(session)
  r.again = os.time() + math.ceil(wait)
  r.timer = maki.defer_fn(function()
    r.timer = nil
    if util.status(session) == "idle" then
      kick(session)
    end
  end, wait * 1000)
end
-- What ended the last run. The session gets idle only when its background work is done too, and that is when to go on.
-- "Idle" may be told before the end of the run is, so both look.
maki.api.create_autocmd({ "TurnEnd", "TurnError" }, {
  callback = function(ev)
    local session = ev.data.session_id
    local reason = ev.event == "TurnError" and "error" or ev.data.reason
    run(session).reason = reason
    if reason == "cancelled" or util.status(session) == "idle" then
      settled(session)
    end
  end,
})
maki.api.create_autocmd("SessionStatusChanged", {
  pattern = "*",
  callback = function(ev)
    local session = ev.data.session_id
    if ev.data.status ~= "idle" then
      return
    end
    settled(session)
    -- Esc Esc on a turn the goal woke up ends it without TurnEnd. A quick next round may be over by the time this looks, with
    -- its TurnEnd still on the way: that is another turn, and nobody has stopped it.
    local turns = run(session).turns
    maki.defer_fn(function()
      local r = run(session)
      if r.turn and r.turns == turns and not r.reason and util.status(session) == "idle" then
        r.reason = "cancelled"
        settled(session)
      end
    end, 1000)
  end,
})
maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    local r = run(ev.data.session_id)
    r.turn, r.turns = true, (r.turns or 0) + 1
    stop_timer(ev.data.session_id) -- the user wrote while a retry was pending
    status(ev.data.session_id)
  end,
})
maki.api.create_autocmd("SessionFocusChanged", {
  callback = function(ev)
    if get(ev.data.session_id) then
      status(ev.data.session_id)
    end
  end,
})
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    stop_timer(ev.data.session_id)
    goals[ev.data.session_id] = nil
    runs[ev.data.session_id] = nil
  end,
})
-- /go after Esc Esc goes on with the goal, but not if the user paused it with /goal p
maki.api.create_autocmd("User", {
  pattern = "NominalGo",
  callback = function(ev)
    local session = ev.data.session_id
    stop_timer(session) -- a retry that was waiting must not start a second turn next to the /go (also after /handoff)
    run(session).errors = 0
    local g = goals[session]
    if g and g.status == "paused" and run(session).interrupted then
      g.status = "active"
      run(session).errors = 0
      save(session)
      status(session)
    end
  end,
})

local function bullets(title, items)
  if type(items) ~= "table" or #items == 0 then
    return ""
  end
  return "\n\n" .. title .. ":\n- " .. table.concat(items, "\n- ")
end
local function list_of(description)
  return { type = "array", items = { type = "string" }, description = description }
end

local SET = "Write down the goal of the /goal the user started, after clearing it up with them. Starts the autonomous work. "
  .. "All fields must be in English, even if the conversation is not. "
  .. "Also use it to update the goal when the user changes it. Only works after the user ran /goal."
maki.api.register_tool({
  name = "goal_set",
  audiences = { "main" },
  permission = {},
  description = SET,
  describe = function()
    return SET .. require("nominal.commands").instructions_mark()
  end,
  schema = {
    type = "object",
    properties = {
      goal = { type = "string", description = "The result to reach, precise and self-contained, in English" },
      requirements = list_of("In English: everything the user requires, including the approach or technology they want"),
      not_acceptable = list_of("In English: alternatives, shortcuts and changes the user doesn't want"),
      done_when = list_of("In English: checks that prove the goal is reached"),
    },
    required = { "goal", "requirements", "not_acceptable", "done_when" },
  },
  handler = function(input, ctx)
    local session = ctx:session_id()
    local g = get(session)
    if not g or g.status == "done" then
      return { llm_output = "The user hasn't started a goal. Only they can, with /goal.", is_error = true }
    end
    g.text = input.goal
      .. bullets("Requirements", input.requirements)
      .. bullets("Not acceptable", input.not_acceptable)
      .. bullets("Done when", input.done_when)
    local started = g.status == "draft"
    if started then
      g.status = "active"
      g.started = os.time()
    end
    save(session)
    status(session)
    local buf = maki.ui.buf()
    for line in g.text:gmatch("[^\n]*") do
      buf:line(line)
    end
    return { llm_output = started and "Goal saved. Start working on it now. " .. RULES or "Goal updated.", body = buf }
  end,
})

maki.api.register_tool({
  name = "goal_done",
  audiences = { "main" },
  permission = {},
  description = "Mark the active /goal as finished. Call this only when the whole goal is done and verified "
    .. "(tests, build, the actual result checked). Until then the session keeps sending you back to work.",
  schema = {
    type = "object",
    properties = { summary = { type = "string", description = "Short summary of what was done and how it was verified" } },
    required = { "summary" },
  },
  handler = function(input, ctx)
    local session = ctx:session_id()
    local g = get(session)
    if not g or g.status == "done" or g.status == "draft" then
      return "There is no active goal."
    end
    finish(session, input.summary)
    return ("Goal finished after %d rounds and %s. Give the user a short final report."):format(
      g.rounds,
      util.time(os.time() - g.started)
    )
  end,
})

local WORDS = { i = "status", info = "status", status = "status", p = "pause", pause = "pause" }
WORDS.r, WORDS.resume, WORDS.s, WORDS.stop = "resume", "resume", "stop", "stop"

local function show(g)
  local label = g.status == "draft" and "being clarified" or g.status
  local buf = maki.ui.buf()
  buf:line({ { ("%s, round %d"):format(label, g.rounds), "dim" } })
  buf:line("")
  buf:lines(maki.ui.markdown(g.text .. (g.summary and "\n\n**Result:** " .. g.summary or ""), 90))
  local win = maki.ui.open_win(buf, { title = " Goal ", width = 96, height = "60%", footer = { { "Esc", "close" } } })
  repeat
    local ev = win:recv()
  until not ev or ev.type == "close" or ev.key == "<Esc>" or ev.key == "q" or ev.key == "<CR>"
  win:close()
end

maki.api.register_command({
  name = "/goal",
  description = "Work on a goal until it is done: /goal <goal> | i (status) | p (pause) | r (resume) | s (stop)",
  nargs = "*",
  handler = function(opts)
    local session = maki.session.current()
    local g = get(session)
    local text = util.trim(opts.args)
    local word = text == "" and "status" or WORDS[text:lower()]
    if not word then
      stop_timer(session)
      goals[session] = { text = text, request = text, status = "draft", rounds = 0, started = os.time() }
      run(session).errors = 0
      save(session)
      status(session)
      local ok, err = maki.session.prompt(draft(text, session), { session = session })
      if not ok then
        maki.ui.flash(tostring(err))
      end
    elseif not g then
      maki.ui.flash("No goal. Start one with: /goal <what should get done>")
    elseif word == "status" then
      show(g)
    elseif g.status == "done" then
      maki.ui.flash("The goal is already finished. Start a new one with /goal <goal>")
    elseif word == "stop" then
      g.status, g.summary = "done", "ended by the user"
      save(session)
      stop_timer(session)
      status(session)
      maki.ui.flash("Goal ended.")
    elseif g.status == "draft" then
      maki.ui.flash("The goal is still being clarified: answer the questions, or end it with /goal s")
    elseif word == "pause" then
      g.status = "paused"
      run(session).interrupted = false
      save(session)
      stop_timer(session)
      status(session)
      maki.ui.flash("Goal paused after this round. Continue with /goal r")
    else
      g.status = "active"
      run(session).errors = 0
      save(session)
      status(session)
      if util.status(session) == "idle" then
        kick(session)
      end
    end
  end,
})

return M
