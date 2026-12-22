-- ask_agent: gives work to Claude (Claude Code) or Gemini (Antigravity), each on the user's own login there
local util = require("nominal.util")
local ToolView = require("maki.tool_view")
local M = {}

local function header(input)
  local buf = maki.ui.buf()
  buf:line({ { input.agent or "", "tool" }, { "  " .. util.short(input.description or input.prompt, 80), "dim" } })
  return buf
end

local function handler(input, ctx)
  local bin = util.env("NOMINAL_BIN")
  if not bin then
    return { llm_output = "error: this only works when started with nominal", is_error = true }
  end
  local dir = maki.session.data_dir()
  maki.fs.mkdir(dir, { parents = true })
  -- A file, because Windows limits how long a command line may be
  local file = maki.fs.joinpath(dir, ("ask-%d-%d.txt"):format(os.time(), math.random(100000, 999999)))
  maki.fs.write(file, input.prompt)
  local buf = maki.ui.buf()
  ctx:live_buf(buf)
  local view = ToolView.new(buf, { max_lines = 5, keep = "tail" })
  buf:on("click", function()
    view:toggle()
  end)
  local out, last = {}, ""
  local id, err = maki.fn.jobstart({ bin, "_ask", input.agent, "--prompt-file", file, "--model", input.model or "" }, {
    on_stdout = function(_, line)
      out[#out + 1] = line
    end,
    on_stderr = function(_, line)
      if util.trim(line) ~= "" then
        last = line
        view:append(line)
      end
    end,
  })
  if not id then
    return { llm_output = "error: " .. tostring(err), is_error = true }
  end
  local r, werr = maki.fn.jobwait(id, (input.timeout or 60) * 60000)
  if not r then
    maki.fn.jobstop(id)
  end
  maki.fs.rm(file)
  view:finish()
  local answer = util.trim(table.concat(out, "\n"))
  if not r or r.exit_code ~= 0 then
    local why = r and last:gsub("^nominal: ", "") or tostring(werr)
    return { llm_output = util.trim(answer .. "\n\nerror: " .. why), is_error = true, body = buf }
  end
  return { llm_output = answer, body = buf, format = "markdown" }
end

-- maki.fn.executable wants the exact file name, which on Windows has an ending
local function installed(name)
  for _, ext in ipairs(util.env("OS") == "Windows_NT" and { ".exe", ".cmd", ".bat" } or { "" }) do
    if maki.fn.executable(name .. ext) == 1 then
      return true
    end
  end
  return false
end

function M.setup()
  local names, about = {}, {}
  if installed("claude") then
    names[#names + 1] = "claude"
    about[#about + 1] = "- claude: Claude Opus through the user's Claude Code. Models: opus, sonnet, haiku, fable or a full id."
  end
  if installed("agy") then
    names[#names + 1] = "gemini"
    about[#about + 1] = "- gemini: Gemini 4 Neon through the user's Antigravity CLI (agy). "
      .. "Use it whenever the user asks for Gemini, agy or Antigravity. `agy models` lists the models."
  else
    maki.api.register_prompt_hint({
      slot = "tool_usage",
      content = "- The helper `gemini` is missing because the Antigravity CLI (agy) is not installed here. "
        .. "If the user asks for it, say so; don't replace it with another agent.",
    })
  end
  if #names == 0 then
    return
  end
  maki.api.register_tool({
    name = "ask_agent",
    kind = "agent",
    audiences = { "main" },
    timeout = false,
    description = "Give a task to another AI agent with its own tools, and get its final answer. "
      .. "For hard or important work, a second opinion, or when the user asks for it by name.\n"
      .. table.concat(about, "\n")
      .. "\nIt sees nothing of this conversation: put every path, fact and constraint into the prompt. "
      .. "It changes files and runs commands without asking, in the current folder. Several calls can run at the same time with batch.",
    schema = {
      type = "object",
      properties = {
        agent = { type = "string", enum = names, description = "Which agent" },
        prompt = { type = "string", description = "The whole task" },
        description = { type = "string", description = "3-6 words for the user" },
        model = { type = "string", description = "Only to use another model than the agent's default" },
        timeout = { type = "number", description = "Minutes, default 60" },
      },
      required = { "agent", "prompt" },
    },
    header = header,
    restore = function(_, _, output, ctx)
      return ToolView.restore(output, { max_lines = 5, keep = "tail" })
    end,
    handler = handler,
  })
end

return M
