-- Which model and effort a request really went out with. A model may not know the wanted effort (DeepSeek has no "medium"), then maki
-- takes another one, and only the request itself tells which.
local util = require("nominal.util")
local M = {}

local file = util.env("NOMINAL_RUNS_ON") -- set in a worker: `nominal agent` reads it there
local told
local MOST = 200
local sent, order = {}, {} -- the first message of a chat -> { model, effort }

local function first(messages)
  for _, m in ipairs(type(messages) == "table" and messages or {}) do
    if type(m) == "table" and m.role == "user" then
      if type(m.content) == "string" then
        return m.content
      end
      for _, part in ipairs(type(m.content) == "table" and m.content or {}) do
        if type(part) == "table" and type(part.text) == "string" then
          return part.text
        end
      end
      return
    end
  end
end

-- From build_body of a provider, with the body as it goes out
function M.note(provider, body)
  local effort = type(body.reasoning_effort) == "string" and body.reasoning_effort or "off"
  local on = { model = provider .. "/" .. tostring(body.model), effort = effort == "none" and "off" or effort }
  if file then
    if type(body.tools) == "table" and told ~= on.model .. on.effort then -- titles and summaries have none
      told = on.model .. on.effort
      util.write_json(file, on)
    end
    return
  end
  local text = first(body.messages)
  if text then
    if not sent[text] then
      order[#order + 1] = text
      if #order > MOST then
        sent[table.remove(order, 1)] = nil
      end
    end
    sent[text] = on
  end
end

-- Of the subagent that was given this task
function M.of(task)
  return task and sent[task]
end

return M
