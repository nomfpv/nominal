-- The Mistral budget of the model in use, as a bar at the bottom right. Asked for at most once a minute.
local util = require("nominal.util")
local providers = require("nominal.providers")

local TTL = 60
local SLUGS = { ["mistral-vibe"] = "vibe", ["mistral-api"] = "api" }
local cached, asked = nil, -TTL
local current -- a slow answer must not overwrite the bar of a newer model

local function fetch(slug)
  if os.time() - asked < TTL then
    return
  end
  asked = os.time()
  local key = util.env(slug == "mistral-vibe" and "MISTRAL_API_KEY_VIBE" or "MISTRAL_API_KEY_API")
  local base = util.env(slug:upper():gsub("-", "_") .. "_BASE_URL") or providers.MISTRAL
  local res = key
    and maki.net.request(base .. "/billing/budget", {
      headers = { Authorization = "Bearer " .. key },
      timeout = 5,
      retry = 0,
    })
  if res and res.status == 200 then
    local ok, body = pcall(maki.json.decode, res.body)
    cached = ok and providers.budgets(body) or cached
  end
end

local function draw(slug)
  if current ~= slug then
    return
  end
  local name = SLUGS[slug]
  local b = name and cached and cached[name]
  if not name then
    return maki.ui.status_segment({ id = "budget", remove = true })
  elseif not b then
    return maki.ui.status_segment({ id = "budget", text = name })
  end
  local p = math.clamp(b.percent, 0, 100)
  local full = math.floor(p / 100 * 8 + 0.5)
  maki.ui.status_segment({
    id = "budget",
    text = ("%s %s%s %d%%"):format(name, ("▰"):rep(full), ("▱"):rep(8 - full), math.floor(b.percent + 0.5)),
    style = p >= 85 and "tool_error" or p >= 60 and "status_notice" or "tool_success",
  })
end

local function show(model)
  model = model or maki.model.get()
  local spec = model and (model.spec or model.id) or ""
  local slug = spec:match("^([^/]+)/") or ""
  current = slug
  draw(slug)
  if SLUGS[slug] then
    maki.async.spawn(function()
      fetch(slug)
      draw(slug)
    end)
  end
end

maki.api.create_autocmd({ "TurnEnd", "SessionFocusChanged" }, {
  callback = function()
    show()
  end,
})
maki.api.create_autocmd("ModelChanged", {
  callback = function(ev)
    show(ev.data.model)
  end,
})
