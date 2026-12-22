# fable-advisor — a Fable second-opinion agent for Claude Code

Run your session on any model. Consult a read-only Fable advisor for
architectural decisions, plan reviews, stalled debugging, and verification of
a change set before you finish. The advisor is dispatched through the `fable`
alias, so it tracks Claude Code's newest Fable release — Fable 5.2 on
Claude Code 2.1.321 or later, Fable 5.1 from 2.1.257, Fable 5 on older versions and in
Claude apps gateway sessions. Built as a replacement path for sessions where Claude Code's
built-in advisor tool is not attached: this plugin dispatches Fable through
the standard subagent mechanism instead, and degrades to Opus with a clear
label if Fable itself is refused.

Since 1.6.0 the plugin also **enforces** consultation. Hooks inject the
advisor policy into every session, gate `ExitPlanMode` on a consultation,
and hold a turn that edited four or more
files without advice once at its end, with an instruction to get the change
set reviewed before finishing. Since 1.9.0 the first session on a device also
writes a short fallback policy block into your user-level CLAUDE.md, once
(see [layer 3](#the-four-layers-in-increasing-reliability)). The advisor model
defaults to Fable.

## Requirements

- Claude Code 2.1.321 or later, for Fable 5.2 (older versions resolve
  `fable` to Fable 5.1 or Fable 5, as above).
- The async-consultation gating of 1.14.0 (see
  [Async consultations](#async-consultations)) was verified live on Claude
  Code 2.1.341 only.
- macOS or Linux. Windows is not supported yet: the hooks misread some Windows
  paths, so they can count the wrong edits.
- Python 3 on `PATH` (`python3`; on Windows `python3`, `python` or `py -3`,
  whichever really runs). Without it every hook is a silent no-op.
- Code Mode is optional; the hooks work with it and without it. To turn it
  on, set `CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1` in the `env` block of your
  user settings (`~/.claude/settings.json`) or in the shell that starts
  Claude Code; project settings ignore it. It needs Claude Code 2.1.323 or
  later and a session on Opus 5.5, Sonnet 5.5, Haiku 5.5, Fable 5.2 or a later
  model, and it
  is not available in the VS Code panel, the Desktop app, cloud sessions or
  `claude -p`.
- feature-crew's `-code` workers (`feature-builder-code`,
  `feature-builder-sonnet-code`, `feature-builder-deep-code`) are enforced
  only by fable-advisor 1.14.0 or later. If you set `FABLE_ADVISOR_SUBAGENTS`
  yourself, add those three names to it.

## Components

| Component | Purpose |
|---|---|
| `agents/advisor.md` | Read-only advisor, `model: fable`, `effort: high` — enforcement makes consultation routine rather than rare, so the default buys a deep tier at a per-call cost you can afford one or two times a turn; `xhigh` is a one-line opt-up. Reads files itself instead of trusting summaries. Every verdict starts with a MODEL line so a silently substituted model can't pass as Fable. |
| `hooks/hooks.json` + `bin/` | Eight enforcement hooks (below). Transcript-driven and fail-open. Background workers of the types you list (default `feature-crew:feature-builder`, `feature-crew:feature-builder-sonnet`, `feature-crew:feature-builder-deep` and the same three with `-code`) get their own policy, tally and end-of-run hold, and may not background a subagent; see [Subagents](#subagents). |
| `/fable-advisor:consult <question>` | Deterministic consultation. `--model <alias>` overrides the advisor model per call. |
| `/fable-advisor:review-plan` | Critique the session's current plan before execution. Takes the same `--model <alias>` override as consult. |
| `/fable-advisor:status` | How many consultations this session, which edits are still unreviewed, which hooks are active, and the last hook events. |
| `/fable-advisor:claude-md [install\|remove\|status]` | Show, (re)install or remove the advisor-policy block in your user-level CLAUDE.md. Never run by the model on its own. |
| `/fable-advisor:health` | Verify Fable actually answers as itself and report which Fable version did; detects both failed dispatches and silent substitution, and reports whether the Opus fallback works. |

Effort is set in the agent's frontmatter (`agents/advisor.md`); the default
is `high`. Since 1.12.0 a Fable session raises it per call (see
[What the advisor adds to your session](#what-the-advisor-adds-to-your-session)). It was `xhigh` through 1.6.x,
when consultations were rare and opt-in; the enforcement hooks made them
routine — one or two per substantive turn — and at that cadence the
per-call cost is what matters, so 1.7.0 moved the default down one tier.
Fable 5.1 and later deliberately take longer turns at higher effort, so even at
`high` a real consultation that reads several files can run for minutes —
that is the advisor working, not a hang. To buy the deepest tier short of
`max` back, set `effort: xhigh` in `agents/advisor.md`; it is valid on
Fable 5.1 and later and on the Opus and Sonnet fallbacks.

## Install

```
/plugin marketplace add z13z4ck/claude-plugins
/plugin install fable-advisor@z13z4ck-plugins
/fable-advisor:health        # run this FIRST — confirms Fable is reachable on your account
```

Hooks load at session start, so restart Claude Code after installing or
updating. Fable 5.2 needs Claude Code 2.1.321 or later, where the `fable`
alias resolves to it; 2.1.257 to 2.1.320 resolve it to Fable 5.1
(`claude update`). On plans where Fable
bills to usage credits, accept the one-time consent by running `/model fable`
once before the first consultation — otherwise a dismissed consent prompt
hands the dispatch to your default model (see below). The hooks need
Python 3 on `PATH` (`python3`, or on Windows `python` / `py -3` — the Microsoft
Store `python3` stub is skipped); without it every hook is a silent no-op and
the plugin falls back to description-driven consultation.

## Enforcement hooks

Claude Code decides on its own when to delegate to an agent by reading the
agent's `description`. That is real but not guaranteed, and the instruction
fades as context fills up. The hooks turn the policy into something the
harness applies:

| Hook | Event | What it does |
|---|---|---|
| Policy injection | `SessionStart` (startup, resume, clear, **compact**) | Puts the advisor policy — when to consult, how to dispatch, how to handle a degraded verdict — into context. Re-injected after every compaction, with a tally of consultations so far and files edited since the last one. On `startup` only, also writes the [user CLAUDE.md block](#the-four-layers-in-increasing-reliability) once per device. |
| Prompt nudge | `UserPromptSubmit` | Recognises decision prompts ("should we", "which is better", "trade-offs"), planning prompts ("refactor", "migrate", "design"), stalled fixes ("still failing", "same error" — escalates on the second in a row) and review requests, and states that the policy applies to this turn. Also surfaces any unreviewed edits over the threshold. In `full` mode a Fable or Mythos session gets no decision or planning nudge, as with the gates (the first prompt of a session, or after a `/model` switch, is still judged without the new model's name in the transcript). Silent on trivial prompts, slash commands, and harness messages such as a background agent's `<task-notification>` (which mentions "review" often enough to be mistaken for a request). Since 1.11.1 that includes notices wrapped in a leading `<system-reminder>` (`[SYSTEM NOTIFICATION …`, side-session reports) and messages from other sessions (`Another Claude session sent a message …`, which also carries subagent hand-backs, and `<cross-session-message>`); "stuck" counts as a stalled fix only as "still stuck" or "stuck on the bug/error/…", and "audit" only as "audit this/the/my/our/it/that" ("audit this module", not "add audit logging"). Since 1.10.1 "end to end" no longer counts as planning, and "schema" and "extract" count only with change or refactor phrasing ("change the users schema", "extract the retry logic into its own module"), so "Verify X end to end" or "extract the zip" gets no nudge. |
| Plan gate | `PreToolUse` on `ExitPlanMode` | **Denies** exiting plan mode until the advisor was dispatched during this planning episode (an `EnterPlanMode` call or a switch into plan mode starts one; a successful `ExitPlanMode` or a switch out of plan mode ends it — a denied attempt does not). Health checks don't count. Since 1.18.0 it is skipped on a Fable or Mythos session (where a review adds cost without a measured gain) unless `FABLE_ADVISOR_PLAN_GATE=1`. Headless (`-p`) sessions have no `ExitPlanMode` tool, so this gate only ever fires interactively. Since 1.14.0 a dispatch that returned `async_launched` counts only once its verdict is back (see [Async consultations](#async-consultations)); until then the denial says to end the turn with `WAITING-ADVISOR <agentId>` and wait for the task-notification, and a cancelled or expired consultation does not count at all. After two denials with no verdict pending it stops denying and only adds context, so a session where the Agent tool is unavailable cannot wedge; the normal plan-approval prompt still runs, so the user keeps their veto. |
| Background gate | `PreToolUse` on `Agent`, `Task` | For enforced worker types only: **denies** an `Agent` (or `Task`) call with `run_in_background: true`, with a reason that says to re-send it in the foreground. On an earlier Claude Code build a background subagent's completion notice went to the top-level session, never to the worker that started it, so a worker that backgrounded its advisor and ended its turn waiting never woke up (seen live: 68 minutes idle, with an explicit `run_in_background: true`). On 2.1.341 a dispatch without `run_in_background` can still return at once, and its result does reach the worker as a task-notification (see [Async consultations](#async-consultations)); whether an explicit background launch now does too was not re-checked, so the gate stays. Applies to every subagent type, not only the advisor. Background `Bash` and `Monitor` do wake the worker and are not touched; the main session and other subagents are never denied. A denied dispatch does not count as a consultation. It prevents a hang rather than a skipped consultation, so it stays on in `nudge` mode; only `off` disables it. |
| Edit watch | `PostToolUse` on `Edit`, `Write`, `MultiEdit`, `NotebookEdit`, `Bash` | Counts distinct files edited since the last consultation and, where the nudge is on, nudges at every multiple of the threshold (4, 8, 12 …). Since 1.15.0 that main-session nudge is off by default in `full` mode with the stop audit and prompt nudges on: the stop audit holds a turn that edited the threshold of files unadvised (except on Fable/Mythos sessions, where it is skipped since 1.18.0 unless `FABLE_ADVISOR_STOP_AUDIT=1`), and the next prompt's pending-edits line flags edits spread over turns. It stays on in `nudge` mode, with the stop audit off or with `FABLE_ADVISOR_PROMPT_NUDGE=0`, and `FABLE_ADVISOR_EDIT_WATCH` forces it either way. On a Fable or Mythos session in `full` mode it stays off unless `FABLE_ADVISOR_EDIT_WATCH=1` (1.18.2; `FABLE_ADVISOR_STOP_AUDIT=1` only restores the defaults above). The count itself is always kept: the stop audit and the worker hold read it. Since 1.15.0 git-ignored files (scratch notes, `.env`, build output) no longer count toward the edit nudge, the next prompt's pending-edits line, the stop audit, the worker hold, the resume/compact tally (and its "over the threshold, consult" line) or `/fable-advisor:status`, which also says how many files it left out: once a count reaches the threshold (the tally and status at any count), each file's directory is asked `git check-ignore` (3 s per directory; no new call after 6 s, so at most about 9 s per hook call). The answers are kept in a state file per session (a worker has its own), so git is asked about each file once per session: a `.gitignore` change mid-session takes effect in the next session, and a directory that timed out is asked again. Each directory is asked on its own, so a nested worktree answers for itself and a tracked file that matches an ignore pattern still counts; without git, outside a repo or on any git error the files count as before. The stop audit counts only the ending turn's edits, so with the nudge off, edits spread over several turns below the threshold each surface only in the next user prompt's pending-edits line; that is why `FABLE_ADVISOR_PROMPT_NUDGE=0` turns the nudge back on by default. Since 1.10.3 an enforced worker keeps the count (its hold reads it) but gets no nudge: workers ignored it mid-build, and the nudge right after a final review set off a second full review. Bash writes count too — heredocs, `>`/`>>` redirects, `tee`, `sed -i` — because sessions in bypass-permissions mode are steered to edit through Bash, which the Edit/Write tools never see. Temp and device paths, anything inside a `.git` directory or the session repository's own git dir (asked of `git rev-parse --show-toplevel --absolute-git-dir --git-common-dir` once per hook call, so `repo.git/worktrees/<id>` and `--separate-git-dir` layouts are covered too; a git dir that contains the work tree, as in a bare clone with worktrees checked out inside it, is never excluded, and at a bare root or without git only the `.git` rule applies) — git internals, and the verify logs and review diffs feature-crew workers kept in their git dir before 0.6.2; `.gitignore` and `.github/` still count, Claude's own plan files and memory notes are ignored. A `cd` is followed: relative writes after `cd /some/dir` are resolved against it (so a scratch dir under `/tmp` drops out), and relative writes after a `cd` it cannot resolve (`cd $DIR`, `cd -`) are skipped rather than guessed into the project; a `cd` inside `( … )` ends with the subshell. Relative Bash writes are resolved against the session's directory, so a file written by `Write` and later by `sed -i` counts once — and a project that itself lives under the temp dir is not enforced, through Bash or the Edit tools. The same hook records advisor dispatches, so a consultation counts the moment it is made even before the transcript has caught up; since 1.14.0 the plan gate and the worker hold also wait for an async dispatch's verdict. |
| Stop audit | `Stop` | If the turn that is ending edited at least the threshold of distinct files and the advisor was not consulted during that turn, **holds the turn once** with an instruction to get a verification review of the change set. It is a hold, not a lock: after the model has acted on it (or explained why it could not), the next stop goes through. Honours `stop_hook_active`, never holds the same turn twice, and never fires inside a subagent. Since 1.18.0 it is skipped on a Fable or Mythos session (where a review adds cost without a measured gain) unless `FABLE_ADVISOR_STOP_AUDIT=1`. |
| Worker policy | `SubagentStart` | For enforced worker types only: puts a worker version of the policy into the subagent before its first prompt — a budget of two planned consultations (one on the design, only when its brief leaves a decision open, and one verification review of the final diff, written with `git diff -U25 <base>...HEAD`), mid-way consultations only after two failed fixes or an unexplained test failure, a re-review of only the fix diff (`<reviewed-commit>..HEAD`), and absolute paths for the advisor, since it reads files only. Since 1.21.0 it also tells the worker to check each advisor point against the code and to list any it rejects, with evidence, in its final report. Logs every subagent start with its raw `agent_type`. |
| Worker hold | `SubagentStop` | For enforced worker types only: if the worker edited at least the threshold of distinct files since **its own** last consultation (counted across resumes, not per prompt), **holds it once** per real prompt and asks for a verification review before it reports. Since 1.21.0 it asks the worker to check each point against the code, fix the ones that hold and list each rejected one with evidence, not to fix whatever is flagged. Since 1.14.0 a task-notification turn (a verdict arriving) does not count as a new prompt, so the hold does not re-fire after each notification. Since 1.10.3, when the worker already sent the advisor a diff file (a verification review) and its fixes since then touch threshold+ files, the hold asks for a review of the fix diff (`<reviewed-commit>..HEAD`, in `crew-fix.diff`) instead of a second full `<base>...HEAD` review. Skipped when the worker is stopping with `NEEDS-ANSWER`, as its last message or (since 1.11.2) its last `SubagentHandback` message (the later `DONE` stop still catches it). Since 1.14.0 it also holds a worker whose `async_launched` consultation has no verdict yet, `DONE` and `NEEDS-ANSWER` alike; lets a bare stop whose last line is `WAITING-ADVISOR <agentId>` through as no report (held once when nothing could wake the worker); does not count a cancelled or expired review as a consultation; and marks every advisor run done when the advisor's own `SubagentStop` fires. The edit hold honours `stop_hook_active`; the wait hold does not (see [Async consultations](#async-consultations)). |

Ground truth is the session transcript on disk (the same JSONL
`/pause-resume:recover` reads), so a count cannot drift from what actually
happened. Because Claude Code flushes that file lazily — mid-turn it can lag
the tool calls by several entries — the `PostToolUse` hook also remembers
what it saw (files edited this turn, consultations dispatched) in a small
per-session state file, and every gate accepts either source. A consultation
is any `Agent` dispatch with `subagent_type: fable-advisor:advisor`,
whichever way it was triggered — autonomously, via `/fable-advisor:consult`,
or because a gate demanded it. Every hook fails open: an unexpected error
exits 0 with no output and a line in `events.log`.

### Configuration

Set these in the environment Claude Code runs in — the `env` block of
`settings.json` is the usual place.

| Variable | Default | Effect |
|---|---|---|
| `FABLE_ADVISOR_ENFORCE` | `full` | `nudge` keeps the context injection but never denies or holds, except the background gate, which prevents a stalled worker; `off` silences every hook. |
| `FABLE_ADVISOR_FILE_THRESHOLD` | `4` | Distinct files that trigger the edit watch and the stop audit. The injected policy says "more than N−1 files" accordingly. |
| `FABLE_ADVISOR_PLAN_GATE` | on, except on Fable/Mythos sessions | `0` disables the `ExitPlanMode` gate; `1` keeps it on for a Fable or Mythos session, where it is skipped when unset (1.18.0). |
| `FABLE_ADVISOR_EDIT_WATCH` | on unless the stop audit and prompt nudges cover it | The main-session edit-count nudge. Unset, it is off in `full` mode with the stop audit and prompt nudges on, and on otherwise (`nudge` mode, `FABLE_ADVISOR_STOP_AUDIT=0` or `FABLE_ADVISOR_PROMPT_NUDGE=0`); `1` forces it on, `0` off. The edit tally the stop audit and the worker hold read is kept either way, so `0` no longer skips the per-edit transcript scan. The stop audit is per turn: edits spread over turns surface only in the next prompt's pending-edits line, so without prompt nudges the nudge stays on. On a Fable or Mythos session in `full` mode it stays off unless this is `1` (1.18.2). |
| `FABLE_ADVISOR_STOP_AUDIT` | on, except on Fable/Mythos sessions | `0` disables the end-of-turn hold; `1` keeps it on for a Fable or Mythos session, where it is skipped when unset (1.18.0). On a Fable or Mythos session the pending-edits prompt line and the resume/compact tally's consult line follow it, and so does the edit nudge in `full` mode: `0` or unset keeps them quiet there, `1` restores the normal defaults (`FABLE_ADVISOR_EDIT_WATCH=1` forces the edit nudge on) (1.18.2). |
| `FABLE_ADVISOR_PROMPT_NUDGE` | on; no decision or planning nudge on Fable/Mythos sessions | `0` disables per-prompt nudges, the pending-edits line included; `1` keeps the decision and planning nudges on a Fable or Mythos session (the pending-edits line there follows `FABLE_ADVISOR_STOP_AUDIT`). Unless `FABLE_ADVISOR_EDIT_WATCH` is set, it also turns the edit nudge back on, since nothing else then flags edits spread over turns. |
| `FABLE_ADVISOR_SUBAGENTS` | `feature-crew:feature-builder,feature-crew:feature-builder-sonnet,feature-crew:feature-builder-deep,feature-crew:feature-builder-code,feature-crew:feature-builder-sonnet-code,feature-crew:feature-builder-deep-code` | Comma-separated subagent types enforced as workers (plugin-scoped name or bare frontmatter name, compared whole: `feature-builder` matches neither `feature-builder-sonnet` nor `feature-builder-deep`). `none` turns worker enforcement off. Since 1.10.2 the default includes feature-crew's deep worker, since 1.11.0 its Sonnet-tier worker (feature-crew 0.5.0), and since 1.14.0 the `-code` variant of each. If you set this variable, list all six feature-crew workers. |
| `FABLE_ADVISOR_SILENT_AGENTS` | `threat-crew:analyst,threat-crew:analyst-deep` | Comma-separated subagent types the hooks leave alone entirely (1.20.0). Matched exactly, unlike `FABLE_ADVISOR_SUBAGENTS`: `threat-crew:analyst` does not silence a bare `analyst` or another plugin's `x:analyst`; list a bare name bare to silence it. `none`, `off`, `0` or an empty value turns the list off. See [Silent agents](#silent-agents). |
| `FABLE_ADVISOR_SUBAGENT_STOP` | `1` | `0` disables the worker hold; the worker policy stays (workers get no edit nudge since 1.10.3). |
| `FABLE_ADVISOR_CLAUDE_MD` | `1` | `0`/`off` stops the automatic advisor-policy block in your user-level CLAUDE.md. It does not remove a block already written — `/fable-advisor:claude-md remove` does. |
| `FABLE_ADVISOR_HOME` | `~/.claude/fable-advisor` | Where `events.log`, per-session state and the CLAUDE.md stamp (`claude-md.json`) live. State files are reaped after 7 days; the stamp is kept. |

`~/.claude/fable-advisor/events.log` records every injection, nudge, denial,
release and hold with the session id, so you can see the hooks working;
`/fable-advisor:status` summarises the current session. Since 1.16.0 the
`consult-done` line in `events.log` carries `type=` (the agent type), `verdict=` (`proceed`,
`change`, `stop`, `other` or `none`) and `model=` (a lower-case ASCII token, the
`claude-...` id when the `MODEL:` line has one), never the verdict text. The
verdict is classified by the first word of the `VERDICT:` line, which the
advisor prompt now requires to be Proceed, Change or Stop; the security
reviewer's own phrases (no blocking weakness / fix before shipping / unsafe as
it stands) map to proceed / change / stop. "Proceed, with one fix" is
`proceed`, because only the first word counts; a verdict that starts with no
known word logs `other`, which stays outside the share's denominator. Share of
`change` among the verdicts that were read (older lines, cancelled runs and
`none` are left out; add `type=fable-advisor:advisor` to both greps to exclude
the security reviewer):
`grep -c 'consult-done.*verdict=change' events.log` over
`grep -Ec 'consult-done.*verdict=(proceed|change|stop)' events.log`. To split
consults by what set them off, `bin/consult_triggers.py` (read-only) counts a
consult within 15 minutes (`--window`) after a stop hold, worker hold or plan
gate in the same session as gated and every other one as voluntary, with the
verdicts per group. The hooks have a
test suite: `bash plugins/fable-advisor/tests/run-tests.sh`.

Evals: `evals/` replays five real reviews where the advisor asked for changes,
scoring an Opus session with this plugin against one without it on defects
found and cost (`claude plugin eval`; see `evals/README.md`). It is a
measuring tool, not a release gate.

### Subagents

Claude Code reports a subagent's tool calls with the **parent's** session id
and transcript path, plus `agent_id` and `agent_type`; the subagent's own
transcript is `<parent>/subagents/agent-<id>.jsonl`. Before 1.8.0 the hooks
looked for `/subagents/` in the transcript path to stay out of subagents,
which current builds never send — so a subagent's edits were added to the
parent's tally and a subagent's advisor call counted as the parent's
consultation. Since 1.8.0 every subagent call is sorted into one of three
cases (four since 1.20.0, with silent agents):

| Subagent | Treatment |
|---|---|
| An enforced worker type (`FABLE_ADVISOR_SUBAGENTS`) | Its own state file (`<session>--<agent_id>.json`) and its own transcript. Its edits, consultations and hold are its own and never count for the parent — a worker's review does not excuse the parent from its own, and a worker's edits never hold the parent. Since 1.10.0 it must dispatch the advisor and any other subagent in the foreground: the background gate denies `run_in_background: true`. Since 1.14.0 a foreground dispatch may still return `async_launched`; the worker then ends its turn with `WAITING-ADVISOR <agentId>` and is woken by the verdict's task-notification. |
| The advisor itself | Silent. |
| A silent agent type (`FABLE_ADVISOR_SILENT_AGENTS`, 1.20.0) | Silent, like the advisor: see [Silent agents](#silent-agents). |
| Anything else (`general-purpose`, `Explore`, your own agents) | Counted for the parent, as before: it works in the parent's tree, so a turn that delegates six edits to a subagent is still held. |

Verified live on Claude Code 2.1.308 with a background `feature-builder`
that wrote four files and was told not to consult: `subagent-start
agent_type=feature-crew:feature-builder enforced=1`, an `edit-nudge` at four
files tagged with the worker's id (an `edit-tally` since 1.10.3), then `subagent-stop-hold` when it tried to
finish. The hold arrived in the worker's transcript as a `Stop hook
feedback` row, the worker wrote its diff, consulted the advisor, and
re-issued its DONE with `advisor: reviewed`; the parent got a single
completion notification and was never held for the worker's edits. One
thing the run surfaced: a worktree-isolated agent's git commands are refused
when they nest `$(git ...)`, so the worker policy and the hold give the diff
step as two plain `git -C <worktree>` commands with literal paths.

A later run (1.9.0) surfaced a stall: a worker dispatched the advisor with
`run_in_background: true` for a re-review and ended its turn "waiting on the
advisor". The advisor finished seven minutes later, but its completion notice
went to the top-level session, not to the worker, which sat idle for 68
minutes until the user stopped it. Since 1.10.0 the worker policy says to
dispatch in the foreground, and the background gate denies the call outright,
so the worker retries in the foreground and gets the result in its own turn.
On 2.1.341 even a foreground dispatch can return at once; see
[Async consultations](#async-consultations).

1.10.3 cuts what a worker spends on the advisor. In one measured feature-crew
0.4.0 run the four consultations inside the worker were about 36% of spend,
each re-reading the same files, and one of them was a full re-review set off by
the four-file nudge that fired right after the final review. Workers now get
no edit-watch nudge (the tally and the hold stay), the worker policy states a
two-consultation budget, the hold accepts a fix-diff review after an earlier
review, and the advisor's rules 1 and 6 say to start from a diff file it is
given and open other files only where the diff lacks context. `events.log`
records a worker's tally as `edit-tally` and tags each worker hold
`kind=full` or `kind=fix`. The main session's nudge, plan gate and stop audit
are unchanged.

1.11.0 adds `feature-crew:feature-builder-sonnet`, the Sonnet-tier worker of
feature-crew 0.5.0, to the default worker list. Worker types are compared
whole, so without it that worker would have run unenforced: no worker policy,
no end-of-run hold, no background-dispatch deny, and its edits counted for the
orchestrator. It also words the worker policy's fix-diff rule as "when resumed
after a review", and the fix-diff hold's full-diff fallback now names the base
to diff against (the original feature's base for an escalation or revision
worker), as the full hold already did.

### Silent agents

Since 1.20.0 the subagent types in `FABLE_ADVISOR_SILENT_AGENTS` (default
`threat-crew:analyst,threat-crew:analyst-deep`) are left alone, as the advisor's
own runs are. Such a subagent gets no worker policy at start, no review hold or
wait hold at its end, no background-dispatch deny and no nudges; its edits are
not added to the parent's tally or the parent's stop audit (an unlisted
subagent type's are), and an advisor or security-reviewer dispatch it makes is
not counted as the parent's consultation, nor does it leave a pending entry
for the parent's gates. A type listed both here and in
`FABLE_ADVISOR_SUBAGENTS` is silent: silent wins. Every other agent type, and
the main session's own policy, gates and nudges, are unchanged.

Limits: a subagent that a silent analyst itself dispatches (`Explore`,
`general-purpose`) arrives with its own `agent_type` and no parent-agent
field, so it is treated like any other subagent and its edits still count for
the parent session. And an advisor or reviewer run that an analyst dispatches
still writes its `consult-done` line under the parent's session id when it
ends (no gate reads it without a pending entry), so `bin/consult_triggers.py`
and the change-share grep count it as that session's consult.

Why: threat-crew's analysts write defensive case reports that its
orchestrator sends to security-advisor's Mythos reviewer, and threat-crew's
own gate decides when a report is reviewed. A Fable review requested by
fable-advisor would be a second, same-purpose review on a lower tier, and an
analyst's report files would otherwise hold the orchestrator's turn.
`/fable-advisor:status` prints the list (`silent agents: ...`, or `off`);
`events.log` marks a silent agent's `subagent-start` with `silent=1`.

### Async consultations

1.14.0: an advisor consultation counts only once the advisor has finished.
On Claude Code 2.1.341 an `Agent` call can return at once, with
`{"isAsync": true, "status": "async_launched", "agentId": ...}` and no
`run_in_background` in its input; from a Code Mode script it always does.
The verdict arrives later as a task-notification that wakes the session or
worker. In no live run did `Poll` deliver a subagent's result. Before 1.14.0
the hooks counted the consultation at launch, so the plan gate passed and
`ExitPlanMode` ran before the verdict existed, and a worker reported DONE
before its verdict, was woken by the notification, and reported DONE a
second time.

One wait rule, word for word in the session policy, the worker policy, the
reasons of the worker's wait hold and edit hold, and feature-crew's `-code`
workers:

> Agent dispatches return async_launched: the advisor's verdict arrives later
> as a task-notification that wakes you. Do not poll or sleep for it. If you
> need the verdict before going on, end your turn with the single line
> `WAITING-ADVISOR <agentId>` and continue when the notification arrives.
> Never report DONE or NEEDS-ANSWER, or act on a consultation, before its
> verdict arrives.

The plan gate's denial carries the same rule with "Do not call ExitPlanMode
again before its verdict arrives." as its last sentence, and names the
pending agentId.

- `PostToolUse` on `Agent`/`Task`: an `async_launched` dispatch to the advisor
  or the security reviewer is still recorded as a consultation (the edit tally
  resets as before) and is also written as a pending file
  `<session>.pending.<agentId>.json`. That file records the dispatcher's
  scope (the session, or the worker's own `<session>--<agent_id>` key inside
  a worker) and the dispatch's `tool_use_id`.
- `SubagentStop` of `fable-advisor:advisor` or `security-advisor:reviewer`:
  writes a marker `<session>.done.<agent_id>.json` before the other checks, so
  it is written in `nudge` mode and with the worker hold off (not in `off`).
- Pending files and markers are one file per agent id, never fields of the
  shared state file: state writes are not locked, and a Code Mode
  `Promise.all` of dispatches runs its hooks in parallel. Ids are compared
  with any `agent-` prefix stripped.
- `PostToolUse` on `TaskStop` (newly in the matcher): a stopped advisor fires
  no `SubagentStop`, so stopping a pending one writes a `cancelled` marker and
  logs `consult-cancelled`, from whichever scope stops it: the main session
  stopping a worker's advisor releases that worker's hold. Stopping an advisor
  whose verdict is already back cancels nothing, and a `SubagentStop` after a
  `TaskStop` keeps the `cancelled` marker.
- A pending consultation (no marker, younger than 30 minutes) holds the plan
  gate (`plan-gate-wait`; only one launched in the current planning episode)
  and the worker hold (`subagent-stop-wait`). While it is pending, retrying
  `ExitPlanMode` never reaches the two-denial release, and a wait denial is
  not counted toward it later; the wait ends with the verdict, a `TaskStop`
  or the 30-minute expiry (for the worker hold, also at the cap below). An advisor that died without a `SubagentStop` (a
  restart, say) holds the gate for up to those 30 minutes; the ways out are
  `TaskStop` while it still runs, switching out of plan mode by hand, or
  `FABLE_ADVISOR_PLAN_GATE=0`.
- A cancelled or expired consultation (stopped, or 30 minutes with no
  verdict) is no consultation. The plan gate and the worker's edit hold drop
  its dispatch (`consult-void` in `events.log`, logged at each gate check;
  `-` when the dispatch id is unknown): the plan counts as unreviewed, and the
  worker's edits since its previous real consultation still count. The edit
  hold is a hold, not a lock: a review that is cancelled or expires after
  that hold already fired for the prompt does not re-arm it.
- A worker stop whose last line is `WAITING-ADVISOR <agentId>`, with no
  `DONE` or `NEEDS-ANSWER` in the message, is no report and passes
  (`subagent-stop-pass reason=waiting-advisor`), whether it answers a hold or
  comes on its own; the next stop is checked as usual. It is held once
  (`subagent-stop-nowait`) when nothing could wake the worker: no
  consultation of its scope pending, and none whose verdict is back but whose
  task-notification is not yet in the worker's transcript (a delivered one
  is recognised by its `<task-id>`). A message that carries a report and
  ends with the marker counts as a report.
- The worker's edit hold fires once per real prompt. A task-notification
  turn no longer counts as a new prompt for it, so the hold cannot re-fire
  after each verdict that arrives. Its reason carries the wait rule, since the
  review it asks for comes back async too. It honours `stop_hook_active`, so
  the stop right after it is not checked for edits again. The wait hold does
  not: a `DONE` right after any hold is still held while a verdict is
  pending, while a bare `WAITING-ADVISOR <agentId>` gets through. The wait
  hold is capped at 3 holds per pending consultation (counted in
  `<session>.waits.<agentId>.json`, written only by that worker's own stops).
  The stop after that goes through, unchecked for edits too, as does every
  later stop while that consultation stays pending; it logs
  `subagent-stop-wait-cap`, and the orchestrator gets a report with no
  verdict in it. A consultation launched
  later gets 3 holds of its own.
- The main session's stop audit is unchanged on purpose: a launched
  consultation still satisfies it, because its verdict arrives as a
  notification turn after the turn being audited has ended.
- Policy rule 3 says the plan gate opens once the verdict is back. The worker
  policy no longer claims that a subagent's result never reaches the worker.

Verified live on Claude Code 2.1.341, before 1.14.0, from the raw hook
payloads of a Code Mode probe with a normal-session control run: the
`async_launched` response and its `agentId`, the advisor's `SubagentStop`
carrying that id as `agent_id` (also when a worker dispatched it), the
`TaskStop` `PostToolUse` payload and no `SubagentStop` after it, the early
plan-gate pass, and a worker that did not wait sending two DONE stops.
Verified live on 2.1.341 with an earlier 1.14.0 build of this branch:
`plan-gate-wait` for a launched advisor, then `plan-gate-pass` once its
verdict was back; and in every live run a subagent's result arrived only as
a task-notification, never through `Poll`. The feature-builder that built
1.14.0 ran outside Code Mode. Each of its advisor calls, sent without
`run_in_background`, came back as "Async agent launched successfully", and
each verdict reached it as a task-notification. `WAITING-ADVISOR`, the
cancelled and expired handling, the parallel-dispatch storage, the
notification-turn hold, the wait hold under `stop_hook_active` and the
wait-hold cap are unit-tested in `tests/run-tests.sh` only.

1.14.0 also enforces feature-crew's `feature-builder-code`,
`feature-builder-sonnet-code` and `feature-builder-deep-code` workers by
default, exactly like the other three.

### What this costs

Each consultation is one Fable dispatch at `high`, reading real files, so
expect minutes per consultation. Where the gates apply, a substantive turn
costs at most one or two: a plan review before leaving plan mode, and a
verification review at the end if the turn grew past the threshold without
one. Routine changes your tests verify need none, and Fable or Mythos
sessions skip both gates. Consulting early is cheaper than being held
later — a consultation anywhere in the same turn, plan review included,
satisfies the stop audit for that turn. If that cadence is too much for a
given project, `FABLE_ADVISOR_ENFORCE=nudge` keeps the reminders and drops
the gates.

1.22.0 drops the decision and planning prompt nudges on a Fable or Mythos session in `full` mode, where the plan gate and stop audit are skipped already (1.18.0). Stalled-fix and review nudges stay, `nudge` mode keeps all of them, and `FABLE_ADVISOR_PROMPT_NUDGE=1` brings them back. `/fable-advisor:status` and the policy header say so. No change on other models.

1.21.0 has workers judge the advisor's points instead of fixing whatever it flags: the worker policy and the worker hold say to check each point against the code, fix the ones that hold, and list each rejected one with its evidence in the final report; a point the worker cannot disprove counts as one that holds. The main-session hold is unchanged, and so are all gates and thresholds.

1.20.1 corrects two wordings. The agent description and this README no longer call the advisor a step up for Opus and Sonnet sessions (see [What the advisor adds to your session](#what-the-advisor-adds-to-your-session)), and the injected policy and the stop hold label a verdict degraded when MODEL is not the model dispatched, so a model you chose with `--model` is no longer mislabelled. No gate, threshold, default model or effort change.

1.20.0 adds `FABLE_ADVISOR_SILENT_AGENTS` (default `threat-crew:analyst,threat-crew:analyst-deep`, matched exactly): subagent types the hooks leave alone, with no worker policy, holds or nudges, and edits and dispatches that count for nobody; silent wins over `FABLE_ADVISOR_SUBAGENTS`. `/fable-advisor:status` shows the list. No change for any other agent type or for the main session.

1.19.2 adds `bin/consult_triggers.py`, a read-only report that splits the consults in `events.log` into gated (within 15 minutes after a stop hold, worker hold or plan gate in the same session; `--window` changes it) and voluntary, with the verdicts per group. No hook, policy or agent change.

1.19.1 adds `evals/`: five review-replay cases for `claude plugin eval` that replay real Change verdicts, with and without the plugin, to measure score and cost (see `evals/README.md`). No hook, policy or agent change.

1.19.0 brings the user CLAUDE.md fallback block to v2, worded like policy rule 1 since 1.17.0: consult when a fresh read is worth its cost, not for routine changes your tests verify. The next session start replaces a v1 block in place (text outside the markers is kept; a block you deleted stays deleted). Docs now say "set to 1" wherever a gate is kept on for Fable/Mythos sessions.

1.18.2: `FABLE_ADVISOR_STOP_AUDIT=0` on a Fable or Mythos session no longer brings back the pending-edits line, the resume/compact tally's consult line or (in `full` mode) the edit nudge; only `1` counts as keeping a gate on there.

1.18.1 follows up on same-tier sessions: on a Fable/Mythos session the pending-edits prompt line and the resume/compact tally's consult line no longer repeat (the count is kept), `nudge` mode still emits the plan nudge there, `/fable-advisor:status` and the policy header say the gates are skipped, and sidechain transcript rows no longer decide the session model.

1.18.0 skips the plan gate and the stop audit when the main session runs on
Fable or Mythos, since the Fable advisor is then the same tier as the session
and the review adds cost without a measured gain (2026-12-13 bench; "Unhobbling
agent harnesses"). Setting `FABLE_ADVISOR_PLAN_GATE` or `FABLE_ADVISOR_STOP_AUDIT`
to `1` keeps that gate on. The model is read from the session transcript; an
unknown model keeps the gates on. Each skip is logged (the plan-gate skip only when no consultation already passed it, since 1.18.1) as `plan-gate-skip` or
`stop-audit-skip` (the audit logs only when it would have held) with `reason=same-tier`. Workers, the edit tally, nudges, the
background gate and thresholds are unchanged. Found in the 2026-12-14 harness audit.

1.17.0 rewords policy rule 1 and the decision and plan prompt nudges to say
when a consult pays (a decision costly to reverse, a plan you are unsure of,
two failed fixes, a second opinion asked for) instead of listing mandatory
triggers; routine changes your tests verify do not need it. Gates, hooks,
thresholds and defaults are unchanged. Motivation: the 2026-12-14 prompt audit,
whose finding on required-specialist wording follows "Unhobbling agent
harnesses". The two-approaches and pre-commit triggers and the decision
nudge's "say whether you agree" are dropped; the CLAUDE.md fallback block stays
at its current version.

1.16.0 measures how often the advisor asks for changes: the `consult-done`
line in `events.log` gains `type=`, `verdict=` (`proceed`, `change`, `stop`,
`other` or `none`) and `model=`, so you can judge from real use whether the
gates pay off. The advisor's `VERDICT:` line must now start with Proceed,
Change or Stop, and the first word decides. Logging only: no gate, nudge or
default changed. The share of `change` is the `grep` pair under the
`events.log` description above.

1.15.0 applies "Unhobbling agent harnesses" (claude.dev, 2026-12-08): emphasis
and per-step reviews added cost without accuracy, one completion check on
finished work does the job. The main-session edit nudge is now off by default
where the stop audit and the prompt nudge cover it (`full` mode, stop audit
and prompt nudges on: the pending-edits prompt line flags edits spread over
turns, so with `FABLE_ADVISOR_PROMPT_NUDGE=0` the nudge stays on); set
`FABLE_ADVISOR_EDIT_WATCH=1` to bring it back. The edit tally is kept either
way. Git-ignored files (scratch notes, `.env`, build output) no longer count
toward the edit nudge, the pending-edits prompt line, the stop audit, the
worker hold, the resume/compact tally or `/fable-advisor:status` (which says
how many it left out). Git is asked about each file once per session: the
answers are kept in a state file per session, so a `.gitignore` change mid-session
takes effect in the next session. The advisor's description and the injected policies drop the boosters
("Use PROACTIVELY", "MUST BE USED", caps) and say instead when and why a
consultation pays off; every rule keeps its substance.

1.11.3 makes the relay rule explicit: the session quotes the advisor's MODEL,
VERDICT and RISKS lines word for word in a block quote before its own view
(the advisor labels them exactly), instead of paraphrasing them.
The second-stall (stalled-fix), decision, plan and edit-watch nudges used to ask only for the
VERDICT and now ask for the MODEL, VERDICT and RISKS quoted word for word.

1.11.2 leaves the review-diff and verify-log location to the worker prompt
(the injected worker policy and the worker hold no longer name the git dir,
which Claude Code's worktree guard sometimes refused), and the worker hold
also reads a `NEEDS-ANSWER` sent as the message of the worker's last
`SubagentHandback` call (reset by a later prompt or coordinator resume, and
overridden by a plain-text `DONE`).

1.11.1 stops false prompt nudges: a background-worker notice wrapped in a
leading `<system-reminder>`, a cross-session message and a side-session report
note are harness messages and get no nudge, bare `stuck` no longer reads as a
stalled fix, and bare `audit` no longer reads as a review request (`audit
this/the/my/our/it/that` still does).

## What the advisor adds to your session

On any session model, the advisor is a fresh second opinion, not a guaranteed
capability jump: a read-only, file-grounded review with none of the session's
accumulated assumptions, which Anthropic's Fable guidance rates above
self-critique. On an Opus or Sonnet session it also comes from a different
model; on a Fable session it is the same model. The gates
skip Fable and Mythos sessions, where a forced review showed no measured gain
(1.18.0); you can still consult there when you want one. As of 2026-12-22 a step up cannot be promised:
[Anthropic's launch post](https://www.anthropic.com/news/claude-opus-5-6)
scores Opus 5.6 above Fable 5.2 on two coding benchmarks (FrontierCode 2.0 Main 57.6 vs 50.2,
Terminal-Bench 4.1 73.0 vs 68.0), while Anthropic's
[model docs](https://platform.claude.com/docs/en/models/overview) still point
to Fable 5.2 for demanding reasoning and long-horizon agentic work.

So that the advisor is never a shallower look than a Fable session, 1.12.0's
PreToolUse hook gives a Fable session's advisor dispatches one effort level
above the session's own, never below the frontmatter `high`: a session at
`high` consults at `xhigh`, one at `xhigh` or `max` consults at `max`. It
reads the model and effort the session last actually ran with from its
transcript, so `/model` and `/effort` changes count; if either is unknown it
changes nothing. The Opus retry, health checks and workers are left alone, and
the hook sets no permission decision. Each raise is logged as
`event=advisor-effort` in `events.log`. A `max` consultation is slower; to cap
at parity instead, edit `advisor_effort` in `bin/advisor_hooks.py`.

## Security work and security-advisor

Since 1.13.0 the advisor hands security work over when the
[security-advisor](../security-advisor/README.md) plugin is installed. The
policy tells the session to send code review about security or defence
mechanisms, and system or vulnerability analysis, to
`security-advisor:reviewer` (a read-only reviewer pinned to Mythos) instead
of this advisor. Asked such a question directly, the advisor still answers
and adds a `ROUTE: security-advisor:reviewer` line. A dispatch to that
reviewer counts as the consultation for the plan gate, the edit watch and
the stop audit, so a security task is not asked for a second review on
Fable.

security-advisor needs CVP access to Mythos on the account. Without it that
plugin stands down and says so; nothing is handed over and the Fable advisor
handles security work as before. Without that plugin installed, nothing
changes.

## Fallback and substitution detection

If the dispatched model is unavailable or refused, the commands retry once on `opus` (or
`sonnet`, if the model that failed was already `opus` via a `--model`
override) and label the verdict "ADVISOR RUNNING DEGRADED" — a degraded
verdict is never presented as the judgment of the model you asked for. A
dispatch that *succeeds* on the wrong model is caught by the MODEL line the
advisor prints at the top of every verdict: the verdict is also degraded when
that line reports a model other than the one dispatched. The commands dispatch
Fable unless you pass `--model`, and a model chosen with `--model` is not
degraded when it answers as itself. The hooks' own instructions always name
Fable, so a review dispatched from them is degraded if any other model answers.
In the same way, `/fable-advisor:health` treats "answered as another model" as
degraded, not as operational. The injected policy carries the same
rules, so autonomous consultations handle a degraded verdict the same way
the commands do.

Since Claude Code 2.1.247 a successful-but-substituted dispatch is the
common failure, not the rare one, because Claude Code itself re-routes
subagents in several documented situations:

- **Safety-classifier fallback.** Fable models (5 and later) run safety
  classifiers, most often on cybersecurity and biology content. A flagged
  request is re-run automatically — cyber on Opus 4.8, bio on Opus 5 — with
  a notice in the transcript. Security-flavored consultations are the
  likeliest trigger.
- **`fallbackModel` chain.** If you configure one, an overloaded or
  unavailable model no longer ends the subagent; it continues on the next
  model in the chain.
- **Usage-credits consent.** On plans where Fable bills to usage credits,
  dismissing the consent prompt continues the turn on your default model.
- **Forced subagent model.** `CLAUDE_CODE_SUBAGENT_MODEL` no longer
  overrides an agent's `model:` (since 2.1.251); only
  `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` does.

In all four cases the MODEL line is the signal. `/tasks` also shows the
model and effort each subagent actually ran on, which is a useful
cross-check when a verdict looks off.

## The four layers, in increasing reliability

1. **Agent description** — Claude Code's own delegation heuristic reads the
   trigger conditions in `agents/advisor.md` ("Consult it when a fresh,
   file-grounded read is worth its cost …") and why
   a consultation pays off there. Autonomous, not guaranteed.
2. **Hooks** — the policy is in context every session and after every
   compaction, prompts that call for advice are flagged as they arrive, and
   the plan gate and stop audit refuse to let the two most consequential
   moments pass unadvised. Strongly steered, with hard stops.
3. **User CLAUDE.md block** — written for you. Plugins have no install
   hook, so the first session that starts on a device (`SessionStart` with
   source `startup`) appends a short block to your **user-level**
   `${CLAUDE_CONFIG_DIR:-~/.claude}/CLAUDE.md` — never a project's CLAUDE.md —
   between `<!-- fable-advisor:begin v2 -->` and `<!-- fable-advisor:end -->`.
   It is a fallback for sessions where the hooks did not run: it says to
   consult `fable-advisor:advisor` when a fresh read is worth its cost (a
   decision costly to reverse, a multi-file plan you are unsure of, repeated
   failed fixes, a second opinion asked for) and not for routine changes your
   tests verify, and that an injected
   `[fable-advisor]` policy (the session policy, or a worker's) is
   authoritative whenever one is in context, so the two never conflict. It
   names no thresholds; the hooks own those. That first session's context
   says where the block went, and it takes effect from the next session
   (CLAUDE.md is read before hooks run).

   It is written once. A stamp in `FABLE_ADVISOR_HOME/claude-md.json` records
   the target path and block version, so if you delete the block it is
   **not** re-added. When a plugin update changes the block, an older
   version is replaced in place at the next startup. The text between the
   markers belongs to the plugin: edits there are lost on an update, so keep
   your own lines outside them. Nothing outside the
   markers is ever touched, a missing config dir is never created, and
   resume, clear and compact never write. `FABLE_ADVISOR_CLAUDE_MD=off` (or
   `FABLE_ADVISOR_ENFORCE=off`) stops the automatic write;
   `/fable-advisor:claude-md` shows the block's state, `install` writes or
   refreshes it even after you removed it, and `remove` deletes it (with the
   blank line it added; a file that had no final newline keeps the one added
   before the block) and keeps it from coming back. A stamp that cannot be
   read counts as "removed", never as "not written yet". A stray begin
   marker with no end marker anywhere in the file — say, in your own notes
   about this plugin — makes the file count as malformed: it is never
   rewritten, the automatic write stops, and `status` says so. There is no
   uninstall hook, so run `/fable-advisor:claude-md remove` before you
   uninstall the plugin; a leftover block is inert ("when the plugin is
   enabled") but stays in the file.

   On Windows the path is resolved like the rest of the plugin: a Git Bash
   `CLAUDE_CONFIG_DIR=/c/Users/you/.claude` is read as `C:/Users/you/.claude`,
   and the stamp compares paths case- and slash-insensitively. A CRLF file
   gets a CRLF block, a UTF-8 BOM is kept (and never added), and everything
   outside the markers stays byte for byte. A symlinked CLAUDE.md (dotfiles)
   keeps its link; the real file is updated. Writes are atomic; if the file
   is locked by an editor or antivirus, the hook retries briefly, then gives
   up without stamping, so the next startup tries again.

4. **Slash commands** — `/fable-advisor:consult` and
   `/fable-advisor:review-plan` when you want the consultation now,
   deterministically.

## About the built-in advisor being unavailable

Claude Code's built-in advisor tool and this plugin use different dispatch
paths. The built-in tool is silently *not attached* — `/advisor` and a
notification say so — when its pairing check fails, and the most common
reason since Fable 5.1 shipped is the pairing itself: a Fable main
model accepts only a Fable advisor, so a saved `advisorModel` of `opus`
or `sonnet` stops applying the moment you switch the session to Fable. The
other documented reasons are an organization `availableModels` allowlist
that excludes the advisor, the Fable usage-credits consent not yet
accepted, feature-flag fetching turned off (for example by
`DISABLE_TELEMETRY`), `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1`, and providers
other than the Anthropic API (Bedrock, Vertex, Foundry, and gateways that
don't forward the request intact).

This plugin sidesteps the pairing check, because a subagent's own model is
never paired against the session's. Two things to know if you keep both
paths: subagents inherit a configured `advisorModel` and re-run the pairing
check against their own model, so with `advisorModel: fable` set, the
plugin's Fable advisor may itself consult the built-in advisor mid-verdict
(`/advisor off` gives you one consultation per verdict). And if Fable is
blocked at the account level, no plugin can conjure it — the two hard blocks
are a model-access limit on the account, and zero data retention: Fable
models (5 and later) require 30-day retention and return a 400 to ZDR organizations
unless Anthropic has expressly authorized them. In both cases the fallback
keeps the advisory workflow alive on Opus and labels every degraded verdict
so you never mistake Opus judgment for Fable judgment.

## License

[MIT](../../LICENSE) © Aziz (z13z4ck)
