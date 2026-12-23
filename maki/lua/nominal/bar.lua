-- What nominal adds to the bottom bar: the lines changed since the last commit, and how much of the 5 hour limit of a
-- subscription or of a budget is used. maki draws {34%} as a meter and puts the changes behind the branch.
local info = require("nominal.info")

local shown = {}
local function put(id, text)
  if shown[id] ~= text then
    shown[id] = text
    maki.ui.status_segment(text and { id = id, text = text, style = "status_dim" } or { id = id, remove = true })
  end
end

local function draw()
  local g = info.git()
  local parts = {}
  if g and g.plus > 0 then
    parts[1] = "+" .. g.plus
  end
  if g and g.minus > 0 then
    parts[#parts + 1] = "-" .. g.minus
  end
  put("git", #parts > 0 and table.concat(parts, " ") or nil)
  local limit = info.limits((maki.model.get() or {}).spec or "")[1]
  put("limit", limit and ("%s {%d%%} %s"):format(limit.short or limit[1], limit[2] * 100 + 0.5,
    limit.left and "new in " .. info.span(limit.left) or limit.note or "") or nil)
end

local function ask()
  maki.async.spawn(function()
    draw()
    info.ask_git(draw)
  end)
end
maki.api.create_autocmd({ "SessionFocusChanged", "ToolDone", "TurnEnd", "TurnError", "ModelChanged" }, { callback = ask })
maki.async.spawn(function()
  while true do
    ask()
    maki.async.sleep(60000)
  end
end)

return { draw = ask }
