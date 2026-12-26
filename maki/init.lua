-- nominal: replaced by every install. Put your own things into lua/user.lua, installs never touch that file.

local util = require("nominal.util")
local providers = require("nominal.providers")
local env = util.env

-- Started as plain "maki", without the nominal launcher: there are no keys here, so only the looks apply
local keys = {}
for id in (env("NOMINAL_KEYS") or ""):gmatch("%S+") do
  keys[id] = true
end

-- What /model offers, by stored key. New sessions start with the first one.
local OFFERS = {
  { "vibe", "mistral-vibe/*", "mistral-vibe/deepseek-v4-1-flash-1017" },
  { "api", "mistral-api/*", "mistral-api/deepseek-v4-1-flash-1017" },
  { "freepi", "freepi/*", "freepi/deepseek-v4.1-flash" },
  { "google", "google/*", "google/gemini-4-neon" },
  { "claude", "anthropic/*", "anthropic/claude-opus-5-6" },
  -- The subscriptions, through claude and agy (the launcher's bridge)
  { "claude-sub", "claude-sub/*", "claude-sub/claude-opus-5-6" },
  { "antigravity", "antigravity/*", "antigravity/gemini-4-neon" },
  -- AI on the user's own computer comes last: it is only the first choice where there is no key
  { "local", "local/*", providers.first("local") },
  { "ollama", "ollama/*", providers.first("ollama") },
}
local allowed, default, defaults = {}, nil, {}
for _, o in ipairs(OFFERS) do
  if keys[o[1]] then
    allowed[#allowed + 1] = o[2]
    default = default or o[3]
    defaults[o[2]:gsub("/%*$", "")] = o[3] -- "provider/*" -> the default model of that provider
  end
end

util.offered = { allowed = allowed, default = default, defaults = defaults }

local compact = (tonumber(env("NOMINAL_COMPACT_K")) or 400) * 1000
local BUFFER = math.min(40000, compact // 5) -- tokens kept free for writing the summary
local provider = { default_model = default, allowed_models = allowed }
-- The same as a share of the window: 40000 tokens would take half of a small one, which is the most maki allows
if keys["local"] or keys.ollama then
  BUFFER = math.max(BUFFER * 100 // compact, 1) .. "%"
  -- A model on this computer can read a long prompt for minutes before its first word, and maki would give up after 2
  provider.low_speed_timeout_secs, provider.stream_timeout_secs = 900, 900
end

maki.setup({
  always_yolo = true, -- no questions before commands
  always_thinking = env("NOMINAL_FAST") and "off" or env("NOMINAL_EFFORT") or "high",
  -- The number people set is the one they see. The summary is written a little before it is reached.
  context_window = compact,
  ui = {
    theme = "nominal",
    splash_animation = false, -- the first frame is there at once
    typewriter_ms_per_char = 1, -- text is shown as fast as it comes, but still flows
    notifications = "notify",
    thinking_lines = 0, -- one quiet line, a click opens all of it. While it thinks, the strip tells the last thought
    tool_output_lines = { write = 30, bash = 5 }, -- edits are there to be read
  },
  agent = {
    compaction_buffer = BUFFER,
    -- Less of a huge output goes to the model. It stays in the chat's history and would be paid for with every message after it.
    max_output_bytes = 32 * 1024,
    max_output_lines = 1200,
  },
  provider = provider,
  plugins = {
    -- Long commands go on in the background instead of being killed. While one runs, its output is live in the panel on the
    -- right (nominal.live), the chat shows it once it ended.
    bash = { background_on_timeout = true, live_log = true },
    task = { allow_model = true, max_concurrent = 100000 }, -- subagents on any model from /model
  },
})

providers.setup(keys)
require("nominal.budget")
require("nominal.bar")
require("nominal.barpick")
require("nominal.commands").setup(keys)
require("nominal.voice")
require("nominal.goal")
require("nominal.agents").setup()
require("nominal.live")
require("nominal.view")
require("nominal.claude_chats")
require("nominal.clicks")
require("nominal.changes")
require("nominal.documents")
require("nominal.menu")
require("nominal.guard")
require("nominal.start")
require("nominal.side")
require("nominal.stage")
require("nominal.handoff")
require("nominal.overview")
require("nominal.speed")
require("nominal.project")
require("nominal.remote")

local user = maki.fs.joinpath(maki.env.config_dir(), "lua", "user.lua")
local ok, err = true, nil
if maki.fs.metadata(user) then
  ok, err = pcall(require, "user")
end
if not ok then
  maki.log.error("lua/user.lua: " .. tostring(err))
  maki.notify("Your lua/user.lua has an error: fix or delete " .. user, "error")
end
