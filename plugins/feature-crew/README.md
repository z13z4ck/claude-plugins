# feature-crew — one session as an orchestrator for background feature work

You talk to one Claude Code session. Ask it for features or revisions; it
hands each one to a background `feature-builder` subagent working on its own
git branch in its own worktree, and your conversation stays free. The main
session keeps a roster (shown as a Worker | Tier | Branch | Status table
after every worker event and status question), relays any worker's question to you, resumes that
worker with your answer, and tells you when each one is done.

No commands to learn. Install, enable in a project, and talk normally.

## Requirements

- **A git work tree.** Workers run in git worktrees; outside one the plugin
  stays inactive.
- **bash and git** for the SessionStart hook.
- **Python 3** for the model check. Without it there is no check, and the
  main session reports each worker's model as not confirmed.
- **Subagent spawning allowed** in the orchestrator session: workers are
  subagents and the advisor runs one level below them, so
  `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` must not be 1 (at 1 workers cannot
  reach the advisor and report `advisor: not consulted`).
- **Claude Code 2.1.292 or later (optional)** for the max-effort offer,
  which uses the Agent tool's `effort` parameter. On an older version the
  orchestrator says max is not available.
- **fable-advisor (optional)** for the advisor and its enforcement inside
  workers: 1.21.0 or later, so its worker hold and the worker prompt agree on
  how to treat advisor points; 1.14.0 is the oldest version that works. Every worker waits on an async verdict, and
  1.14.0 is the first version that waits with it and enforces the `-code`
  workers.
- **Code Mode (optional)**, for [Code Mode per worker](#code-mode-per-worker):
  - `CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1` in the `env` block of your user
    `settings.json` or in the shell that starts `claude` (project settings
    ignore it);
  - Claude Code 2.1.323 or later, on Opus 5.5, Sonnet 5.5, Haiku 5.5,
    Fable 5.2 or a later model;
  - not available in the VS Code panel, the Desktop app, cloud sessions or
    `claude -p`;
  - per-worker Code Mode was verified live on Claude Code 2.1.341, and long
    commands in the background on 2.1.355 (see [Code Mode per
    worker](#code-mode-per-worker)); on an older version a long verify may
    still be cut;
  - a Code Mode session has no task-list tool, so the roster is a file there;
  - the keep-alive is off in Code Mode sessions (see
    [Keep the cache warm](#keep-the-cache-warm)).
- **Windows** is not supported yet: it has not been tested in a live session.

## Components

| Component | Purpose |
|---|---|
| `agents/feature-builder.md` | The worker, opus tier (the default): `background: true`, `isolation: worktree`, `model: opus`, `effort: medium`, `disallowedTools: REPL` (Code Mode off). Branches as `crew/<slug>`, stays in its assigned files, plans a check per acceptance criterion before coding, consults `fable-advisor:advisor` itself when installed, runs its checks into a log outside the tree, commits, and ends with a fixed `DONE` or `NEEDS-ANSWER` block that carries `model:` and `advisor:` lines. It checks each advisor point against the code instead of just obeying it, and lists a rejected one under `open:`. |
| `agents/feature-builder-sonnet.md` | The sonnet tier: the same prompt at `model: sonnet`, `effort: medium`, for well-scoped briefs (see [Model routing](#model-routing)). |
| `agents/feature-builder-deep.md` | The deep tier: the same prompt at `model: opus`, `effort: xhigh`. Dispatched first for briefs with a deep trigger, and as the one climb when a sonnet- or opus-tier worker still fails its checks after one resume. Plugin agent files cannot share text, so the tiers are copies: keep all six worker files identical apart from `name`, `description`, `model`, `effort` and `disallowedTools` — `tests/run-tests.sh` fails if they drift. |
| `agents/feature-builder-code.md`, `-sonnet-code.md`, `-deep-code.md` | The Code Mode variants of the three tiers: the same prompt, model and effort, without `disallowedTools`, so in a Code Mode session they keep the REPL tool. Dispatched by default in a Code Mode session, except for frontend or browser-driven work, elsewhere only when you ask for Code Mode (see [Code Mode per worker](#code-mode-per-worker)). |
| `hooks/hooks.json` | A `SessionStart` hook, on every start source, that runs `bin/session-start.sh`, and a `UserPromptSubmit` hook that runs `bin/model-check.sh`. |
| `bin/model-check.py` (+ `model-check.sh`) | The model check. On a worker's completion notice it reads the worker's transcript, compares the models it ran on with the tier it was dispatched as, adds one `[feature-crew]` line for the main session, and appends a ledger row with the worker's token use. A completion that is only a `WAITING-ADVISOR <id>` line gets a "waiting on its advisor" line instead, with no check and no row, and a "likely stalled" line once that wait passes 30 minutes; a notification that says the worker "is waiting on its own background work" gets an "interim report" line, also with no check and no row (the final one is checked); it also finds waits by scanning the workers' transcripts for a final `WAITING-ADVISOR` row, and names the waiting worker when its advisor's completion arrives in the main session. On a keep-alive wake it adds the re-arm or stop line (see [Keep the cache warm](#keep-the-cache-warm)), and, with `FEATURE_CREW_REFRESH=on`, on every 10th user prompt the [Refresher](#refresher) block. Also a CLI (`--agent <id>`) the policy falls back to. Python 3, no dependencies, fail-open. |
| `bin/session-start.sh` | Injects `policy/orchestrator-core.md` and the absolute path of the `policy/` directory, with which of the full policy's files to read when, so the main session delegates instead of implementing, keeps a roster, and resumes workers with your answers. Adds a session note after `compact` (re-read the roster: the task list, or `crew-roster.md`), and after `resume`, `fork` or `clear` (earlier workers are gone or out of reach; here are the `crew/*` branches that exist, with their worktrees). Outside a git work tree it prints a one-line "inactive" note instead, since workers need worktrees. With `FEATURE_CREW_KEEPALIVE=off`, in an unattended session (`CLAUDE_CODE_SESSION_ATTENDED=0`) or in a Code Mode session (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE` set to 1, true, yes or on) it adds a line saying keep-alive is off (the Code Mode reason wins when several apply, since the orchestrator reads it to default workers to Code Mode). Bash and git only, no jq or Python. |
| `bin/crew-gate.sh` | The DONE gate. On a worker's DONE the main session runs `bash "<feature-crew root>/bin/crew-gate.sh" --branch <branch> --base <base> [--timeout <secs>] [--on-base] -- '<full verify command>'` (always one quoted argument: a command split into several arguments is refused, and an unquoted `a && b` would have the caller's shell run `b` outside the gate). It re-runs the brief's full verify command itself at the branch's committed head: in the worker's worktree, which must be clean (uncommitted or untracked-not-ignored files fail it, unrun) and at the branch head, or, with no worktree for the branch, in a temporary detached checkout under `${TMPDIR:-/tmp}/crew-gate/` that it removes after (reported as "fresh checkout", since installed dependencies are missing there). The command's output goes only to `/tmp/crew/<slug>/crew-gate.log`, under a `### crew-gate: @ <head> :: <command>` header; stdout is one line, `GATE: PASS <branch> @ <head>: exit 0 in 41s; files changed vs <base>: 5; log ...` or `GATE: FAIL ...` with the reason (exit code, timed out, uncommitted changes, worktree not at branch head, no such branch) and the last failure line of the output. Exit 0 on PASS, 1 on FAIL, 2 on a usage error. `--on-base` runs the command at the branch's fork point from the base instead (always a fresh checkout), to confirm a failure the worker calls pre-existing. Timeout 600s by default (`timeout`, else `gtimeout`, else a background job and a watchdog). Bash and git only. |
| `policy/orchestrator.md` | The full orchestrator rules, part 1: dispatching, tiers, Code Mode, roster, keep-alive, revisions. Edit these three files to change how the main session behaves; the tests fail if one passes 25,000 bytes. |
| `policy/orchestrator-events.md` | Part 2: worker reports, the gate, the advisor check, review and merge. |
| `policy/orchestrator-failures.md` | Part 3: the failure ladder and stopped workers. |
| `policy/orchestrator-core.md` | The compact core the hook injects on every start. Keep it in step with the full policy (the tests compare the tier tables). |
| `tests/run-tests.sh` | `bash tests/run-tests.sh` — exercises the hook against throwaway repos and checks the plugin files agree. |

## Install

```
/plugin marketplace add z13z4ck/claude-plugins   # once
/plugin install feature-crew@z13z4ck-plugins
```

Restart Claude Code after installing: hooks load at session start.

Workers run on Sonnet or Opus depending on the brief, never on Fable: Fable
is the advisor (`fable-advisor:advisor`) only and never builds code. If a
worker runs on another model than its tier's, the model check flags it
WORKER FELL BACK TO <model>.

**Enable it per project, not globally.** The policy turns every session where
it is active into an orchestrator. Either install with project scope, or set
`FEATURE_CREW=off` in your user `settings.json` `env` block and
`FEATURE_CREW=on` in the projects where you want it.

## How it behaves

- **You:** "Build the credit balance API and the Livewire balance screen."
- **Main session:** dispatches two workers (`crew/credit-api`,
  `crew/credit-ui`), replies in two lines, ends its turn. You keep talking.
- **A worker hits a product decision:** it commits, ends with `NEEDS-ANSWER`;
  the main session shows you the question and options. You answer; the main
  session resumes the same worker with `SendMessage`.
- **A worker finishes:** the gate re-runs the brief's full verify command, then
  you get branch, files changed, the gate result, what the worker reports it ran, its advisor verdict, and open items. A point of the advisor's that the
  worker rejected is quoted to you word for word, with whether the main
  session agrees with its evidence.
- **With `fable-advisor` installed, workers consult it themselves:** before
  design decisions their brief doesn't settle, after two failed fixes, and
  for a verification review of their own diff when it touches 4+ files. They
  are the only ones who can — the advisor reads files by path, and the
  branch's files exist only in the worker's worktree. The main session checks
  each 4+-file DONE for a Fable verdict and runs the review itself, against
  the worker's worktree, if it is missing, degraded or unaddressed (a
  negative point that is neither fixed, rejected nor listed as open). A worker
  waiting for a verdict may end its turn with `WAITING-ADVISOR <id>`; the
  main session leaves it running and says at most one line.
- **A worker's checks fail (or a named verify command wasn't run):** the main session resumes it
  once with the failure, then climbs once to the deep tier (from sonnet or
  opus), then asks you (see below).
- **Revisions:** the main session resumes the original worker, or starts a new
  one from that feature's branch.
- **Merging:** never automatic. Ask the main session to review a branch; it
  won't call a branch ready while an advisor review it qualifies for is
  missing or negative, nor, when a worker rejected an advisor point, until
  you accept the rejection.
- **Resuming the session later:** workers from the old conversation are gone.
  The session note lists the `crew/*` branches that exist, and the main
  session offers to continue unfinished ones from their branches.

## Model routing

From 0.5.0 each feature goes to one of three workers that run the same
prompt: Sonnet for well-scoped, spec-driven work; Opus at `medium` when
unsure; Opus at `xhigh` (the deep tier) for migrations, major refactors and
architecture. From 0.6.0 no worker runs on Fable: Fable is the advisor only.
From 0.10.0 each tier also has a Code Mode variant; from 0.11.0 it is the
default in a Code Mode session (from 0.14.0 for backend work only) and used elsewhere only on request (see
[Code Mode per worker](#code-mode-per-worker)).

| Tier | Agent | Model, effort |
|---|---|---|
| sonnet | `feature-builder-sonnet` | Sonnet, `medium` |
| opus | `feature-builder` | Opus, `medium` |
| deep | `feature-builder-deep` | Opus, `xhigh` |

The main session picks the tier by four ordered rules; the first that
matches decides, and the brief says which rule chose it:

1. You named a model or tier for the feature. A model with no tier
   (Haiku, a pinned version) maps to the nearest tier, and the main session
   tells you which, or it asks. Asking for Fable gets the deep tier, and
   the main session tells you that Fable is the advisor only.
2. A deep trigger: a migration, a schema or data model, concurrency,
   performance, security, or a cross-cutting refactor → deep.
3. Sonnet only if the brief names a verify command, names an existing
   pattern to copy, covers one area and leaves no open decision.
4. Otherwise → opus.

Every dispatch also passes the tier's model alias as the Agent `model`
parameter, so the model holds even if a build ignores the agent file's pin.
The alias cannot carry effort, though: the deep and opus tiers both pass
`opus` and differ only by the agent file's `effort:` line, which the model
check does not confirm (it checks the model, not the effort). Dispatches
pass no `effort` parameter, so the file's level holds unless
`CLAUDE_CODE_EFFORT_LEVEL` is set; the one exception is the max-effort offer
under the escalation ladder.

- **Model check.** A worker's own `model:` line is informational. When a
  worker's completion reaches the main session, the `UserPromptSubmit` hook
  `bin/model-check.py` reads the worker's transcript
  (`<session>/subagents/agent-<id>.jsonl`), takes the requested tier from
  the agent type of the main session's Agent call (or the transcript's
  `.meta.json`), and the models from the worker's assistant rows (skipping
  `<synthetic>`). Its verdict reaches the main session as one line: **as
  chosen** (every model matches the tier's model), **FELL BACK** (any model does not,
  mixed runs included; the main session labels the worker **WORKER FELL BACK
  TO <model>**, and if it also failed, asks you instead of escalating), or **could not be
  confirmed** (either side unreadable; no ladder change). It parses both
  completion forms seen in practice, a `<task-notification>` and a subagent
  hand-back, and ignores agents that are not feature-crew workers. If no
  line arrives, the main session runs `bin/model-check.sh --agent <id>`
  itself.
- **Ledger.** Each check appends a row to
  `<config dir>/feature-crew/ledger/<session_id>.jsonl` (`CLAUDE_CONFIG_DIR`
  honoured): agent id and type, description, requested tier, actual models,
  verdict, usage (input, output, cache read and cache write tokens, summed
  once per `message.id`) and the time of the worker's last reply. The same
  finished run is recorded once even if both completion forms and the CLI
  see it. Usage is cumulative over a worker's whole transcript, and each
  NEEDS-ANSWER or resume adds a row, so use the last row per `agent_id`;
  advisor consultations inside the worker are not counted.
  There is no costs command or price table: the ledger is raw data.

## Code Mode per worker

Claude Code's Code Mode is turned on per session with
`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1`, set in the `env` block of your user
`settings.json` or in the shell that starts `claude` (project settings
ignore it; see [Requirements](#requirements) for versions, models and where
it is unavailable). In it the model works through a JavaScript `REPL`, and
every other tool is called from scripts.

From 0.10.0 Code Mode is chosen per worker. From 0.11.0 it is **on by
default in a Code Mode session** and **off by default elsewhere**. From
0.14.0 a Code Mode session routes each feature by area: **backend work**
(APIs, services, DB access, CLIs, libraries, scripts, infra) gets the
`-code` agent, and **frontend or browser-driven work** gets the base agent
with its direct tools, because Code Mode does not work well with headless
Chrome, Playwright, Puppeteer, Claude in Chrome and similar browser
automation. Backend work gets Code Mode only when the orchestrator session
itself runs in Code Mode; in a session without it every feature gets the
base agent unless you ask. The
three tier agents carry `disallowedTools: REPL`, so even in a Code Mode
session they get the normal direct tools (Agent, Bash, Edit, Read, Write,
...). Each tier has a Code Mode variant that keeps REPL:

| Tier | Agent | Model, effort |
|---|---|---|
| sonnet+code | `feature-builder-sonnet-code` | Sonnet, `medium` |
| opus+code | `feature-builder-code` | Opus, `medium` |
| deep+code | `feature-builder-deep-code` | Opus, `xhigh` |

- **In a Code Mode session.** The session start prints a `Keep-alive is off
  (Code Mode session: ...)` line; after it the main session picks the tier as
  usual and, for backend work, dispatches that tier's `-code` agent with the
  same `model` parameter. To opt out, say so for a feature ("no Code Mode for this one")
  or for the session; the choice sticks for that feature.
- **Frontend and browser work (from 0.14.0).** In a Code Mode session the
  orchestrator picks the base agent up front for frontend work (UI
  components, pages, styles, client-side code) and for any feature whose
  acceptance checks use headless Chrome or Chromium, Playwright,
  Puppeteer, Cypress, Selenium, Claude in Chrome or other browser tools, or
  screenshots and visual checks, and tells you so in one line. A
  full-stack feature whose backend and frontend parts can be built apart
  may be split into two workers (backend on `-code`, frontend on the base
  agent), each then its own feature; otherwise it gets one base-agent
  worker, since any browser check needs the base agent. A feature of
  unclear area whose brief names no browser check counts as backend work.
  Ask for Code Mode on a frontend feature and you get it, with a one-line
  note of the risk; a browser failure still takes it off Code Mode.
- **Asking for it elsewhere.** In a session without Code Mode the base tiers
  are used; say so when you hand over the feature ("use Code Mode for this
  one") or for the session ("Code Mode for all workers") to get the `-code`
  agent.
- **Brief and roster.** The brief says `Code mode: on` or
  `Code mode: off`, and the roster shows the tier as e.g. `sonnet+code`.
  A retry, the climb (to `feature-builder-deep-code`), a revision or a
  restart after a stop keeps the feature's choice. A session-wide opt-out
  gets its own roster item so it survives a compaction.
- **Roster file (from 0.18.0).** A Code Mode session has no task-list tool,
  so the main session keeps the roster in `crew-roster.md` in its scratchpad
  directory: workers, tiers, branches, status, pending rejections, a
  session-wide Code Mode opt-out and the keep-alive state. It rewrites the
  file on every event and re-reads it after a compaction. With neither a
  task-list tool nor a scratchpad, the table in its replies is the only copy.
  Sessions with a task-list tool work as before.
- **Only in a Code Mode session.** A `-code` worker in a session without
  Code Mode simply runs with the normal tools, like its base tier, which is
  why the default follows the session.
- **Hooks see script calls.** Every tool call made from a script reaches
  hooks under its real name, so ponytail and fable-advisor work unchanged.
  fable-advisor 1.14.0 and later name the `-code` workers in their default
  worker list and enforce them like the base tiers; on older versions add
  the `-code` names to `FABLE_ADVISOR_SUBAGENTS`. Waiting for the advisor's
  verdict works the same in both modes (see
  [Limits](#limits-from-the-claude-code-docs)).
- **Long verify commands (from 0.18.0).** A long full verify, a dev server
  or a watcher no longer sends a feature to the base agent. A command a
  `-code` worker starts from the REPL with `.timeout(<ms>)` is not killed
  when that passes: it goes on in the background, and a notification with its
  exit code reaches the worker (a command that starts with `sleep` is the
  exception and is stopped). The worker waits for that notification, never
  starts the command twice, reports only once the commands it needs have
  ended, and stops dev servers before it reports. A shell-level `timeout`
  still kills. If a `-code` worker's full verify still ends unrun or cut by a
  timeout, the main session resumes it once with that advice, then asks you
  (a base-agent worker is one option); it never climbs a tier for a timeout.
- **Interim reports (from 0.18.0).** A worker that ends its turn while a
  command it started still runs sends its report at once, marked by Claude
  Code as waiting on its own background work. The model-check hook says so in
  one line, and the main session waits: no gate, no relay, no ladder; if the
  report carries a DONE or a question it tells you in one line that the final
  report is pending. The final notification, once that work ends, is handled as usual. If a worker
  stays interim, ask for its status and the main session can resume it to
  stop what is left running; its next report then counts as final.
- **Browser failures.** From 0.14.0 a feature's first `-code` worker
  whose browser check could not run, or failed, because the browser
  tooling did not work under Code Mode (for example it could not launch
  headless Chrome from the REPL) is not resumed in Code Mode or climbed to
  deep-code: the orchestrator re-dispatches the same tier's base type with
  the same brief (branch `crew/<slug>-r<N>`), tells you Code Mode was dropped
  for that worker, and counts that as the feature's one ladder step; the
  feature then stays off Code Mode. A browser check such a worker reports as
  blocked or not run, even as a question to you, goes the same way. A browser
  failure from a later `-code` worker goes to you. Other failures climb to
  deep-code as before.
- **What was checked on 2.1.355.** Probed live (2026-12-22, in a main
  session and a Sonnet `-code` worker): a command past its REPL timeout goes
  on in the background and reports its exit code, an 11-minute command
  included; a dev server started that way serves later commands; the interim
  and final notifications; no task-list tool; a script's output is cut at
  about 30,000 characters per part. Not checked live: the 0.18.0 policy and
  worker prompt themselves, which have only been through the test suite; whether a worker's
  running advisor also marks its report as interim; a hand-back arriving
  beside an interim notification; and `TaskStop` from a worker's REPL.
- **No keep-alive.** `run_in_background` is refused inside the REPL and a
  `sleep` past its timeout is stopped, so the keep-alive sleep cannot run in a Code Mode orchestrator session (see
  [Keep the cache warm](#keep-the-cache-warm)).

## Quality and escalation

feature-crew 0.4 tied every claim of "done" to a check; 0.5.0 keeps that
and spends the top tier only where the brief calls for it; 0.6.0 keeps Fable
for the advisor alone.

- **Run the orchestrator session on Opus at `medium` or `high`, not on
  Fable.** The main session runs on every turn and mostly routes and
  relays, so it has to stay responsive while workers report in. Fable's
  judgment already reaches the work through the advisor: workers consult it
  before decisions and before DONE, and the main session dispatches it for
  fallback reviews and for brief decisions you haven't made.
- **Verify-first briefs.** Each brief gives the worker ownership of the
  relevant test files and names the verify command(s) for the acceptance
  criteria, or says none exist. The worker plans a check per criterion
  before coding, runs the verify commands once as a baseline, runs each new
  check once before the change as a `red` run that must fail, writes check
  output under a `### crew-verify: <run> @ <commit>[ dirty] :: <command>`
  header per run (`baseline`, `red` or `post-change`)
  to `crew-verify.log` in a per-feature folder under `/tmp` (outside the
  repository; the worker prompt names it), and hands that log to
  the advisor with its review diff. Its
  `verified:` line maps each criterion to evidence or to
  `not verified: <why>` — an honest answer when no meaningful check exists.
  On every DONE whose brief named a full verify command, the main session
  runs `bin/crew-gate.sh` (since 0.15.0): the gate re-runs that command
  itself at the branch's committed head and prints one `GATE: PASS` or
  `GATE: FAIL` line, so the DONE is judged by a run the orchestrator made,
  not by the worker's word or a header in its log. A `GATE: FAIL` (failing
  or timed-out run, uncommitted changes, worktree not at the branch head)
  goes to the escalation ladder with the gate line and log tail as
  evidence (uncommitted changes and the like get one resume, never a
  climb, and a gate timeout gets one resume, then the user); a failure the worker calls pre-existing is confirmed by a second
  gate run with `--on-base`. The report then says `gate re-ran <command>:
  PASS` and the roster row `done (gate PASS @ <head>)`. The gate is skipped,
  and the report says `gate skipped: <why>`, when the brief named no full
  verify command, the full verify runs over ~8 minutes or needs a
  long-running dev server or watcher (a slower suite would not finish
  inside the gate's 540-second call), or it is a browser check; then the
  main session greps the log's headers as before, and headers with no
  `post-change` run of a named full verify command make it an unverified
  DONE. Workers commit everything before their final full run, since the
  gate tests the committed head.
- **Grounded briefs.** Before writing briefs the main session scans the code
  once (one batched Grep/Glob/Read round) for the owned files, a pattern to
  copy and the verify commands, and marks sibling callers in or out of
  scope. A feature that needs another's code is queued until that one's
  DONE (and, if it rejected an advisor point, until you accept that), then
  bases on the branch it names.
- **Escalation ladder.** When a verify command the brief named (the full
  one) was not run or failed, or the worker errors: (1) the main session
  resumes that worker once with the failure evidence; (2) if it fails again
  and it was a sonnet- or opus-tier worker, it climbs once: a fresh
  `feature-builder-deep` (Opus, `xhigh`) from `crew/<slug>` on
  `crew/<slug>-deep` with the original brief plus what was tried. A
  deep-tier worker does not climb (the same model and effort would only be
  a retry); (3) the main session stops and asks you, offering a fresh
  deep-tier worker at `max` effort as one option after a deep-tier failure
  (if you pick it, it dispatches `feature-builder-deep`, or
  `feature-builder-deep-code` for a `-code` worker, with `effort: "max"` on
  the Agent call; that needs Claude Code 2.1.292 or later, and the offer is
  not made while `CLAUDE_CODE_EFFORT_LEVEL`, which takes precedence, is
  set; that worker gets `crew/<slug>-r<N>` from the feature's live branch
  and the climb's brief, and if it fails too, the main session stops and
  asks you, with no further resume or dispatch). A
  worker that fell back but passed its checks
  is reported with the label, not stopped. Steps 1 and 2
  happen without asking; at most one model climb happens per feature.
  Failures already present on the base branch that the brief didn't ask
  the worker to fix, or blocked by a missing tool, dependency or credential,
  are reported to you with the DONE instead of escalated. If the requested
  model is unavailable (access, consent, billing, auth) or the model check
  says the worker fell back, the main session asks you instead of
  escalating onto the same unavailable model. A rate-limit or overload
  error gets exactly one retry of the same worker and brief, then comes to
  you. A `-deep`
  branch is reviewed against the feature's original base, so the advisor
  sees the whole feature, not just the fix.
- **Token discipline (0.4.1).** In one measured 0.4.0 run the worker was
  about 60% of spend and the four advisor consultations inside it about
  36%, each re-reading the same files; the worker also pulled 800+ test
  results into its context. Since 0.4.1 a worker has a budget of two
  planned consultations: one on the design, only when the brief leaves a
  decision open, and one verification review of the final diff; mid-way
  only after two failed attempts at the same bug or an unexplained test
  failure. The review diff is written with `git diff -U25 <base>...HEAD` and
  the advisor starts from it, reads only the verify log's run headers and
  tail (or a grep of it for failures), and opens other files only where the
  diff lacks context. A re-review after a behaviour-changing fix, and a
  review after the worker is resumed following one, gets only the fix diff
  (`<reviewed-commit>..HEAD`); a worker that cannot name the reviewed commit
  sends the full diff instead. While iterating the worker runs only the
  affected tests with a failures-only reporter (each brief names that quiet
  command next to the full one where the project allows it); the full suite
  runs as the baseline and once more at the end. The worker reads only the
  tail of its verify log or a grep of it for failures. Pairs with fable-advisor
  1.10.3, which stops nudging workers mid-build and accepts a fix-diff
  review in its worker hold.

## Keep the cache warm

While workers run, the main session sends no requests, so its 1-hour prompt
cache expires during long runs and the worker's completion pays a full cache
rewrite (about $3.6-6 at 150-300k tokens of context). A keep-alive ping costs
about $0.1, roughly 1/40 of that. So when the orchestrator dispatches or
resumes a worker it starts a one-shot background `sleep 2700` (45 minutes)
described `feature-crew keep-alive`, and it arms one after a worker's DONE
too if none is pending. When the sleep finishes, the session wakes and
re-arms it in one line. The first wake after any other prompt (yours or a
worker report) re-arms unconditionally, so the cache stays warm for about
1.75 to 2.5 hours after the last activity while the orchestrator waits on you
(the second wake, about 90 minutes after the arm, ends the chain, then the
60-minute TTL runs out). Later wakes re-arm only while
a worker is still working (running, escalated or under review), and
otherwise let the chain end.
The model-check hook adds `[feature-crew] keep-alive: re-arm` (wake 1),
`... re-arm only if a worker is still working` (wake 2 on) or
`... stop (<reason>)` to each wake, and says stop when:

- the session's last cache write was 5-minute only (every 45-minute ping
  would then be a full miss; the orchestrator tells you once and marks the
  roster item off for the rest of the session);
- 8 keep-alive wakes came in a row (about 6 hours) with no other prompt
  (any other prompt resets the count, kept in
  `<config dir>/feature-crew/ledger/<session_id>.keepalive`);
- a wake comes under 40 minutes after the last one, so a second chain is
  running: only that wake says `stop (duplicate chain)`, and the first chain
  goes on;
- `FEATURE_CREW_KEEPALIVE=off` is set. The SessionStart hook then also says
  keep-alive is off, so the orchestrator never arms it;
- the session is unattended (`CLAUDE_CODE_SESSION_ATTENDED=0`, as print
  mode `claude -p` sets it): print mode stays open until a background sleep
  exits, so each wake would hold a headless run open for 45 minutes. The
  SessionStart hook says keep-alive is off there too. An unset or other
  value counts as attended.

In a Code Mode session (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE` set to 1, true,
yes or on, any case) the SessionStart hook says `Keep-alive is off (Code Mode
session: background Bash is unavailable)`, so the orchestrator never arms
it: `run_in_background` is refused inside the REPL, and a `sleep` that passes
its timeout there is stopped, unlike other commands, which go on in the
background.

If the hook cannot tell (no transcript, a parse error) it says re-arm. In
auto mode the sleep needs no permission; other permission modes may prompt
for it, so allowlist `Bash(sleep 2700)` to keep wakes silent.

Leaving for longer: if you will be away more than about 2 hours, run
`/compact` yourself while the cache is still warm (within an hour of your
last message), so your next prompt rewrites a small summary instead of the
whole cold context. The plugin cannot trigger compaction itself.

## Refresher

Reading the full policy adds roughly 11k tokens (three files, about 45 KB in all, estimated at 4 bytes
a token), which brings the next
compaction (and a full cache rebuild) closer. So the orchestrator Reads each file
only when it is first needed after a start, compaction, resume or clear and again only for the rare
events, and the model-check hook adds a short fixed refresher of the
most-forgotten core rules (delegate, never merge or push unasked, what a
DONE needs, quote the advisor lines word for word, relay NEEDS-ANSWER
verbatim, when to Read which policy file) to
every 10th user prompt when `FEATURE_CREW_REFRESH=on`. Since 0.13.0 it is off by default: the core policy is re-injected after compaction and current models keep rules stated once. Keep-alive wakes, task notifications and worker
reports neither count nor get it. The block is byte-identical every time
and appended to the conversation, so the cached prompt prefix is untouched.
The count is kept in the same `.keepalive` state file, so with the refresher on every session
with the plugin on writes one (a few bytes; nothing prunes the ledger
folder); outside a git work tree no block is added. `FEATURE_CREW_REFRESH=on` turns it on.

## Limits (from the Claude Code docs)

- Hook output added to context is capped at 10,000 characters; longer stdout
  is saved to a file and only a 2,000-character preview reaches the model.
  The full policy is about 45 KB, so the hook prints a compact core
  (`policy/orchestrator-core.md`: delegation and briefs, tier table and
  rules, roster, one line per worker event, triggers for the rare events,
  the merge rule and the advisor check on DONE) and the absolute path of the
  `policy/` directory. The core tells the orchestrator to Read
  `orchestrator.md` before the first dispatch or revision and
  `orchestrator-events.md` before the first worker event, review or merge
  request after every start, compaction, resume or clear, and
  `orchestrator-failures.md` each time before it acts on a failure or another
  rare event. The root line
  and any session note come before the core, so a cut would drop the core's
  tail before the note. Every start source stays under 8,000 bytes, with at
  least 500 to spare even for a 200-character plugin path: the branch list
  after a resume is capped at 25 lines and 720 bytes (from 0.10.0; 1,500
  before), so it shows fewer long branches and ends with a line pointing to
  `git branch --list 'crew/*'`; subjects are cut to 72 bytes without
  splitting a UTF-8 character (pure bash, any locale).
- In Code Mode, what a script returns is shown at most about 30,000
  characters per part, with the middle cut. Each policy file therefore stays
  at or under 25,000 bytes, and the core says to return each as its own key.

- Up to 20 subagents run at once per session by default
  (`CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS`).
- Background workers stop when the main session ends. Close it only after the
  roster is clear.
- Workers can't ask you questions directly (`AskUserQuestion` is removed from
  subagents); the `NEEDS-ANSWER` → `SendMessage` loop replaces it.
- Workers' permission prompts appear in the main session. Pre-allow your test
  and build commands in `permissions.allow` to keep them rare. Plugin agents
  ignore `permissionMode`, so this can't be set from the plugin.
- With `fable-advisor` 1.8.0 or later, workers are enforced by its hooks:
  each `feature-builder` gets the worker policy at start, a nudge at 4 files
  edited since its last consultation (none since fable-advisor 1.10.3, which
  keeps the count but no longer nudges workers), and one hold if it tries to
  finish 4+ unreviewed files. `feature-builder-deep` is enforced the same way from
  fable-advisor 1.10.2, `feature-builder-sonnet` from 1.11.0 and the three
  `-code` workers from 1.14.0; on older
  versions add them to `FABLE_ADVISOR_SUBAGENTS`. From feature-crew 0.6.2 use
  fable-advisor 1.11.2 or later: older versions tell workers to write their
  review diff and verify log into the git dir, which contradicts the worker
  prompt. From feature-crew 0.10.0 use 1.14.0 or later, whose worker policy
  carries the same `WAITING-ADVISOR` text. Versions before 1.8.0 don't enforce inside
  workers, so there the worker consults on instruction only. Either way the
  main session checks every 4+-file DONE for a verdict.
  Dispatching a brief does not need a consultation first unless the brief
  makes an architectural, data-model, interface or dependency decision you
  have not made.
- Every Agent dispatch inside a worker returns `async_launched`, in either
  mode: the advisor's verdict arrives later as a task-notification that
  wakes the worker (seen live on Claude Code 2.1.341; polling never
  delivered one). A worker that needs the verdict before going on ends its
  turn with the single line `WAITING-ADVISOR <agentId>` and carries on when
  the notification wakes it; it never reports DONE or NEEDS-ANSWER, or acts
  on a consultation, before the verdict arrives, and an advisor that ends
  without one counts as not consulted. Seen live on Claude Code 2.1.341 with
  fable-advisor 1.14.0: a worker that ended its turn with `WAITING-ADVISOR`
  passed fable-advisor's finish hold, its worktree survived, the verdict
  woke it and its later rows landed in the same `agent-<id>.jsonl`, and the
  main session got no notification for the waiting stop, only the final
  DONE. If such a notification does arrive, the main session treats it as
  a completion: the model-check hook adds a "waiting on its advisor" line
  instead of a model check, and it is not a worker event or a missing
  report (no resume, no ladder, roster unchanged). The hook records each
  wait in a per-worker file under `<config dir>/feature-crew/ledger/`
  (`<session_id>.wait-<agent id>.json`) and clears it on the worker's next
  report. Once a wait passes 30 minutes (fable-advisor's pending-consultation
  expiry too), any prompt, a keep-alive wake included, gets one
  `[feature-crew] worker <name> has waited <N> min for advisor verdict <id>:
  likely stalled` line, at most once per 30 minutes per wait, and the main
  session offers you to resume the worker as `advisor: not consulted` (it
  uses the verdict if it still arrives before the report) or to stop it.
  The record is a file, so it survives a compaction. With no prompt at all
  (keep-alive off, nobody typing) the line waits for your next prompt.
  The verdict wakes the worker, not the main session, so before warning the
  hook checks the worker's own transcript (`agent-<id>.jsonl`): if it was
  written more than 60 seconds after the wait began, the worker woke and is
  working, and the record is dropped with no line (a woken worker writes to
  that same file, confirmed live). A record older than 2 hours is dropped
  once it has been warned about, so a stopped or orphaned worker stops
  repeating; one never warned about warns once first, then is dropped.
  Since the waiting stop itself sends no notification (seen on 2.1.341),
  the hook also finds waits on its own: on every prompt it stats this
  session's subagent transcripts (`<session>/subagents/agent-<id>.jsonl`)
  and, for feature-crew workers (type from the `.meta.json`, else the row's
  `attributionAgent`) whose file is at least 30 minutes old, reads the last
  64 KB: a final user or assistant row that is a text-only assistant row
  with a `WAITING-ADVISOR <id>` line and no DONE or NEEDS-ANSWER block (the
  notification path's rule) is a wait, aged by the file's mtime (any later
  user or assistant row means it is no longer waiting). Each prompt looks
  at the 40 newest subagent transcripts that are at least 30 minutes old
  (advisors' included, so 40 newer idle subagents could hide an older
  wait), reading the `.meta.json` and, for a worker, the tail. Both sources
  feed the same per-worker record, so the warning rules above hold for
  either; a wait dropped at 2 hours stays dropped unless a later
  `WAITING-ADVISOR` row starts a new one. A worker you stopped while it
  waited, or one from before a resume, can still get the line (at most
  three times); the line itself, and the full policy, tell the main session
  to ignore it unless the roster shows that worker still working. The same
  scan, at any age, links a
  completion that arrives here for the advisor a worker waits on to that
  worker: the hook adds `[feature-crew] agent <id> is the advisor that
  worker <name> (agent <id>) waits on`, so the main session can forward
  it. Verified with fixtures and against the live transcript of the
  re-probe, whose final worker row was the assistant text
  `WAITING-ADVISOR a3bb0b7794e032182`. fable-advisor 1.14.0 and
  later wait for the verdict too, rather than counting the dispatch. Workers
  never set `run_in_background: true` on an Agent call: that completion
  notice goes to the main session, never to the worker, and from
  fable-advisor 1.10.0 its hooks deny it. If a notice for an agent the main
  session did not dispatch reaches it, it forwards it only to the worker
  that said `WAITING-ADVISOR <that id>`.
- A worker you stop cannot be resumed. The main session saves all of its
  uncommitted work, new and binary files included, as a patch and offers a
  new worker on `crew/<slug>-r<N>` that applies it.
- Workers reach the advisor as a nested subagent (worker = layer 1, advisor =
  layer 2). `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH=1` turns that off; workers
  then report `advisor: not consulted` and the main session reviews instead.
- **A worker may reject an advisor point, visibly.** It checks each point
  against the code, fixes the ones that hold (a point it cannot disprove
  counts as holding), and lists each other one under `open:` as
  `rejected: <point> — <evidence>`, the evidence being a file:line or a
  check's output; the `advisor:` line then ends `rejected: <count>, see
  open`. A rejected point never counts as fixed: the main session quotes it
  to you word for word, checks the evidence against the branch and says
  whether it agrees. A rejection alone needs no fallback review, but the
  branch is not ready to merge until you accept the rejection. If the point
  does hold, the main session offers to resume the worker to fix it. Until
  you accept, the roster row says `rejection pending` and features queued
  behind that branch stay held. A DONE with fewer `rejected:` entries than
  its `advisor:` line counts gets the fallback review.
- The main session checks the worker's review on every 4+-file DONE, but on
  smaller changes it only catches a skipped design consultation when the
  DONE names a migration, schema, new dependency or public interface.
- Revision branches (`crew/<slug>-r<N>`) are reviewed against the original
  feature's base before merge, so a chain of small revisions can't add up to
  an unreviewed large change.
- Workers are branched from the default branch, not the main session's HEAD,
  unless you set `worktree.baseRef` to `"head"` in settings. The policy has
  the main session state the base branch in every brief either way.
- Worktrees need git. Outside a git work tree the plugin stays inactive.
- Every worker draws on your plan's usage; N workers use it roughly N times as
  fast. From 0.6.0 no worker runs on Fable; deep-tier work and the one
  climb run on Opus at `xhigh`, and Fable is spent only on advisor
  consultations. The ledger records each worker's own tokens (not the advisor
  consultations it ran, which have their own transcripts).
  To change a tier's model or effort, edit `model:` and `effort:` in its
  agent file and its `-code` copy, and the alias tables in `policy/orchestrator.md` and
  `policy/orchestrator-core.md` together: the
  model check compares the models run against the tier's model in
  `bin/model-check.py` (`TIERS`), so update it too, or a tier pointed at
  another model reads as fell back. Do not point a worker tier at Fable.

## Housekeeping

Tested on Claude Code 2.1.310: a worker that made changes leaves its worktree
under `.claude/worktrees/agent-*` (checked out on its `crew/*` branch). Claude
Code also starts each worker on a `worktree-agent-*` branch; from 0.3.3 the
worker deletes that branch itself with `git branch -d` once it has switched
to `crew/*`, and says so under `open:` if git refuses. Workers from 0.3.2 and
earlier leave it behind.

- Add `.claude/worktrees/` to `.gitignore` so the main checkout stays clean.
- After merging or discarding a crew branch, remove its worktree and any
  leftover `worktree-agent-*` branch:

  ```bash
  git worktree list                       # find the agent-* path for the branch
  git worktree remove .claude/worktrees/agent-<id>
  git branch -d worktree-agent-<id>       # from the default branch, if it is still there
  ```

## Turn it off

`FEATURE_CREW=off` in the environment silences the policy hook and the
model check; the worker agents stay available for explicit use.
`FEATURE_CREW_KEEPALIVE=off` turns off only the keep-alive sleep, and
`FEATURE_CREW_REFRESH=on` turns the refresher on (off by default).

## Changelog

- **0.18.0** — Code Mode as it behaves on Claude Code 2.1.355. (1) The full policy, 41.5 KB in one file, is split in three (`orchestrator.md`, `orchestrator-events.md`, `orchestrator-failures.md`, each at most 25,000 bytes, tested), because a Code Mode script shows at most about 30,000 characters of each value it returns, so one Read lost most of the gate rules and the start of the failure ladder; the core says which file to read when, and to return each as its own key. (2) A Code Mode session has no task-list tool, so the roster lives in `crew-roster.md` in the session's scratchpad directory and is re-read after a compaction. (3) A long full verify, a dev server or a watcher no longer selects the base agent: a REPL command that passes its timeout goes on in the background, and the worker prompt says how to wait for it. The ladder's Code Mode rule is now about browser failures only; a `-code` worker's cut or unrun verify gets one resume, then the user, never a climb. Frontend and browser work still goes to the base agents. (4) A report from a worker that is still waiting on its own background work gets an "interim report" line from the model-check hook, with no model check and no ledger row, and is not handled as a worker event; the final one is. The Claude Code behaviour was probed live on 2.1.355; the new policy and worker prompt text has not been run live.
- **0.17.0** — Workers check each advisor point instead of fixing whatever it flags. A worker fixes the points that hold (one it cannot disprove counts as holding) and lists each other one under `open:` as `rejected: <point> — <evidence>`; the `advisor:` line gains `[— rejected: <count>, see open]`. The orchestrator quotes each rejection word for word, checks its evidence against the branch, says whether it agrees, and does not call the branch ready to merge until you accept it; a rejected point never counts as fixed, and a negative point that is neither fixed, rejected nor open still gets the fallback review. While a rejection is pending the roster row says so and queued dependent features are held; a short `rejected:` count gets the fallback review. Why: Anthropic's Opus 5.6 guidance notes that the model can take another agent's warning as a rule. Also, the max-effort worker offered after a deep-tier failure now has a stated branch (`crew/<slug>-r<N>` from the live branch), brief (the climb's) and stop (if it fails too, ask you).
- **0.16.0** — The max-effort offer passes `effort: "max"` on the Agent call. After a deep-tier failure, picking the offer dispatches a fresh `feature-builder-deep` (or `-deep-code` for a `-code` worker) with `model: "opus"` and `effort: "max"`; no agent file is edited, and nothing needs reverting or a restart. It needs Claude Code 2.1.292 or later (on older versions the orchestrator says max is not available), and `CLAUDE_CODE_EFFORT_LEVEL` takes precedence over the parameter, so the offer is not made while it is set. Every other dispatch leaves the parameter out and runs at the level in its agent file, unless that variable is set.
- **0.15.0** — A deterministic DONE gate. New `bin/crew-gate.sh` (bash and git only): on every DONE whose brief named a full verify command, the orchestrator re-runs that command itself at the branch's committed head, in the worker's worktree or a temporary fresh checkout, with a timeout, and gets one `GATE: PASS` / `GATE: FAIL` line (exit code or timeout, uncommitted changes, worktree not at the branch head, no such branch; the changed-file count for the advisor's four-file rule; the log path and last failure line). The command's output goes only to `/tmp/crew/<slug>/crew-gate.log`. `GATE: FAIL` goes to the failure ladder; uncommitted changes, a worktree not at the branch head, no such branch and a gate timeout get one resume of the worker, then the user, never a climb; a failure the worker calls pre-existing is confirmed with `--on-base`. The report now says "gate re-ran <command>: PASS" instead of "reported", and the roster row `done (gate PASS @ <head>)`. The gate is skipped (and the report says so) when the brief names no full verify command, the verify runs over ~8 minutes (so it would not finish inside the orchestrator's `--timeout 540` gate call) or needs a dev server or watcher, or it is a browser check; the old header grep stays as that fallback, without its header-count bookkeeping. Workers are told to commit before their final full run and leave `git status` clean at DONE. Why: a scan of 59 past DONE reports found no false DONE, but several final verify runs were made on a dirty tree (the committed head was never tested) and one log had no run headers at all; the gate closes those process gaps. The idea of scripts, not the agent's word, deciding whether a branch works comes from a "software factory" project's gate; this is an independent implementation.
- **0.14.0** — Code Mode for backend work, the base agents for frontend work. In a Code Mode session the orchestrator still dispatches each tier's `-code` agent for backend work (APIs, services, DB access, CLIs, libraries, scripts, infra), but picks the base agent up front for frontend work or any feature whose checks need a browser (headless Chrome or Chromium, Playwright, Puppeteer, Cypress, Selenium, Claude in Chrome, screenshots), with a one-line note; a separable full-stack feature may be split into a `-code` backend worker and a base frontend worker. An explicit request for Code Mode still wins. The failure ladder's Code Mode exit, renamed "Code Mode verify timeout or browser failure", also re-dispatches on the base agent a first `-code` worker whose browser tooling did not work under Code Mode, and step 2 no longer climbs such a worker to deep-code. A first `-code` worker that reports a browser check blocked or not run (in a DONE or a NEEDS-ANSWER) goes to that rule too, and an unclear cause is presumed to be Code Mode; as with a timeout, that re-dispatch is the feature's one ladder step. A split full-stack feature's halves are separate features; a feature of unclear area with no browser check counts as backend. The `-code` agents' and `feature-builder`'s descriptions name the exception. Sessions without Code Mode are unchanged.
- **0.13.0** — The refresher is off by default (`FEATURE_CREW_REFRESH=on` enables it): the core policy is re-injected after compaction and current models keep rules stated once. Found in the 2026-12-14 harness audit.
- **0.12.0** — Prompt audit of 2026-12-14: "Delegate, don't implement" now says when a worker pays (work that would keep the conversation busy for more than a few minutes, or independent features in parallel) and lets the orchestrator do small, well-understood edits itself; the refresher line and the `feature-builder` description match. The policy no longer lists fable-advisor version numbers: it says the advisor enforces its policy inside every worker type, `-code` included (the README requirement of a current fable-advisor stands).
- **0.11.1** — Worker description no longer says "Use PROACTIVELY"; workers report an environment problem (missing tool, broken credential, silent tool failure) instead of working around it; the orchestrator may make a small exact edit in files no worker owns.
- **0.11.0** — Code Mode workers by default in a Code Mode session. After a
  session start that printed the `Keep-alive is off (Code Mode session: ...)`
  line, the orchestrator dispatches each tier's `-code` type (same `model`)
  unless you opt out for a feature or the session (the choice sticks for the
  feature; a session-wide opt-out gets its own roster item so it survives a
  compaction, until you reverse it), or the brief or you state that the full
  verify runs over ~10 minutes or the feature needs a long-running dev server
  or watcher (then the base type, with a one-line note; an explicit request
  for Code Mode still wins). Sessions without Code Mode are unchanged. The
  session start now prints the Code Mode reason even with
  `FEATURE_CREW_KEEPALIVE=off`, so the default cannot be hidden.
- **0.10.1** — The failure ladder gets an exit from Code Mode. Code Mode
  scripts stop after 10 minutes, so a verify command killed by that limit
  would be killed again at the deep-code tier. Now a feature's first `-code` worker whose
  named full verify command was killed by a timeout ("Command timed
  out", exit 124 or 143, the REPL's 10-minute stop) is re-dispatched on the same
  tier's base type (`crew/<slug>-r<N>` from its branch, original base as
  review base) with a one-line note that Code Mode was dropped; that
  re-dispatch replaces the resume and counts as the feature's one ladder
  step, and the feature stays off Code Mode. It wins over the pre-existing
  exception (a baseline killed by the same limit is not pre-existing); a
  later `-code` worker's timeout goes to the user. Any other `-code`
  failure still climbs to deep-code.
- **0.10.0** — Code Mode per worker, off by default (checked on Claude Code
  2.1.341). The three tier agents carry `disallowedTools: REPL`, so they
  keep their direct tools in a Code Mode session; new
  `feature-builder-code`, `feature-builder-sonnet-code` and
  `feature-builder-deep-code` run the same prompt, model and effort with
  REPL on, and the orchestrator dispatches them only when you ask for Code
  Mode for a worker or for all workers. Briefs say `Code mode: on|off`, the
  roster shows e.g. `sonnet+code`, and every retry, climb, revision or
  restart keeps the choice. The model check counts a `-code` worker as its
  base tier (its ledger row keeps the `-code` type). Agent dispatches inside
  a worker return `async_launched` in either mode and the verdict arrives
  only as a task-notification that wakes the worker, so the worker prompt
  (the same text as fable-advisor 1.14.0's) says: do not poll or sleep for
  it, end the turn with `WAITING-ADVISOR <agentId>` when the verdict is
  needed first, and never report DONE or NEEDS-ANSWER, or act on a
  consultation, before it arrives; an advisor that ends without a verdict
  counts as a failed dispatch. The hook finds waits by scanning the
  workers' transcripts for a final `WAITING-ADVISOR` row (the waiting stop
  sends no notification on 2.1.341) and links a misrouted advisor
  completion to the waiting worker; a `WAITING-ADVISOR` completion, if one
  arrives, is neither a worker event nor a missing report; the hook warns
  once a wait passes 30 minutes ("likely stalled", at most once per 30
  minutes; the main session then offers to resume the worker as not
  consulted or stop it; a wait whose worker's transcript shows it woke is
  dropped silently, and one older than 2 hours once it has been warned
  about), the model
  check adds a "waiting on its advisor" line for it (no check, no ledger
  row; a report in the same prompt wins), and misrouted notices are
  forwarded only to the worker waiting on that agent id. For a deep-code
  worker the max-effort offer names `feature-builder-deep-code.md` (the
  agent type `feature-builder-deep-code` since 0.16.0). The
  SessionStart hook turns keep-alive off in a Code Mode session
  (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE` 1/true/yes/on, any case), where
  background Bash is refused. New [Requirements](#requirements) section.
  The resume branch list is capped at 720 bytes (was 1,500), so the
  worst-case session start keeps 500 bytes of headroom under 8,000 even
  with a 200-character plugin path (tested).
  The core policy was trimmed (intro, the deep tier's model repeat, the
  roster re-read note, a parenthetical, a repeated quote rule, "dispatch"
  to "use" in the Code Mode line) to make room for the new lines. Pair with
  fable-advisor 1.14.0 or later.
- **0.9.0** — Three worker rules from Lauren Tan's talk "All code is slop
  (except mine)": a behaviour bug the advisor flags in review first gets a
  check that fails, logged as a `red` run, before the fix (or "no red run:
  <why>"); the DONE `open:` line lists every workaround or known-limit
  shortcut left in the code (file — limit — proper fix), so the orchestrator
  sees it before the next agent copies it; and workers add no markdown
  files, notes or docs the brief does not ask for. The full policy's **Act on
  the verdict.** tells a resumed worker that each flagged behaviour bug gets a
  failing check first. Deliberately left out: an orchestrator-side check for
  stray markdown and a policy rule on CLAUDE.md versus lint configuration.
  The DONE check is now one command that also prints the changed-file count,
  so the separate count round trip is gone.
- **0.8.1** — Roster table: every reply that dispatches, resumes or reports
  on a worker, and every status answer, ends with a `Worker | Tier | Branch |
  Status` table listing running, queued, done and failed workers plus the
  keep-alive, whether or not a task-list tool exists.
- **0.8.0** — Ground the brief: before writing briefs the orchestrator does
  one batched round of Grep/Glob/Read (never a second), names the owned
  files, the pattern to copy (`path:line`) and the verify commands from the
  code, and marks sibling callers or rules in or out of scope; if one round
  is not enough the brief says what is unknown, so it never goes to the
  sonnet tier by rule 3. Features that depend on another's code or symbols,
  even with no shared files, are queued until its DONE and then base on its
  branch. Workers run every new check once before the change as a `red` run
  that must fail (or say "no red run: <why>"), and head each verify-log run
  with `### crew-verify: <run> @ <commit>[ dirty] ::
  <command>`; on every DONE the orchestrator greps those headers and treats
  a missing `post-change` run of a named full verify command as an
  unverified DONE (a missing log or headers is only called out). It notes
  the header count and branch head in the roster, so a later DONE naming the
  same log whose head moved is judged only on the headers after that
  count; with an unmoved head or no note, all headers count. A NEEDS-ANSWER asked after a full run still fails open, as before:
  the count is noted only on a DONE.
- **0.7.1** — Advisor verdicts are relayed word for word. The orchestrator quotes
  the worker's `advisor:` line and any fallback review's MODEL, VERDICT and
  RISKS lines in a block quote, labels included, instead of paraphrasing them,
  and the worker prompts say `<MODEL>` and `<VERDICT>` are the advisor's own
  lines copied word for word.
  The refresher now carries the same rule, and the core and a few SessionStart
  notes were tightened; the worst measured start variant is ~7,800 bytes, about
  200 under the 8,000-byte cap, and the refresher cap is now 560 bytes.
- **0.7.0** — Keep the orchestrator's prompt cache warm while workers run
  past the 1-hour cache TTL: a background `sleep 2700` described
  `feature-crew keep-alive`, armed on dispatch or resume and re-armed on
  each wake while a worker is still working, and for the first wake
  (about 1.75 to 2.5 hours of warm cache) after the last activity even with none
  working; it also arms after a DONE. The model-check hook says re-arm,
  re-arm only if a worker is still working, or stop on each wake
  (5-minute-only cache writes, 8 wakes in a row, an unattended
  `claude -p` session, or `FEATURE_CREW_KEEPALIVE=off`). See "Keep the
  cache warm".
  Slower context growth: the core now asks for one full-policy Read per
  start, compaction, resume or clear plus the rare events only (no longer
  on revisions or review and merge requests), and the model-check hook adds
  a fixed refresher of core rules to every 10th user prompt
  (`FEATURE_CREW_REFRESH=off` to disable). See "Refresher".

- **0.6.2** — Workers wrote `crew-review.diff`, `crew-fix.diff` and
  `crew-verify.log` into the worktree's git dir, and Claude Code's worktree
  guard refused some of those commands, so the advisor reviewed without a
  diff. The worker prompt now puts them, and throwaway check scripts, in a
  literal per-feature folder under `/tmp`, written with plain `git -C`
  commands, and its DONE block names the verify-log path; the orchestrator's
  fallback review takes that path from the DONE block. Workers send their
  report through `SubagentHandback` when the harness asks for it, and as
  plain text if that call is refused (the harness may still not deliver
  that, so the orchestrator now recovers it). A completion with no DONE or
  NEEDS-ANSWER block gets one SendMessage resume asking for it (not a
  ladder step); a second miss is a failed DONE. Pairs with fable-advisor
  1.11.2.

- **0.6.1** — The SessionStart hook printed the whole 18 KB policy, over
  Claude Code's 10,000-character hook-output cap, so sessions saw only a
  2 KB preview. It now prints a compact core (`policy/orchestrator-core.md`)
  plus the absolute path of the full policy, which the core says to Read
  before the first dispatch or worker event after every start, compaction,
  resume or clear, and on failures, escalations, fallbacks, stops,
  revisions, review or merge requests and fallback reviews. The session
  note and root line now come before the core. Output stays under 8,000 bytes on every
  start source; long crew-branch lists are cut by a byte budget.

- **0.6.0** — Fable is the advisor only: the deep tier
  (`feature-builder-deep`) runs on Opus at effort `xhigh` instead of Fable at
  `high`, and is dispatched with `model: "opus"`. Routing is unchanged
  (the "fable trigger" is now the "deep trigger"); a user asking for Fable
  gets the deep tier and is told Fable is advisor-only. After a deep-tier
  failure the manual option was `effort: max` in the deep agent file
  (replaced in 0.16.0 by the Agent call's `effort` parameter). The
  model check expects Opus for the deep tier and reports
  `FELL BACK: requested opus (deep tier), ...` on any other model, Fable
  included; a worker that ran on Fable is called out to you as a worker
  building on Fable, not just labelled. Ledger rows for the deep tier now
  record `requested: "deep"` (pre-0.6.0 rows say `"fable"`). The README
  now recommends running the orchestrator session on Opus at `medium` or
  `high` instead of Fable.
- **0.5.0** — Per-task model routing: three worker tiers (Sonnet, Opus,
  Fable) chosen by four ordered rules, the model alias passed on every
  dispatch, one climb to Fable before asking, "Requested model unavailable"
  in place of "Fable unavailable". A `UserPromptSubmit` model check labels
  a fallback WORKER FELL BACK TO <model> (replacing WORKER RAN DEGRADED)
  and writes a token ledger. Pairs with fable-advisor 1.11.0.
- **0.4.1** — Token discipline: two-consultation advisor budget, diff-first
  reviews, quiet checks.
- **0.4.0** — Workers on Fable, verify-first briefs, escalation ladder.

## License

MIT © Aziz (z13z4ck)
