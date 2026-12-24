<p align="center">
  <img src="assets/banner.svg" alt="z13z4ck-plugins: Claude Code plugins for second opinions, background feature work, pausing agents mid-task, security review on Mythos, ICM workspaces and defensive threat cases" width="100%">
</p>

# z13z4ck-plugins — Claude Code plugin marketplace

Six plugins for running Claude Code on bigger work: a second-opinion advisor
that the harness actually makes the model use, a crew of background workers
that build features on their own branches while you keep talking, a way to
freeze an agent mid-task and pick it up later, a security reviewer on Mythos for code review and vulnerability
analysis, a crew of reader-mode analysts for defensive CVP work (malware, incident and detection cases) checked by that Mythos reviewer, and the icm-architect skill for building folder-structured ICM
workspaces that any agent can walk.

```
/plugin marketplace add z13z4ck/claude-plugins
```

| Plugin | What it does |
|---|---|
| [fable-advisor](plugins/fable-advisor/README.md) | A read-only second-opinion advisor on Fable (the `fable` alias — Fable 5.2 today) with a labelled Opus fallback, plus hooks that enforce consulting it: policy at every session start, `ExitPlanMode` gated, unadvised multi-file turns held for review (the plan gate and hold are skipped on Fable/Mythos sessions) — inside background workers too |
| [feature-crew](plugins/feature-crew/README.md) | Turn one session into an orchestrator: features you ask for are built by background Sonnet or Opus workers (Fable is the advisor only), each on its own `crew/*` branch in its own worktree, while your conversation stays free — with one climb to a deep (Opus `xhigh`) worker when one fails its checks |
| [pause-resume](plugins/pause-resume/README.md) | Freeze a running agent between tool calls and thaw it later with context intact — for moving locations, losing connectivity, or sleeping the laptop mid-task |
| [security-advisor](plugins/security-advisor/README.md) | Routes security code review and vulnerability analysis to a read-only reviewer pinned to Mythos (needs CVP access), while normal development keeps its usual advisor; a hook labels any review not provably run on Mythos NOT CROSS-CHECKED, and without access the plugin stands down |
| [icm-architect](plugins/icm-architect/README.md) | The [icm-architect](https://github.com/RinDig/icm-architect) skill (MIT), vendored: designs a process or body of knowledge into an ICM workspace (folder structure as agent architecture) or restructures a folder, repo or vault into one; no hooks, loaded when a request matches it |
| [threat-crew](plugins/threat-crew/README.md) | Defensive security cases under CVP Defense Access in a private case repo: intake refuses out-of-scope work, a static extractor dumps samples it never runs and a scanner goes over source code and configuration, read-only Opus analysts (one, or several in parallel with a lead that challenges them) write the report and rules, the Mythos reviewer reviews every deliverable, and a gate proves by sha256 that what you deliver is what Mythos reviewed; hooks guard samples, writes, network use and subagents (an accident guard, not containment) |

**How they fit together.** fable-advisor and feature-crew are built to run
side by side: the orchestrator hands features to workers, each worker
consults Fable on its own design calls and gets its diff reviewed before it
reports, checks each point Fable raises instead of just obeying it, and fable-advisor's hooks hold any worker that tries to finish a
large change unreviewed.
pause-resume works with any of them. security-advisor sits beside
fable-advisor: security code review and vulnerability analysis go to its
Mythos reviewer (on accounts with CVP access to Mythos), and everything else
keeps the advisor it already had. icm-architect is a plain skill with no
hooks: use it on its own to map a large repo or structure a repeating
pipeline, and a feature-crew brief can point workers at the map it builds.
threat-crew needs security-advisor: its gate accepts a deliverable only once
that Mythos reviewer has confirmed the file's exact sha256. Run it in its own
private case repo, not alongside feature-crew (the two orchestrators do not
coordinate); fable-advisor 1.20.0 and later leaves its analysts alone.

**advisor-select was retired.** For a one-off choice of advisor model, use
`/fable-advisor:consult --model <opus|sonnet|haiku|fable> <question>`; there
is no per-session model setting any more. Remove an installed copy with
`claude plugin uninstall advisor-select@z13z4ck-plugins`.

# fable-advisor — a Fable second opinion the harness makes you use

<p align="center">
  <img src="assets/fable-advisor.svg" alt="Your session passes through enforcement hooks (policy, plan gate, opt-in edit watch, stop audit) to a read-only Fable advisor that returns a MODEL, VERDICT and RISKS card, with a labelled Opus fallback" width="100%">
</p>

Run your session on any model. Consult a read-only Fable advisor — dispatched
through the `fable` alias, so Fable 5.2 on Claude Code 2.1.321+, at `high`
reasoning effort with `xhigh` a one-line opt-up — for architectural
decisions, plan reviews, and stalled debugging. It is a replacement path for
sessions where Claude Code's built-in advisor tool is not attached (a Fable
main model accepts only a Fable advisor, so a saved Opus advisor silently
stops applying): the plugin dispatches Fable through the standard
subagent mechanism instead, and degrades to Opus with a clear label if Fable
itself is refused. Whatever model the session runs, the value is a
fresh-context, file-grounded second look, not a guaranteed capability jump.

```
/plugin install fable-advisor@z13z4ck-plugins
/fable-advisor:health               # run this FIRST — confirms Fable is reachable
/fable-advisor:consult <question>   # second opinion (--model <alias> to override once)
/fable-advisor:review-plan          # critique the current plan before executing it
/fable-advisor:status               # consultations this session, unreviewed edits, active hooks
```

Consultation is enforced, not just suggested. Hooks put the advisor policy in
context at every session start and after every compaction, flag prompts that
call for advice as they arrive (not background-agent or other-session
notices), deny `ExitPlanMode` until the plan has been
sent to the advisor, and hold a turn that edited four or more files
unadvised once at its end, asking for a verification review of the
finished change before it finishes (Bash heredocs and `sed -i` count;
git-ignored files such as scratch notes do not). On Fable or Mythos sessions the plan gate and
the hold are skipped (a review there adds cost without a measured gain) unless `FABLE_ADVISOR_PLAN_GATE=1` or
`FABLE_ADVISOR_STOP_AUDIT=1` (the review reminders follow the latter). A mid-turn nudge at four
files is opt-in (`FABLE_ADVISOR_EDIT_WATCH=1`), and on by default only
where the stop audit or prompt nudges are off (not on Fable/Mythos sessions), or in `nudge` mode. Background workers — by default
feature-crew's six: `feature-builder`, `feature-builder-sonnet` and
`feature-builder-deep`, and their Code Mode variants
`feature-builder-code`, `feature-builder-sonnet-code` and
`feature-builder-deep-code` — get their own policy, tally and
end-of-run hold inside their worktrees, and their reviews never count for
the session that started them. `FABLE_ADVISOR_ENFORCE=nudge` keeps the
reminders and drops the gates.

Every verdict opens with a MODEL line, so a silently substituted model can't
pass as Fable — including when Claude Code's own safety-classifier fallback
or `fallbackModel` chain re-runs the subagent on Opus. The health check
treats "answered as another model" as degraded, not operational, and a
failed dispatch retries once on a fallback labelled "ADVISOR RUNNING
DEGRADED". Hook table, configuration and the auto-written CLAUDE.md block:
[plugins/fable-advisor](plugins/fable-advisor/README.md).

# feature-crew — one session as an orchestrator for background feature work

<p align="center">
  <img src="assets/feature-crew.svg" alt="An orchestrator session dispatches background feature-builder workers on Sonnet, Opus or a deep Opus xhigh tier, each in its own worktree on a crew branch; workers consult the Fable advisor, check its points and report DONE, which a gate confirms by re-running the checks, or NEEDS-ANSWER which you answer and the worker resumes" width="100%">
</p>

Talk to one session; it hands each feature or revision to a background
`feature-builder` worker on its own `crew/<slug>` branch in an isolated
worktree, and your conversation stays free. The main session keeps a roster,
shown as a Worker | Tier | Branch | Status table after every worker event,
relays a worker's `NEEDS-ANSWER` question to you, resumes that same worker
with your answer, and reports each `DONE` with branch, changes, what was
verified per acceptance criterion and the advisor's verdict. It does not take
`DONE` on trust: a gate script re-runs the brief's full verify command at the
branch's committed head and reports `GATE: PASS` or `GATE: FAIL`. With
fable-advisor installed, workers consult it themselves — on design calls,
stalled bugs, and a review of any diff of four or more files — and the main
session checks that verdict before reporting. A worker that disagrees with an
advisor point lists it as `rejected:` with its evidence; you see it word for
word, and the branch is not ready to merge until you accept it. Nothing is merged, pushed or
deleted unless you ask.

Each feature goes to one of three workers running the same prompt: Sonnet
for well-scoped briefs, Opus at `medium` by default, and the deep tier (Opus
at `xhigh`) for migrations, data models, concurrency, performance, security
and cross-cutting refactors. From 0.6.0 no worker runs on Fable: Fable is
the advisor only. Workers plan a check per acceptance criterion before
coding, and a model-check hook flags any worker that ran off its tier's
model as WORKER FELL BACK TO <model>. A worker whose checks still fail after
one resume is handed once to `feature-builder-deep` on `crew/<slug>-deep`;
if that fails too, you are asked, with a fresh deep worker at `max` effort as
one option (Claude Code 2.1.292 or later). Each tier also has a Code Mode variant
(`feature-builder-code`, `-sonnet-code`, `-deep-code`), used by default
when the session itself runs in Code Mode (otherwise only on request). Run the orchestrator session itself on
Opus at `medium` or `high`: it runs on every turn and mostly routes and
relays, while Fable's judgment reaches the work through the advisor, which
workers consult before decisions and before DONE and the main session
dispatches for fallback reviews and undecided brief choices.

```
/plugin install feature-crew@z13z4ck-plugins   # project scope recommended
```

No commands to learn — install, restart, and talk normally. The policy turns
every session where it is active into an orchestrator, so enable it per
project (`FEATURE_CREW=off` in user settings, `on` where you want it); it
stays inactive outside a git repository. After a resume it lists the
`crew/*` branches that exist, since workers stop when their session ends.
At every session start it injects a compact core of the orchestrator rules, kept under
Claude Code's 10,000-character hook-output cap, and points the session at
the full policy file. Workers keep their review diff and verify log under
`/tmp/crew/<slug>/`, and a worker that ends without a report is asked for
it once. A 45-minute background keep-alive keeps the main session's 1-hour
prompt cache warm while workers run and for about 2 hours after the last
activity; it stays off in unattended `claude -p` runs and in Code Mode
sessions, and `FEATURE_CREW_KEEPALIVE=off` turns it off. A short rules
refresher on every 10th prompt is off by default
(`FEATURE_CREW_REFRESH=on` turns it on).
Use feature-crew 0.17.0 with fable-advisor 1.21.0: with an older version of
either, workers get conflicting instructions about advisor points.
Limits and worktree housekeeping:
[plugins/feature-crew](plugins/feature-crew/README.md).

# pause-resume — stop an agent mid-task and come back to it

<p align="center">
  <img src="assets/pause-resume.svg" alt="A timeline of tool calls with a frozen gap between two of them, held by a PreToolUse hook with no network traffic and context intact, resuming when wifi returns" width="100%">
</p>

You cannot pause an agent mid-API-call, but an agent spends most of its life
*between* tool calls — and Claude Code waits for a `PreToolUse` hook to finish
before each one. So the hook doesn't finish. Nothing runs, no request goes to
the API, and the whole conversation stays resident in the process. Clear the
flag and the agent carries on with every byte of context it had, unaware
anything happened.

```
/plugin install pause-resume@z13z4ck-plugins
/pause-resume:install-cli          # pausing has to come from outside the session
```

```bash
agent-pause pause --until-online   # freeze now, thaw itself when wifi returns
agent-pause pause --in 10m         # keep working, freeze when I leave
agent-pause resume                 # continue
agent-pause status                 # what is held, at which tool, for how long
```

Because a freeze makes no network traffic, there is no connection to drop;
because it is a sleeping poll loop, suspending the machine suspends it too.
When a session dies before you could pause it, `/pause-resume:recover` rebuilds
a resume brief from the transcript Claude Code was writing to disk all along.
How it fails safe when the hook itself is killed:
[plugins/pause-resume](plugins/pause-resume/README.md).

# security-advisor — security review and vulnerability analysis on Mythos

<p align="center">
  <img src="assets/security-advisor.svg" alt="Your session passes through routing hooks (policy at start, security prompt watch, model check, hold on unreviewed work) to a read-only reviewer pinned to Mythos that returns MODEL, VERDICT, FINDINGS and RISKS; a review not provably run on Mythos is labelled NOT CROSS-CHECKED, and normal development keeps its usual advisor" width="100%">
</p>

Run your session on any model and send two kinds of work to a read-only
reviewer pinned to a Mythos model: code review about security or defence
mechanisms, and system or vulnerability analysis (a known CVE, a non-CVE
weakness or a suspected zero-day). Normal development is left alone.
**Requires CVP access to Mythos on the account.** Without it the plugin
stands down and security work stays with your usual advisor.

```
/plugin install security-advisor@z13z4ck-plugins
/security-advisor:review <files, dirs or "the current diff">   # security review or vulnerability analysis
/security-advisor:health                                       # confirm the reviewer answers on Mythos
/security-advisor:status                                       # pending reviews and what was confirmed
```

A session-start policy and a prompt hook route security work to the
reviewer; you can also call it directly. The reviewer reports each weakness
with its location, class, impact, severity and fix direction, and stays
defensive: no working exploit code. Mythos has no model alias, so the
reviewer is pinned to a full model ID in its own definition
(`SECURITY_ADVISOR_MODEL` moves it to another release) and there is no
fallback: a hook reads the reviewer's transcript, and a review that did not
provably run on Mythos is labelled **NOT CROSS-CHECKED**. A security prompt
with no confirmed review holds the turn once. With fable-advisor 1.13.0 or
later, the Fable advisor hands security questions over and counts the Mythos
review as its consultation. Limits and data handling:
[plugins/security-advisor](plugins/security-advisor/README.md).

# icm-architect — folder structure as agent architecture

<p align="center">
  <img src="assets/icm-architect.svg" alt="You ask (ICM this, map this repo, audit this folder); the icm-architect skill builds or restructures a workspace from three primitives (sequence, shelf, catalog), with a check at every step, producing plain folders and markdown: AGENTS.md, CONTEXT.md, a shared factory, numbered stages and an optional repo map, which pass when an agent with no memory can orient from the files alone" width="100%">
</p>

The [icm-architect](https://github.com/RinDig/icm-architect) skill (MIT, copyright Jake Van Clief), vendored at a pinned commit. It designs a process, idea or body of knowledge into an ICM workspace, or restructures an existing folder, repo or vault into one: numbered folders carry the order, a `CONTEXT.md` per step carries its contract, and every step ends at a check. No hooks; Claude loads it when a request matches.

```
/plugin install icm-architect@z13z4ck-plugins
```

Best fits: mapping a large repo you don't hold in your head, and repeating non-code pipelines. It is not a feature-crew default. Details, the adopted upstream fixes and the local patches: [plugins/icm-architect](plugins/icm-architect/README.md).

# threat-crew — defensive CVP cases, reviewed on Mythos

<p align="center">
  <img src="assets/threat-crew.svg" alt="A defensive case runs left to right: intake declines anything outside CVP Defense Access; evidence is samples, dumped and never run, or source code, configuration and logs, read in place; up to four read-only Opus analysts work on it in parallel, one file each, or a single analyst takes a simple case; a lead analyst tries to refute their findings and writes the deliverables; the Mythos reviewer reviews each one; a case gate checks every sha256 against what Mythos reviewed. Guard hooks around it are an accident guard, not containment" width="100%">
</p>

Turn one session, in a **private case repo**, into an orchestrator for
defensive work under CVP **Defense Access**: security operations, incident
response, malware analysis, detection engineering and vulnerability triage.
Intake declines Red Team work and refuses prohibited work. The evidence can be
source code, configuration, logs or samples: a static extractor
dumps each sample (strings, hexdump, headers, archive listings) without ever
running it, and a pattern scanner gives a first pass over source and
configuration. A reader-mode Opus analyst (Read, Grep, Glob and Write only,
bound to its own case folder) writes the report, IOCs and YARA or Sigma rules,
citing an evidence line for every finding. When the evidence splits, up to four
analysts work on one case in parallel and a lead challenges and merges their
findings. For confirmed findings in source code it can add a fix brief that you
hand to feature-crew in the code repo.

```
/plugin install threat-crew@z13z4ck-plugins
/threat-crew:init            # in a PRIVATE case repo; read the diff and commit it
/threat-crew:health          # pre-engagement checks
/threat-crew:case <request>  # intake, dumps and scan, brief, analyst or lanes
```

security-advisor's Mythos reviewer reviews every deliverable, and
`bin/case-gate.sh` prints `GATE: PASS` only when the evidence resolves, the
prose carries no live indicator or link, the rules compile and hit, every file's
sha256 equals the one Mythos confirmed, and every git remote is listed and
private. Guard hooks keep every agent away from the samples store, deny web
access, network clients and unlisted subagents, and lock an analyst out after
three denials; they are an accident
guard, not a security boundary, so dynamic work belongs on your own VM (an
optional ssh broker reaches one). Setup, the CVP boundaries, the gate rules and
the honest limits: [plugins/threat-crew](plugins/threat-crew/README.md).

## Requirements

- Claude Code 2.1.321 or later for Fable 5.2 through the `fable` alias
  (`claude update`); 2.1.257 to 2.1.320 give Fable 5.1. Restart after installing or updating a plugin: hooks
  load at session start.
- security-advisor needs CVP access to Mythos on the account; without it
  the plugin stands down and hands nothing over.
- threat-crew needs security-advisor 0.3.0 or later with that CVP access
  (Defense Access tier), Python 3.9+, bash and git, and a private case repo.
  Its broker's optional host tools (yara, capa, oletools and others) run only
  when installed; the VM backend needs your own analysis VM reachable over ssh.
- fable-advisor's and security-advisor's hooks need Python 3 on `PATH` (`python3`, or `python` /
  `py -3` on Windows); without it they are a silent no-op.
- feature-crew needs a git repository; its hook needs only bash and git.
  pause-resume's pause and resume need only bash; the resume brief it writes
  when a session is cut off needs Python 3.
- icm-architect's optional scripts (`links.py`, `index.py`, `quotes.py`,
  `viz.py`) need Python 3; the skill works without them. The graph page
  `viz.py` writes loads cytoscape and marked from jsDelivr, pinned by SRI hash.
- Windows is not supported yet. None of the plugins has been tested in a live
  session there, and the test suites of all but pause-resume still fail on
  Windows in CI. Use macOS or Linux for now.
- Claude Code only. The plugins are built from hooks, agents and scripts in
  `bin/`, which the claude.ai and desktop chat apps ignore or refuse, so they
  are not listed in Anthropic's plugin directory. Install them from this
  marketplace (`/plugin marketplace add z13z4ck/claude-plugins`).
- Code Mode (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1`) is experimental and is
  verified on Claude Code 2.1.341, with long background commands probed on
  2.1.355. From feature-crew 0.11.0, workers in a
  Code Mode session use Code Mode by default; from 0.14.0, frontend or
  browser-driven work (headless Chrome, Playwright and the like) goes to a
  normal worker instead; from 0.18.0, long test runs and dev servers stay in
  Code Mode (see
  [plugins/feature-crew](plugins/feature-crew/README.md)). Code Mode is per
  session: a worker gets it only when the main session runs in Code Mode.

## Development

Each plugin with hooks has a self-contained test suite that never touches
real session state, and icm-architect has one for its vendored scripts and
`update.sh`:

```bash
bash scripts/check.sh                 # every suite in parallel, plus the manifests
bash scripts/check.sh feature-crew    # one plugin's suite
```

It also runs `claude plugin validate --strict` when `claude` is on `PATH`. CI
runs the same script on macOS, Linux and Windows for every pull request;
Windows failures do not block.

## License

[MIT](LICENSE) © Aziz (z13z4ck). The vendored icm-architect skill keeps its own
[MIT licence](plugins/icm-architect/skills/icm-architect/LICENSE) © Jake Van Clief. The README artwork in
`assets/` embeds the Inter font, © The Inter Project Authors, and JetBrains Mono,
© The JetBrains Mono Project Authors, both under the SIL Open Font License 1.1
([Inter](assets/Inter-OFL.txt), [JetBrains Mono](assets/JetBrainsMono-OFL.txt)).
