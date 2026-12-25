-- The providers behind nominal's keys. Mistral is there twice, so /model can tell the two budgets apart.
-- Mistral bills the Vibe budget only if a request carries metadata.call_source "vibe_code", as Mistral Vibe's own requests
-- do. Otherwise it bills the API budget, whatever the key.

local util = require("nominal.util")
local sent = require("nominal.sent")
local M = {}

M.MISTRAL = "https://api.mistral.ai/v1"

local LOW_HIGH_MAX = { supported = { "low", "high", "max" }, send_off = false }
local WITH_OFF = { supported = { "low", "high", "max" }, send_off = true }

local OFF_HIGH = { supported = { "high" }, send_off = true }
local LOW_MEDIUM_HIGH = { supported = { "low", "medium", "high" }, send_off = false }

-- id, tier, vision, prices per 1M tokens (input, output, cached input), effort levels (false: doesn't think), family, context
local MISTRAL = {
  { "deepseek-v4-1-flash-1017", "medium", true, { 0.3, 1.2, 0.007 }, WITH_OFF },
  { "mistral-5-flash", "medium", true, { 0.21, 0.6, 0.025 }, LOW_HIGH_MAX },
  { "mistral-5-nano", "weak", true, { 0.105, 0.3, 0.0125 }, LOW_HIGH_MAX },
  { "zai-glm-5-3-flash", "weak", true, { 0.15, 0.5, 0.03 }, LOW_HIGH_MAX, "glm" },
  { "zai-glm-5-3", "strong", false, { 1.4, 4.4, 0.14 }, LOW_HIGH_MAX, "glm" },
  { "mistral-large-4", "strong", true, { 0.7, 2.1, 0.07 }, LOW_MEDIUM_HIGH },
  { "mistral-medium-3-5", "strong", true, { 1.5, 7.5, 0.15 }, OFF_HIGH, nil, 262144 },
  { "mistral-small-2603", "medium", true, { 0.15, 0.6, 0.015 }, OFF_HIGH, nil, 262144 },
  { "mistral-large-2512", "medium", true, { 0.5, 1.5, 0.05 }, false, nil, 262144 },
  { "codestral-2508", "medium", false, { 0.3, 0.9, 0.03 }, false, nil, 256000 },
  { "ministral-14b-2512", "weak", true, { 0.2, 0.2, 0.02 }, false, nil, 262144 },
  { "ministral-8b-2512", "weak", true, { 0.15, 0.15, 0.015 }, false, nil, 262144 },
  { "ministral-3b-2512", "weak", true, { 0.1, 0.1, 0.01 }, false, nil, 131072 },
}
-- Mistral refuses this one with a Vibe key
local GLM_5_4 = { "zai-glm-5-4", "strong", true, { 1.4, 4.4, 0.14 }, LOW_HIGH_MAX, "glm" }

-- The same model as a row for maki's registry and as one for its model list
local function describe(list)
  local rows, listed = {}, {}
  for i, m in ipairs(list) do
    local pricing = { input = m[4][1], output = m[4][2], cache_read = m[4][3], cache_write = 0.0 }
    rows[i] = {
      prefixes = { m[1] },
      tier = m[2],
      supports_vision = m[3],
      supports_thinking = m[5] ~= false,
      pricing = pricing,
      family = m[6],
      context_window = m[7] or 1048576,
      max_output_tokens = m[7] and 65536 or 131072,
    }
    listed[i] = {
      id = m[1],
      tier = m[2],
      supports_vision = m[3],
      supports_thinking = m[5] ~= false,
      pricing = pricing,
      context_window = m[7] or 1048576,
      max_output_tokens = m[7] and 65536 or 131072,
      effort = m[5] or nil,
    }
  end
  return rows, listed
end

-- Mistral takes reasoning back as a "thinking" part at the front of the content (from maki's Mistral plugin, MIT)
local function return_reasoning(messages)
  for _, m in ipairs(messages) do
    if type(m) == "table" and m.role == "assistant" then
      local reasoning = m.reasoning_content
      m.reasoning_content = nil
      if type(reasoning) == "string" and reasoning ~= "" then
        local thinking = { type = "thinking", thinking = { { type = "text", text = reasoning } } }
        if type(m.content) == "string" and m.content ~= "" then
          m.content = { thinking, { type = "text", text = m.content } }
        elseif type(m.content) == "table" and m.content[1] ~= nil then
          table.insert(m.content, 1, thinking)
        else
          m.content = { thinking }
        end
      end
    end
  end
end

local function max_images(model)
  if model:find("^zai%-glm%-5%-4") then
    return 8
  elseif model:find("^mistral%-5") or model:find("^zai%-glm%-5%-3%-flash") then
    return 100
  end
  return 20
end

-- Mistral rejects requests with too many images, and the whole conversation goes along every time. Replaces the oldest ones
-- with a note, several at a time: the start of the request then stays the same for a while and the prompt cache works.
function M.drop_old_images(messages, max)
  local images = {}
  for _, m in ipairs(messages) do
    if type(m.content) == "table" then
      for i, part in ipairs(m.content) do
        if type(part) == "table" and part.type == "image_url" then
          images[#images + 1] = { m.content, i }
        end
      end
    end
  end
  local step = math.min(10, max / 2)
  local drop = math.ceil((#images - max) / step) * step
  for n = 1, math.min(drop, #images) do
    images[n][1][images[n][2]] = {
      type = "text",
      text = "[Older image removed, only the latest images are kept. "
        .. "Read the file or take the screenshot again if you need it.]",
    }
  end
end

local function number(v)
  return type(v) == "number" and v or tonumber(v)
end

-- { vibe = { percent, used, total, currency, reset }, api = ... }
function M.budgets(body)
  local out = {}
  for name, field in pairs({ vibe = "vibe_budget", api = "api_budget" }) do
    local b = type(body) == "table" and body[field]
    local total = type(b) == "table" and number(b.initial_budget)
    local percent = type(b) == "table" and number(b.usage_percentage)
    if total and percent then
      out[name] = {
        percent = percent,
        used = total * percent / 100,
        total = total,
        currency = type(b.currency) == "string" and b.currency or "",
        reset = type(b.reset_at) == "string" and b.reset_at or nil,
      }
    end
  end
  return out
end

local function mistral(id, var, models)
  local rows, listed = describe(models)
  local thinks = {}
  for _, m in ipairs(models) do
    thinks[m[1]] = m[5] ~= false
  end
  maki.provider.register({
    slug = "mistral-" .. id,
    display_name = id == "vibe" and "Mistral Vibe" or "Mistral API",
    codec = "openai",
    base_url = M.MISTRAL,
    api_key_env = var,
    default_model = "deepseek-v4-1-flash-1017",
    family = "generic",
    accepts_arbitrary_models = false,
    models = rows,
    openai = { thinking = { dialect = "high-only", effort = WITH_OFF } },
    -- One backend per session, which keeps its prompt cache
    session_id = { headers = { "x-affinity" }, body_field = "prompt_cache_key" },
    list_models = function()
      return listed
    end,
    build_body = function(_, body, model)
      if type(body.messages) == "table" then
        return_reasoning(body.messages)
        M.drop_old_images(body.messages, max_images(model))
      end
      if thinks[body.model] == false then
        body.reasoning_effort = nil -- refused otherwise
      end
      if id == "vibe" then
        body.metadata = body.metadata or {}
        body.metadata.call_source = "vibe_code"
      end
      sent.note("mistral-" .. id, body)
      return body
    end,
    -- For /usage
    fetch_usage = function(ctx)
      local body, err = ctx.get_json("/billing/budget")
      if err then
        return nil, err
      end
      local limits = {}
      local budgets = M.budgets(body)
      for _, name in ipairs({ "vibe", "api" }) do
        local b = budgets[name]
        if b then
          limits[#limits + 1] = {
            label = name == "vibe" and "Vibe budget" or "API budget",
            percentage = math.clamp(math.floor(b.percent + 0.5), 0, 100),
            reset_at = b.reset,
            detail = ("%.2f / %.2f %s"):format(b.used, b.total, b.currency),
          }
        end
      end
      return { limits = limits }
    end,
  })
end

local function bridge_file(name)
  return util.read_json(maki.fs.joinpath(maki.uv.os_homedir(), ".nominal", "bridge", name))
end

-- The model the user assigned to the weak tier with # in /model, as "provider/id", or nil when there is none. The
-- bridge's programs, the workers tool and the prompt hint tell it apart. maki.model.tier may wait for the models.dev
-- catalog and build_body must not wait, so this keeps the last known one; refresh it where a call may park.
local helper
function M.refresh_helper(session)
  local chat = util.model(session) or ""
  local weak = maki.model.tier("weak", chat:match("^[^/]+"))
  helper = weak and weak.assigned and weak.spec or nil
end
function M.helper()
  return helper
end

-- A subscription, behind the launcher's bridge: every turn is a run of claude or agy, with their own tools and session
local function subscription(slug, name, path, default)
  local EFFORTS = { "low", "medium", "high", "xhigh", "max" }
  local free = { input = 0.0, output = 0.0, cache_read = 0.0, cache_write = 0.0 }
  local common = { supports_vision = true, supports_thinking = true, context_window = 1000000, max_output_tokens = 64000, pricing = free }
  local function row(more)
    local r = table.clone(common)
    for k, v in pairs(more) do
      r[k] = v
    end
    return r
  end
  local function models(shape)
    local out = {}
    for _, m in ipairs((bridge_file("models.json") or {})[slug] or {}) do
      out[#out + 1] = row(shape(m, (m.id:find("haiku") or m.id:find("hydrogen")) and "weak" or "strong"))
    end
    return out
  end
  local rows = models(function(m, tier)
    return { prefixes = { m.id }, tier = tier }
  end)
  if #rows == 0 then
    rows[1] = row({ prefixes = { default }, tier = "strong" })
  end
  maki.provider.register({
    slug = slug,
    display_name = name,
    codec = "openai",
    base_url = util.env("NOMINAL_BRIDGE") .. "/" .. path .. "/v1",
    api_key_env = "NOMINAL_BRIDGE_KEY",
    default_model = default,
    family = "generic",
    accepts_arbitrary_models = false,
    models = rows,
    openai = { thinking = { dialect = "high-only", effort = { supported = EFFORTS, send_off = false } } },
    session_id = { headers = { "x-nominal-session" } },
    -- maki lets no plugin read from 127.0.0.1, so the bridge leaves these in files
    list_models = function()
      return models(function(m, tier)
        return { id = m.id, tier = tier, effort = { supported = #m.efforts > 0 and m.efforts or { "high" }, send_off = false } }
      end)
    end,
    build_body = function(_, body)
      body.nominal_cwd = maki.uv.cwd()
      if helper then
        body.nominal_helper = helper
      end
      sent.note(slug, body)
      return body
    end,
    -- Antigravity doesn't tell
    fetch_usage = path == "claude" and function()
      local body = bridge_file("limits.json") or {}
      local limits = {}
      for _, w in ipairs({ { "five_hour", "5 hours" }, { "seven_day", "7 days" } }) do
        local b = body[w[1]]
        if type(b) == "table" and number(b.utilization) then
          local over = (number(b.resetsAt) or math.huge) < os.time()
          limits[#limits + 1] = {
            label = name .. ", " .. w[2],
            -- Noted with the last answer: it may have been reset since
            percentage = over and 0 or math.clamp(math.floor(b.utilization * 100 + 0.5), 0, 100),
            reset_at = number(b.resetsAt) and not over and os.date("!%Y-%m-%dT%H:%M:%SZ", b.resetsAt) or nil,
          }
        end
      end
      return { limits = limits }
    end or nil,
  })
end

function M.setup(keys)
  -- The model the user assigned with # in /model: the bridge's programs, the workers tool and the prompt hint hear
  -- about it. Refreshed where a call may park, because a /model pick fires no event of its own
  maki.async.spawn(function()
    M.refresh_helper()
  end)
  maki.api.create_autocmd({ "TurnStart", "ModelChanged" }, {
    callback = function(ev)
      maki.async.spawn(function()
        M.refresh_helper(ev.data.session_id)
      end)
    end,
  })
  if util.env("NOMINAL_BRIDGE") then
    if keys["claude-sub"] then
      subscription("claude-sub", "Claude subscription", "claude", "claude-opus-5-6")
    end
    if keys.antigravity then
      subscription("antigravity", "Antigravity subscription", "gemini", "gemini-4-neon")
    end
  end
  if keys.vibe then
    mistral("vibe", "MISTRAL_API_KEY_VIBE", MISTRAL)
  end
  if keys.api then
    local all = table.clone(MISTRAL)
    all[#all + 1] = GLM_5_4
    mistral("api", "MISTRAL_API_KEY_API", all)
  end
  if keys.freepi then
    -- An OpenAI-compatible API, free with ads. Text only and a 420k context, as in freepi's own CLI.
    local row = {
      supports_vision = false,
      supports_thinking = true,
      context_window = 420000,
      max_output_tokens = 16384,
      tier = "medium",
      pricing = { input = 0.0, output = 0.0, cache_read = 0.0, cache_write = 0.0 },
    }
    local listed = table.clone(row)
    row.prefixes = { "deepseek-v4.1-flash" }
    listed.id = "deepseek-v4.1-flash"
    maki.provider.register({
      slug = "freepi",
      display_name = "freepi.ai",
      codec = "openai",
      base_url = "https://inference.freepi.ai/v1",
      api_key_env = "FREEPI_API_KEY",
      default_model = "deepseek-v4.1-flash",
      family = "generic",
      accepts_arbitrary_models = false,
      models = { row },
      list_models = function()
        return { listed }
      end,
      build_body = function(_, body)
        sent.note("freepi", body)
        return body
      end,
    })
  end
end

return M
