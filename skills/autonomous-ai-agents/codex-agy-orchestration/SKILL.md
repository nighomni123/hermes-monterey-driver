---
name: codex-agy-orchestration
description: Delegate work and web research to Codex or agy.
version: 1.0.0
author: Mitesh Gada
platforms: [macos]
metadata:
  hermes:
    category: autonomous-ai-agents
    tags: [orchestration, codex, agy, web-search]
---

# Codex and agy orchestration

Use Hermes as the coordinator for tasks explicitly asking for Codex, agy, an orchestrator and doers, or Codex web search. Hermes scopes the work, gives each doer a clear brief, inspects its output and changes, runs appropriate checks, and reports the result. The user's instructions and project rules remain authoritative.

## Search with Codex

When the user asks for Codex web search, call the `terminal` tool with Codex's live search enabled. Use the actual task as the prompt, ask for source URLs, and work in the relevant directory:

```sh
codex --search exec --sandbox read-only --skip-git-repo-check 'Search the web for <question>. Give a concise answer with direct source URLs and dates; distinguish uncertain claims.'
```

This is a separate Codex CLI call, not Hermes's native `web_search` backend. It uses the Codex CLI's own login, model configuration, and usage. Check source links and report failures honestly; do not claim search ran if the call failed. For long jobs use `terminal` background mode with `notify_on_complete=true`, and inspect the returned process when useful. For bounded agy print runs use a duration with units, e.g. `--print-timeout 90s` (a bare integer is rejected by agy 1.5.23). A useful fallback for a silent broad review is a focused read-only review of the actual deliverable, followed by verification and resolution of the findings.

## Delegation

1. Pick Codex or agy according to the user's preference; otherwise use Codex for coding and research and agy as a second independent doer or reviewer when useful. Do not start parallel workers unless their assignments are independent.
2. Give each doer its objective, exact working directory, relevant context, allowed scope, constraints, and expected verification. Include any uncommitted changes the doer must preserve. Never put credentials into prompts.
3. Use a noninteractive CLI command via `terminal` in the project directory. Pass prompts as safely quoted arguments; do not interpolate untrusted text into shell code.

```sh
codex exec --sandbox workspace-write --skip-git-repo-check 'Implement <bounded task>. Preserve existing changes, run appropriate checks, and report files changed and results.'
agy --mode plan --sandbox --print 'Review <bounded task>. Give concrete findings with file paths and lines.'
```

For an implementation task with agy, `--mode accept-edits` may be used when the user has authorized changes; use the project's directory as the terminal working directory. If permission prompts, authentication, sandbox, or noninteractive mode prevent completion, report the blocker. Never use `--dangerously-skip-permissions`, bypass Codex sandboxing, or silently broaden permissions to make a worker run.
4. Collect completed output, inspect the actual files or diff, resolve conflicts, and independently check the work. Use separate worktrees or non-overlapping file scopes for concurrent edits; do not discard the user's changes.
5. Summarize what was done, checks performed, unresolved issues, and which doer handled each task. Do not send external messages, publish, commit, or deploy unless authorized.

## Verification

For private offline browser artifacts, verify the actual `file://` URL in an isolated local headless browser rather than serving the source documents. Firefox can launch with a temporary profile and a loopback WebDriver BiDi port; Node 22's WebSocket can connect to `ws://127.0.0.1:<port>/session`, create a session, navigate, exercise the UI, collect console errors, and capture a screenshot. Always end the session in `finally` (or restart the isolated browser after a failed test); a leaked session causes `Maximum number of active sessions`. Compare model-derived totals against the original source independently of UI assertions.

`codex login status` checks the Codex CLI login. `agy --help` shows its installed CLI options. Search and worker calls need working provider access; a configured CLI alone does not prove a live request will succeed.
