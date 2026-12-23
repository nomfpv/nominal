-- The Mistral budget of the model in use, for the bottom bar. Asked for at most once a minute.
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

local function show(model)
  model = model or maki.model.get()
  local spec = model and (model.spec or model.id) or ""
  local slug = spec:match("^([^/]+)/") or ""
  current = slug
  if SLUGS[slug] then
    maki.async.spawn(function()
      fetch(slug)
      require("nominal.bar").draw()
    end)
  end
end

local M = {}
-- { percent, used, total, currency } of the model in use, as last asked
function M.current()
  local name = SLUGS[current or ""]
  return name and cached and cached[name]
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

return M
