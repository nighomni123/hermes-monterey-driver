---
name: goal-supervisor
description: Supervise goals with Codex and agy doers.
version: 1.0.0
author: Mitesh Gada
platforms: [macos]
metadata:
  hermes:
    category: autonomous-ai-agents
    tags: [goals, orchestration, codex, agy, review]
---

# Goal supervisor

Use this skill when the user asks for goal-oriented supervision, a coordinated Codex and agy workflow, or explicitly invokes `goal-supervisor`. Hermes owns the goal and coordinates **both** Codex and agy as separate CLI workers through `terminal`. They do not share conversation state: supply each worker the necessary context and pass findings between them.

## Prerequisites

Both `codex` and `agy` must be installed, authenticated, and able to run from the Hermes environment. Identify the intended project and working directory before assigning changes. Respect the user's permissions, project instructions, existing work, and any constraints on external actions. Do not send credentials to workers.

## Procedure

1. Define the goal, acceptance criteria, relevant project path, constraints, and appropriate validation. Inspect the relevant context and existing changes. Ask only for information necessary to proceed; make reasonable reversible decisions independently.
2. Break the goal into bounded assignments. By default assign Codex to implement and agy to independently review; swap roles or give both implementation tasks if that better suits the request. Use both workers for substantive goal work. Independent analysis can run concurrently, but a review of implementation must receive the actual changes after implementation. For concurrent edits use separate worktrees or strictly non-overlapping files.
3. Give each worker a self-contained brief: goal, specific assignment, absolute project path, relevant prior findings, allowed files and actions, changes to preserve, acceptance criteria, required checks, and expected output. Launch from the relevant project directory. Safely quote arguments and do not embed untrusted text as shell code. For longer tasks, use `terminal` background mode and poll the process until it completes.

```sh
codex exec --sandbox workspace-write --skip-git-repo-check 'Implement the assigned task. Preserve existing changes. Run appropriate checks and report files, results, and open issues.'
agy --mode plan --sandbox --print 'Independently review the actual changes for the assigned goal. Report actionable findings with paths and lines, plus any gaps in validation.'
```

For agy implementation, use `--mode accept-edits` only when the user's request authorizes editing. Respect sandbox and permission failures; do not use permission-bypass flags or silently broaden access. If either worker fails or cannot authenticate, report which worker failed and what remains unverified. Continue useful work when possible, but do not claim a two-worker review occurred.

4. Collect each worker's completed result and inspect the actual changes and evidence yourself. Treat worker claims as unverified until checked. Give the implementer concrete review findings; repeat implementation and independent review as needed. Track completed and remaining acceptance criteria, avoid unproductive loops, and stop to ask the user only if a necessary decision or external approval is missing.
5. Run appropriate checks, examine the final state for regressions and unintended changes, and reconcile findings. Continue until the goal and acceptance criteria are met, or clearly explain the blocker and remaining work. Do not commit, publish, deploy, or send external messages without authorization.
6. Report the outcome, the work each worker performed, validation results, and any unresolved limitations. Distinguish independently verified results from worker reports.

## Search

When research is needed and the user asks for Codex search, assign Codex a read-only task using `codex --search exec --sandbox read-only --skip-git-repo-check 'Search for ... and provide direct source URLs.'` Check its sources and share relevant findings with the other worker.

## Verification

`codex login status` and `agy --help` check local setup, but do not establish that a full worker run succeeds. Confirm actual completion and exit status for each invocation.
