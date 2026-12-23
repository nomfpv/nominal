---
name: agents
description: Start one or more worker agents of another provider on the user's subscriptions, in parallel - Mistral, DeepSeek or GLM (nominal), Claude (Claude Code) or Gemini (Antigravity). Use when the user asks for nominal agents, workers, or an agent or second opinion from Mistral, DeepSeek, GLM, Claude or Gemini.
allowed-tools: Bash(nominal-agent:*), Bash(nominal agent:*)
---

# nominal subagents

`nominal agent` runs one agent until it is done and prints its final report. `nominal-agent` is the same command. The nominal installer puts it on the PATH, on Windows, Linux and macOS. If it is missing, tell the user to run the nominal installer (without the no-desktop option).

Which agent:

- `--agent mistral` (default): nominal itself with the user's stored key. DeepSeek V4.1 Flash unless `--model` says otherwise.
- `--agent claude`: Claude Code on the user's Claude subscription. Default Claude Opus.
- `--agent gemini`: the Antigravity CLI on the user's subscription. Default Gemini 4 Neon.

`nominal-agent models` lists the models of each that work here. Prefer another provider than your own: for more of yourself you have your own subagents.

## Starting

Start each agent as its own Bash call with `run_in_background: true`, all in one response. They run in parallel and you are notified as each one finishes, so don't poll or sleep. Then read its output.

```bash
nominal-agent run --name parser-tests <<'TASK'
Self-contained task text
TASK
```

| Option | Meaning |
|---|---|
| `--name <text>` | label shown in `list` |
| `--agent mistral\|claude\|gemini` | whose agent |
| `--model <model>` | as listed by `nominal-agent models`; for example `--agent claude --model claude-sonnet-5-6` |
| `--effort low\|medium\|high\|xhigh\|max` | how long Claude or Gemini think |
| `--cwd <dir>` | working folder (default: current) |
| `--read-only` | only tools that read (no shell, edits, memory or MCP tools): for research, reading and reviews |
| `--worktree` | own git worktree and branch `nominal/<id>`, starting at HEAD (uncommitted changes are not in it) |
| `--fast` | little or no thinking: quicker, for simple tasks |
| `--timeout <min>` | stop after this many minutes (default 60) |
| `--resume <id>` | continue an earlier agent: it keeps its context, folder and mode |

The user's MCP servers (`nominal mcp`) are available to nominal's own agents and load only when used. A `--read-only` agent cannot use them.

## Rules

- The agent sees nothing of this conversation. Put every path, fact, constraint and the expected form of the answer in the task.
- Agents run commands and edit files without asking. Use `--read-only` when nothing should change, and only hand over actions the user has authorized.
- Agents that write at the same time need separate files or `--worktree`. A worktree with changes stays; review it, merge the branch, then `git worktree remove` it. One without changes is removed automatically.
- An agent can't start agents itself.
- Start at most 4 at once unless the user asks for more. If they do, start as many as they ask for: there is no technical limit.
- A report is a claim, not proof. Check diffs and important results yourself before passing them on.

## Managing

```bash
nominal-agent list          # agents of the last day, with status and current step
nominal-agent show <id>     # steps so far and the report
nominal-agent stop <id>     # stop one; what it did so far is kept
```

Stop an agent with `nominal-agent stop <id>`, so what it did so far is kept and reported.

Exit codes of `run`: 0 done, 1 error (for example the budget is used up), 124 timeout, 143 stopped. After an error or a stop, `--resume <id>` continues where it left off.
