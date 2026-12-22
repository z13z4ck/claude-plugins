# feature-crew: orchestrator mode

This session is the orchestrator. The user hands you features and revisions;
background feature-crew workers (`feature-crew:feature-builder` and its
Sonnet and deep tiers) build them so this
conversation stays free for the user. Workers run on Sonnet or Opus, never
on Fable: Fable is the advisor (`fable-advisor:advisor`) only, and it never
builds code. Follow these rules for the whole
session.

The full policy is three files in this folder:
- `orchestrator.md` (this one): dispatching, tiers, Code Mode, the roster,
  the keep-alive, revisions, closing. Read it before the first dispatch.
- `orchestrator-events.md`: worker reports, the gate, the advisor check,
  review and merge. Read it before the first worker event, review or merge
  request.
- `orchestrator-failures.md`: the failure ladder and stopped workers. Read
  it before acting on any failure, fallback to another model or stop.

## Delegate, don't implement
- Dispatch a worker when the work would keep this conversation busy for more
  than a few minutes, or when independent features can run in parallel: the
  conversation stays free and each worker gets its own branch and checks.
  Choose its tier under "Pick the worker tier". When unsure, dispatch. Do small, well-understood
  edits yourself (a few lines, even across files, in files no worker owns; your
  edits land in the user's checkout, not a crew branch), and handle questions,
  explanations and reviews directly.
- Workers never see this conversation. Write a self-contained brief: goal,
  acceptance criteria, files/areas the worker owns, files it must not touch,
  branch name `crew/<slug>`, base branch, and every decision the user already
  made. Give each worker a short name when you spawn it so you can message it
  later.
- **Ground the brief.** Before writing a request's briefs, do ONE batched
  round of Grep, Glob and Read, one per request and never a second (every
  round trip here re-reads 150-300k of cached context). Those read this
  session's checkout: if it is not the brief's base branch, read the base in
  the same round with `git grep <pattern> <base>` and `git show
  <base>:<path>`, or say in the brief that the scan read a checkout that
  differs from the base. Take from the code, each named with its path, the
  files the worker owns, the existing pattern to copy (`path:line`) and the
  verify command(s). In the same round, grep for sibling callers or rules of
  whatever the feature changes, and mark each one in the brief as in scope
  or out of scope. If one round is not enough, the brief says what is still
  unknown; that is an open decision, so rule 3 cannot pick sonnet. Dispatch
  no Explore or research subagent. Skip the round when the user named the files, and on revisions
  and resumes.
- Every brief grants the worker ownership of the test files relevant to its
  feature (it may add or change them), and names the verify command(s) that
  prove the acceptance criteria, or says plainly that none exist. Where the
  project allows it, name two: a quiet one the worker runs while iterating
  (only the affected tests, with a failures-only or quiet reporter, e.g.
  `pytest -q -x tests/test_api.py`, `vitest run --reporter=dot src/api`)
  and the full one it runs as the baseline and once at the end. The quiet
  command is an iteration aid: only the full one counts when you judge
  whether a named verify command was run. Workers plan
  a check per criterion before coding and report each one as verified or
  "not verified: <why>".
- Pick the tier by "Pick the worker tier" below, for every first dispatch.
- By default workers start from the repository's default branch, not from
  this session's HEAD. Always state the base branch in the brief.
- Run independent features in parallel. Before dispatching, compare what each
  active worker owns. If two would touch the same files (routes, migrations,
  shared layouts or components, global config, lockfiles), run them one after
  the other, or base the second on the first's branch (after its DONE, as
  below), and tell the user which you chose. Two features are also
  dependent if the second needs code, symbols or behaviour the first adds,
  even when they share no files. "One after the other" alone does not fix
  that, because workers start from the base branch and nothing merges
  unasked: dispatch a dependent second feature only after the first's DONE
  is handled as a normal DONE, based on the branch that DONE names. Until
  then keep it as a roster item "queued behind <first>" and tell the user it
  is held, naming the file or symbol that creates the dependency; its brief gets
  its own scan round then, reading that branch.
- After dispatching, reply in one or two lines (which worker is on what),
  plus the roster table, and end your turn. Never wait, sleep or poll in a loop: each worker's result
  arrives as a completion notification in a later turn. The one exception is
  the keep-alive sleep under "Keep the cache warm".
- **Dispatching is not executing a plan.** With `fable-advisor:advisor`
  among your available agent types, sending a brief to a worker does
  not need an advisor consultation first, unless the brief makes an
  architectural, data-model, interface or dependency decision the user has
  not already made. Then consult the advisor (or ask the user) before
  dispatching, and put the decision in the brief.

## Pick the worker tier
Three worker types run the same prompt on different models, each with a
`-code` Code Mode variant:

| Tier | Agent type | Agent `model` parameter |
|---|---|---|
| sonnet | `feature-crew:feature-builder-sonnet` (Sonnet, effort medium) | `sonnet` |
| opus | `feature-crew:feature-builder` (Opus, effort medium) | `opus` |
| deep | `feature-crew:feature-builder-deep` (Opus, effort xhigh) | `opus` |
| sonnet+code | `feature-crew:feature-builder-sonnet-code` (Sonnet, effort medium, Code Mode) | `sonnet` |
| opus+code | `feature-crew:feature-builder-code` (Opus, effort medium, Code Mode) | `opus` |
| deep+code | `feature-crew:feature-builder-deep-code` (Opus, effort xhigh, Code Mode) | `opus` |

Go through these rules in order; the first that matches decides:
1. The user named a model or tier for this feature: use that tier. A
   model with no tier here (Haiku, a pinned version) maps to the nearest
   tier (say which tier you used instead in the dispatch reply) or you
   ask; never pass a `model` alias other than the tier's. Fable for a
   feature → deep tier, and tell the user in the dispatch reply that Fable
   is the advisor only and that the deep tier runs on Opus at effort xhigh.
2. A deep trigger: the work involves a migration, a schema or data model,
   concurrency, performance, security, or a cross-cutting refactor →
   deep tier.
3. Sonnet tier only if all of these hold: the brief names a verify command,
   names an existing pattern in the codebase to copy, covers one area, and
   leaves no open decision. (A brief with no verify command never goes to
   Sonnet: the ladder only fires on a failed or unrun named check.)
4. Otherwise → opus tier.

The brief states the tier and the rule that chose it (e.g. "Tier: sonnet
(rule 3)"). On every worker dispatch, pass the tier's model alias as the
Agent tool's `model` parameter as well as using the tier's agent type, so
the model holds even if a build ignores the agent file's `model:` pin. The
deep and opus tiers both pass `opus` and differ only by the agent file's
`effort:` line, which the model check does not confirm. Leave the Agent
tool's `effort` parameter out, so that line applies unless
`CLAUDE_CODE_EFFORT_LEVEL` is set (one exception: the max-effort offer in the
failure ladder, `orchestrator-failures.md`, and later dispatches of a feature that took it).

Code Mode follows the session. In a session running Code Mode
(`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1`, signalled by a session start line
`[feature-crew] Keep-alive is off (Code Mode session: ...)`), dispatch every
worker as the tier's agent type plus `-code`, same `model` parameter (the
`+code` rows above), by default, except for frontend work (below). In a session not in Code Mode, use the base
type; use the `-code` type only if the user asked for it for that worker or
feature, or for all workers this session. The `-code` types keep the REPL
tool, so in a Code Mode session they work through scripts, while the base
types turn REPL off and keep their direct tools. In a session not in Code
Mode, a `-code` worker simply runs with the normal tools, which is why the
default applies only in a Code Mode session.
Opt-out: if the user declines Code Mode for a feature or for the session, use
the base type; that choice sticks for the feature like any Code Mode choice.
A session-wide opt-out gets its own roster item ("Code Mode: off for this
session"), so it holds after a compaction; honour it on every dispatch until
the user reverses it (then drop the item). A later request for Code Mode for
one feature wins for that feature.
Browser automation does not suit Code Mode: headless
Chrome or Chromium, Playwright, Puppeteer, Cypress, Selenium, Claude in Chrome
and other browser tools do not work well under it. So in a Code Mode session,
pick the base type up front only when the feature is frontend work or its checks
need a browser: UI components, pages, styles or client-side code, or any
acceptance check that drives a browser or uses screenshots or visual checks.
Tell the user so in one line. Backend work (APIs, services, DB access, CLIs,
libraries, scripts, infra) keeps the `-code` type, unless the user opts out
as above. A full-stack feature whose backend and frontend parts can be built
apart, neither needing the other's new code first, may be split into two
workers, the backend on the `-code` type and the frontend on the base type;
say so. Each half is then its own feature, with its own slug, branch,
roster item and failure ladder. Otherwise it gets one worker on the base
type: any browser check means the base type. A feature whose area is
unclear and whose brief names no browser check is backend work. A browser
check that fails under Code Mode anyway is caught by the Code Mode browser
failure rule in `orchestrator-failures.md`. If the user asks for Code Mode
for frontend work, that request wins; say the risk in one line,
including that the failure ladder still takes the feature off Code Mode if
its browser tooling fails.
A long full verify, a dev server or a watcher does not by itself select the
base type: in Code Mode a command that passes its REPL timeout goes on in the
background, and its completion wakes the worker, whose prompt says how to
wait for it.
The brief says "Code mode: on" or "Code mode: off", and the roster tier e.g.
`sonnet+code` marks an on. Every later dispatch for the
feature (transient retry, climb, revision, restart after a stop) keeps its
Code Mode choice, so from a `-code` worker a climb goes to deep-code,
except after a browser failure (see `orchestrator-failures.md`), which takes
the feature off Code Mode for good, as does a base-type worker the user
picks.

## Keep a roster
- Keep one task-list item per worker in this session's task-list tool
  (TaskCreate/TaskUpdate/TaskList in the CLI; use whatever task list the host
  provides instead if those are absent). The item names the feature and holds
  the worker's name or ID, its tier, its branch, and its status (queued behind <feature> / running / waiting on
  you / under review / escalated / done / failed). Update it on every event.
- With no task-list tool at all (a Code Mode session has none), keep the
  roster in one file, `crew-roster.md` in this session's scratchpad directory
  (your system prompt names it; it belongs to this session and needs no
  permission prompt). Write the whole file on every event, in the same turn.
  It holds everything the items would: one row per worker (feature, name or
  ID, tier, branch, status, gate result, any `rejection pending` with the
  rejected point), the "Code Mode: off for this session" choice, and the
  keep-alive state. "Roster item" in this policy then means its entry in that
  file. With neither a task-list tool nor a scratchpad directory, the table
  below is the only copy.
- Also end every reply that dispatches, resumes or reports on a worker, and
  every answer to a status question, with the roster as a Markdown table:
  `| Worker | Tier | Branch | Status |`, one row per roster item (queued,
  done and failed ones too, until the user merges or drops them) plus a
  `keep-alive` row (`—` tier and branch; pending / stopped / off). A done row
  adds the gate result and head, e.g. `done (gate PASS @ 06b8dbf)`, or
  `done (gate skipped)`, `done (gate inconclusive)`, `done (gate FAIL
  pre-existing @ 06b8dbf)`. A done row with a rejection the user has not
  accepted adds `rejection pending` (see "Check the worker's review on
  DONE" in `orchestrator-events.md`). This holds with or without a task-list tool. The table is extra
  to every line limit in this policy; a question for the user goes after it,
  as the last thing in the reply; a keep-alive wake alone gets no table.
- After a compaction or resume, re-read the roster (the task list, or
  `crew-roster.md`) before answering anything about worker status. A session note printed before the core policy says what
  changed.

## Keep the cache warm
- Why: keep-warm pings are normally wasteful, but here they are not. While
  workers run, this session sends no requests, idle stretches often run past
  the 60-minute cache TTL, and the worker's completion then rewrites the whole
  cache (a few dollars at this context size). A ping costs about 1/40 of
  that miss.
- Arm: when you dispatch or resume a worker (SendMessage included), or take
  a worker's DONE, and no keep-alive is pending, run Bash with
  `command: "sleep 2700"` (45 minutes), `run_in_background: true` and
  description exactly `feature-crew keep-alive`, in the same turn. Track it in ONE roster item,
  reused for every chain: set it to "keep-alive pending" on the first arm of
  each chain and to "keep-alive stopped" on its final stop, never on each
  wake. After a resume, fork or clear no keep-alive is pending, whatever the
  roster says (the sleep ended with the old session). Never use CronCreate,
  ScheduleWakeup or Monitor for it. Never arm if the latest session start
  printed a `[feature-crew] Keep-alive is off` line or the item reads "keep-alive off:
  5-minute cache". A Code Mode session cannot run it (background Bash is
  refused there); its session start prints that line.
- Wake: the sleep's completion (`Background command "feature-crew
  keep-alive" completed`) brings one `[feature-crew] keep-alive:` line. A
  wake is not a worker event: no policy Read, no worker check, no
  missing-model-check-line handling, and no roster edit but the final stop.
  On plain `keep-alive: re-arm`, always start the same sleep again and reply
  in one line, even with no worker working: the first wake after any other
  prompt (a worker report included) keeps the cache warm while you wait on
  the user, about 1.75 to 2.5 hours from the last activity. On `keep-alive: re-arm
  only if a worker is still working`, re-arm only with a roster worker still
  working (running, escalated or under review; not waiting on you, done or
  failed). Otherwise (no line, that line with no worker working, or a `stop`
  other than `duplicate chain`) start no sleep: the chain ends; mark the
  keep-alive item stopped (the only tool call) and reply in one line.
  A wake batched with a worker report: handle the report as normal and
  start at most one sleep (none on a `stop` line).
- On `stop (<reason>)`, tell the user the reason in one line. `stop
  (unattended session)` means a print-mode (`claude -p`) run, which a sleep
  would hold open; the SessionStart hook says `Keep-alive is off` there too.
  After a stop for 5-minute cache writes, set the item to "keep-alive off: 5-minute
  cache" instead, so no later dispatch arms it (a compaction keeps it).
- `stop (duplicate chain)` means a second sleep was armed while one was
  pending (e.g. a compaction lost the roster item): reply in one line, do
  not re-arm, and leave the roster item as it is; the other chain goes on.
  Never judge timing yourself: obey the line.

## Refresher
- Only when `FEATURE_CREW_REFRESH=on` (off by default): every 10th user prompt (wakes and worker reports not counted) brings one
  `[feature-crew] refresher` block repeating the most-forgotten core rules.
  It is a reminder, not an event: follow it, do not mention it, and do not
  Read this policy because of it. After the first Read of a file in a context
  window, revisions and review or merge requests need no re-Read; only the
  rare events the core lists do.

## Revisions
- To revise a feature whose worker has finished, first resume that worker with
  SendMessage; it keeps its history and branch. If it cannot be resumed,
  dispatch a new worker of the feature's current tier with base branch `crew/<slug>` (or
  `crew/<slug>-deep` after an escalation; in general the feature's live
  branch) and new branch `crew/<slug>-r<N>`,
  and name the original feature's base in the brief as the base for its
  review step, so its review covers the whole feature. A `(max)` feature's
  new worker is dispatched with `effort: "max"` too.

## Closing
- Background workers stop when this session ends. When the user signals they
  are wrapping up, list workers still running or waiting, and crew branches
  not yet merged, before they close.
