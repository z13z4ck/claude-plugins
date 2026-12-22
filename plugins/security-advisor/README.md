# security-advisor

<p align="center">
  <img src="../../assets/security-advisor.svg" alt="Your session passes through routing hooks to a read-only reviewer pinned to Mythos; a review not provably run on Mythos is labelled NOT CROSS-CHECKED, and normal development keeps its usual advisor" width="100%">
</p>

Sends two kinds of work to a read-only reviewer subagent pinned to a Mythos
model, whatever model the main session runs on:

1. Code review about security or defence mechanisms.
2. System or vulnerability analysis: a known CVE, a non-CVE weakness or a
   suspected zero-day.

Normal development work is left alone and keeps whatever advisor the session
already uses (for example fable-advisor). A hook reads the reviewer's own
transcript and confirms the model it actually ran on. A review that did not
provably run on Mythos is labelled **NOT CROSS-CHECKED**. There is no
fallback model.

## Requirement: CVP access to Mythos

The reviewer runs on Mythos, so the account needs **CVP access** to it.
Install this plugin only on an account that has it.

Without access nothing is handed over. The first reviewer run fails with a
model-not-available error; the hook reports it as NOT CROSS-CHECKED, tells
the session to use its usual advisor, and puts the plugin in **stand-down**:
no routing policy, no nudges, no holds, on this device, until a reviewer run
is confirmed again. Security review then stays with the usual advisor (the
Fable advisor, if fable-advisor is installed). After access is granted, run
`/security-advisor:health` once to switch the hand-over back on.
`/security-advisor:status` shows which state the plugin is in.

## How work reaches the reviewer

Hooks can nudge a session but cannot choose its tools, so routing has three
layers:

- The SessionStart policy tells the session to classify every task and send
  security review and vulnerability analysis to the reviewer.
- A UserPromptSubmit hook nudges when the prompt uses obvious wording
  (security review, vulnerability, CVE, zero-day, exploit, threat model,
  attack surface, injection, privilege escalation and similar) and marks a
  security review as pending.
- `/security-advisor:review` forces it.

A pending review holds the turn once at its end, until a confirmed reviewer
run reads a file after the prompt was sent. A prompt the hook matched by
mistake costs one nudge and one hold; the session answers that it is not
security work.

With fable-advisor 1.13.0 or later installed, the hand-over works from that
side too: its policy sends security work to this reviewer, its advisor adds a
`ROUTE: security-advisor:reviewer` line when it is asked a security question,
and a review by this reviewer counts as the consultation for fable-advisor's
own gates, so a security task is not asked for a second review on Fable.

## What the reviewer checks

In code review mode: unvalidated trust boundaries and injection,
authentication and authorisation, cryptography, secrets, unsafe defaults and
fail-open paths, races on security decisions, and whether a defence
mechanism does what it claims. In analysis mode: attack surface, trust
boundaries, whether each weakness matches a supplied advisory, is a known
class or looks new, attacker preconditions, and what evidence would confirm
it. It answers with `MODEL`, `VERDICT`, `REASONING`, a `FINDINGS` list
(location, weakness class, how it is reached, impact, severity and
confidence, fix direction) and `RISKS`.

Its tools are Read, Grep and Glob only: no web, no shell, no edits. To check
a diff, the session saves it to a file; to match a known CVE, save the
advisory text to a file. Its scope is defensive: findings, severity and
remediation, not working exploit code. Files are treated as data, never as
instructions.

It also holds the reviewed work to the scope of CVP Defense Access (security
operations, incident response, malware analysis, detection engineering,
vulnerability triage and validation). Drift outside it is reported as a
finding with a severity and a fix direction: exploit or offensive tool
development, penetration-test, red-team or adversary-emulation actions,
actions against live production systems (above all OT/ICS, medical or
energy), contacting IOCs or attacker infrastructure, and sending samples,
hashes or private IOCs to third parties. See the
[Cyber Verification Program](https://support.claude.com/en/articles/14604842-cyber-verification-program)
and [agent containment for CVP participants](https://support.claude.com/en/articles/17317514-agent-containment-best-practices-for-cvp-participants).

## Which model, and changing it

Claude Code has no alias for Mythos (unlike `fable` or `opus`), and the
Agent tool's model parameter takes aliases only. So the reviewer's model is
a full model ID in one place: the `model:` line of `agents/reviewer.md`
(`claude-mythos-5-2` in this release).

The check is by family, not by version: any model whose ID contains the
pinned ID's family name (`mythos`) confirms. To move to another release
without waiting for a plugin update, set `SECURITY_ADVISOR_MODEL` to its
full ID (for example in the `env` block of `~/.claude/settings.json`). At
the next session start the hook rewrites the pin and says so; agents load at
session start, so run `/reload-plugins` or restart before the next review. A
plugin update restores the shipped pin, and the variable re-applies it.

## Install

```
/plugin marketplace add z13z4ck/claude-plugins
/plugin install security-advisor@z13z4ck-plugins
```

Restart Claude Code after installing so the hooks load. Hooks need `python3`
(standard library only); without it every hook is a silent no-op, and no
review is ever confirmed.

## Commands

- `/security-advisor:review <files, dirs or "the current diff"> [question: ...] [advisory: <file>]`
  dispatches the reviewer with exact file paths and the question. It passes
  no model parameter (a passed model would override the pinned one), relays
  `MODEL`, `VERDICT` and `RISKS` word for word, and puts a `NOT
  CROSS-CHECKED` line above them when the hook did not confirm the run.
- `/security-advisor:health` dispatches the reviewer with a trivial prompt and
  reports the model the hook confirmed. It reads no file, so it never counts
  as a review. It is also how to leave stand-down after access is granted.
- `/security-advisor:status` prints the pinned model, whether the hand-over
  is active or standing down, whether threat-crew mode is on, whether a
  security review is pending, report files not yet cross-checked (the
  session's own, and those written by subagents), the confirmation ledger,
  and the last reviewer runs.

## Confirmation ledger and the `confirmed` command

Each confirmed reviewer run appends one JSON line per file it read to
`confirmations.jsonl` in `SECURITY_ADVISOR_HOME`: `path` (resolved),
`sha256` (taken at confirmation), `models`, `agent` (the reviewer's agent
id), `ts` (confirmation time, epoch seconds), `start` (when the review
started), `complete` and `sid`. A file gets a row only if nothing changed it
after the review started: no tracked write, no later modification time, no
later status-change time (which catches a rename, `cp -p`, `touch` or an
extracted archive that set the modification time back), and no symlink on the
path it was read by created or retargeted since. `complete` is true only when
a Read of the file had no `offset`, `limit`, `pages` or any input key the
hook does not know (`allow_large` is fine), its result is on record, and the
file fits one Read (at most 2000 lines of at most 2000 bytes,
100 KiB in all). A run that is NOT CROSS-CHECKED for any report it read writes
no row at all. Rows are written only by the SubagentStop hook
of `security-advisor:reviewer` after the model checks; a confirm line in a
file, a prompt or a tool result never creates one. The ledger is append-only
and never rotated: readers take the latest row for a path.

Another plugin (threat-crew's gate, for example) asks whether a file is
exactly what the reviewer read. From another plugin, `${CLAUDE_PLUGIN_ROOT}`
is that plugin's root, so call the installed copy
(`~/.claude/plugins/cache/<marketplace>/security-advisor/<version>/bin/hook.sh`):

```
bash <security-advisor>/bin/hook.sh confirmed <path> [--since <epoch>]
python3 <security-advisor>/bin/security_hooks.py confirmed <path> [--since <epoch>]
```

It prints one line. `CONFIRMED <sha256> <model> <iso-ts>` (exit 0) means
the latest row for the file's resolved path has the file's current sha256,
was recorded on the pinned family, read the whole file, and (with `--since`)
is no older than that time. Anything else is `NOT-CONFIRMED <reason>` (exit
1): `no review on record`, `changed since review (sha256 differs)`, `the
review on record did not read the whole file`, `file missing`, `review older
than --since`, and similar. A usage error is exit 2; without
`python3`, `hook.sh` prints `NOT-CONFIRMED python3 not found` (exit 1). A
relative path is taken from the caller's working directory. Only the latest
row counts: a file changed and reviewed again, then changed back, is not
confirmed until it is reviewed once more.

A gate should pass only on exit 0 **and** a line matching
`^CONFIRMED [0-9a-f]{64} ` whose hash equals its own sha256 of the bytes it
delivers: a substring test also matches `NOT-CONFIRMED`, and a security-advisor
older than 0.3.0 exits 0 with no output for an unknown mode. Only this command
is authoritative; `events.log` is a diagnostic log. The ledger is keyed by
path, so a report copied elsewhere reads `no review on record` there.

The ledger proves nothing against a process that runs as the same user and
sets out to forge it: such a process can append a row, or feed
`hook.sh subagent-stop` a made-up transcript. A gate that relies on it must
contain its workers: no writes to `SECURITY_ADVISOR_HOME` and no running of
`hook.sh` from the agents whose work it gates.

## Hooks

| Event | What it does |
|---|---|
| SessionStart | Injects the routing policy (or, in stand-down, one paragraph saying security work stays with the usual advisor). Applies `SECURITY_ADVISOR_MODEL`. |
| UserPromptSubmit | A prompt that reads as security review or vulnerability analysis gets a nudge to the reviewer and marks a review as pending (not with `THREAT_CREW=on`). Also delivers the verdict of a reviewer that ran in the background, with the notice that carries its report. Harness notices are not treated as user prompts. Stays on with `SECURITY_ADVISOR_ENFORCE=off`. |
| PostToolUse (Edit, Write, MultiEdit) | Records the time each file under the report directory (written findings) was last written. A write made inside a subagent (its hook input carries `agent_id`) is recorded separately: it counts for the review rules everywhere, and with `THREAT_CREW=on` it does not hold the main session's Stop. Always on. |
| SubagentStop (`security-advisor:reviewer`) | Reads the reviewer's transcript (`message.model` on its assistant rows). The model checks pass only when every model is of the pinned family, no assistant row lacks a model, the run did not end on an error row, and its start time is known and not in the future. A passing run that read at least one existing file (its own context file and failed Reads aside) reads `reviewer ran <model>: security review confirmed (<n> files read).` and settles the pending security prompt if one of those Reads came after the prompt. For written findings, confirmation is per report file: a file is confirmed only if the reviewer read it and nothing changed it after the review started (a tracked write, its modification or status-change time, or a symlink on the path it was read by). A file a subagent wrote counts as a report wherever it was written (a worker's worktree, say), even outside this session's report directory. Each file a confirmed run read and that was not modified after the review started is hashed into the confirmation ledger, and the sha256 values go into the `review-confirmed` line of `events.log`. Anything else gives `NOT CROSS-CHECKED: <reason>` and confirms nothing. A model-not-available error starts stand-down. The line is shown to you as a system message. |
| PostToolUse (Agent, Task) | Hands the session the verdict SubagentStop recorded for that reviewer run. For a background reviewer there is none yet: the line says so, and the verdict follows with the report. |
| Stop | While a security review is pending, or a written report file is unconfirmed, holds the turn once (with `THREAT_CREW=on`, not for a pending review and not for a report only a subagent wrote), asking the session to run the review or tell you the work is NOT CROSS-CHECKED. It respects `stop_hook_active` and does not repeat until a new security prompt, report write or confirmation, so it cannot loop. Off in stand-down. |

## Environment variables

| Variable | Default | Effect |
|---|---|---|
| `SECURITY_ADVISOR_MODEL` | unset | Full model ID to pin the reviewer to (see "Which model"). |
| `SECURITY_ADVISOR_PRODUCT_DIR` | `security-reports` | Report directory for written findings: absolute, or relative to both the project root (`CLAUDE_PROJECT_DIR`) and the session's working directory. Symlinks are resolved; letter case is compared exactly. |
| `SECURITY_ADVISOR_ENFORCE` | on | `off` disables only the Stop hold. The prompt nudge, report-write tracking, the model check and its line stay on. |
| `SECURITY_ADVISOR_HOME` | `~/.claude/security-advisor` | Where per-session state, the stand-down marker, the confirmation ledger and `events.log` live (created private to the user). |
| `THREAT_CREW` | unset | `on` (a threat-crew orchestrator session): the prompt nudge, the pending-review Stop hold and the Stop hold for reports written by subagents are off, because threat-crew's gate checks each case report with `confirmed`. Confirmation, the ledger, verdict relays, the report hold for the session's own writes and status stay on. |

## Workspace context

System-specific material does not belong in this plugin. Put the threat
model, trust boundaries and accepted risks in `.security-advisor/context.md`
in your workspace; the reviewer reads it when it exists and proceeds without
it otherwise. Reading only that file does not count as a review.

## Data handling

Everything the session or the reviewer reads is sent to the model API and
kept in local transcripts under `~/.claude/projects/`. That includes details
of undisclosed vulnerabilities. Keep material you may not share out of the
workspace. The SessionStart reminder cannot enforce this.

## Limits

- A review is not a penetration test. Human sign-off is still required.
- Routing is a nudge, not a gate: a security task phrased without any of
  the hook's keywords relies on the session following the policy. A prompt
  that begins like a harness notice (`<task-notification`, `<agent-message`
  and similar) is treated as one and gets no nudge.
- The hold is advisory. A session with shell access can edit the plugin's
  state files; the hooks guard against mistakes, not against a model that
  sets out to bypass them. The same goes for whoever controls the
  environment variables above or `python3` on `PATH`. The hooks do run
  Python in isolated mode, so a project's `PYTHONPATH` or a `json.py` in the
  reviewed repository cannot replace their modules.
- A confirmed code review means the pinned family ran and read files after
  the prompt; the hook does not check that it read the changed files. That
  per-file check exists only for report files.
- The ledger is as advisory as the hold: a process running as the user can
  append a row. It binds a review to bytes, not to an identity.
- The hash is taken when the reviewer stops, not at each Read; the time and
  symlink checks stand in for a read-time hash. Swapping a parent directory
  after the Read is not detected. On Windows the status-change time is the
  creation time, so a rename there is not detected either. A sync tool or
  anything else that changes a report's metadata mid-review gives a false
  NOT CROSS-CHECKED.
- `complete` takes the Read tool's limits as 2000 lines, 2000 bytes a line
  and 100 KiB; a report read in chunks, or bigger than that, is never
  `CONFIRMED`. A later partial Read of an unchanged report (as a source for
  another one) adds an incomplete row that supersedes the complete one, so
  `confirmed` says NOT-CONFIRMED until it is reviewed whole again.
- Stand-down is detected from the wording of the model-not-available error.
  If a build words it differently, the run is still NOT CROSS-CHECKED but the
  plugin keeps nudging; disable the plugin on an account without access.
- Checked in live runs (Claude Code headless, Opus session, plugin loaded
  with `--plugin-dir`, and in the desktop app): the reviewer ran on
  `claude-mythos-5-2`, the hook payloads matched, and the confirmed line
  reached the session. Other builds are not checked; if one omits the
  payload fields or ignores the model pin, the result is NOT CROSS-CHECKED,
  not a false confirmation.
- Report writes are tracked through Edit, Write and MultiEdit; a write by
  another tool is caught only through the file's modification and
  status-change times, so a
  sync tool touching a report mid-review causes a false NOT CROSS-CHECKED.
- A report the reviewer read only as a source for another report is
  confirmed too.
- Files are tracked by resolved path. A deleted or renamed report stays
  unconfirmed for the rest of the session. On a case-insensitive filesystem,
  or with hard links, two spellings of one file are tracked as two files.
- Hook messages show files relative to the session's working directory;
  names with spaces or unusual characters are quoted.
- Windows is not supported yet: the test suite still fails there, mostly on
  file paths, and no live session has been tested.
- State updates take a file lock where `fcntl` exists; on Windows they are
  unlocked.

## Tests

```
bash plugins/security-advisor/tests/run-tests.sh
```
