-- What an agent started by `nominal agent` may not do. maki's own --disallowed-tools doesn't know tools of plugins and MCP.
local util = require("nominal.util")

local mode = util.env("NOMINAL_AGENT") -- "full" or "read-only"
if not mode then
  return
end

-- No delegating further, nothing that waits for a human
local NEVER = {}
for name in ("task ask_agent question goal_set goal_done live_log notify_user"):gmatch("%S+") do
  NEVER[name] = true
end
local READS = {}
for name in ("read grep glob list index webfetch websearch read_document view_image todo_write skill batch"):gmatch("%S+") do
  READS[name] = true
end

maki.api.set_slot("tool.*.input", function(prev, input, ctx)
  if NEVER[ctx.tool] then
    return nil, "Not available to a subagent. Do the work yourself."
  elseif mode == "read-only" and not READS[ctx.tool] then
    return nil, "This run is read-only: this tool is not available."
  end
  return prev(input, ctx)
end)
