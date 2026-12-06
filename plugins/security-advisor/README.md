# security-advisor

Sends two kinds of work to a read-only reviewer subagent pinned to Mythos
(`claude-mythos-5-2`), whatever model the main session runs on:

1. Code review about security or defence mechanisms.
2. System or vulnerability analysis: a known CVE, a non-CVE weakness or a
   suspected zero-day.

Normal development work is left alone and keeps whatever advisor the session
already uses (for example fable-advisor). A hook reads the reviewer's own
transcript and confirms the model it actually ran on. A review that did not
provably run on Mythos is labelled **NOT CROSS-CHECKED**. There is no
fallback model.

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

A pending review that no confirmed Mythos run has settled holds the turn
once at its end. A prompt the hook matched by mistake costs one nudge and
one hold; the session answers that it is not security work.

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

## Install

```
/plugin marketplace add z13z4ck/claude-plugins
/plugin install security-advisor@z13z4ck-plugins
```

Restart Claude Code after installing so the hooks load. Hooks need `python3`
(standard library only); without it every hook is a silent no-op, and no
cross-check is ever confirmed.

## Commands

- `/security-advisor:review <files, dirs or "the current diff"> [question: ...] [advisory: <file>]`
  dispatches the reviewer with exact file paths and the question. It passes
  no model parameter (a passed model would override the pinned one), relays
  `MODEL`, `VERDICT` and `RISKS` word for word, and puts a `NOT
  CROSS-CHECKED` line above them when the hook did not confirm the run.
- `/security-advisor:health` dispatches the reviewer with a trivial prompt and
  reports the model the hook confirmed. A health check reads no file, so it never
  counts as a review.

## Hooks

| Event | What it does |
|---|---|
| SessionStart | Injects the routing policy: which work goes to the reviewer, never pass it a model parameter, and a data-handling reminder (no hook can enforce it). |
| UserPromptSubmit | A prompt that reads as security review or vulnerability analysis gets a nudge to the reviewer and marks a review as pending. Stays on with `SECURITY_ADVISOR_ENFORCE=off`. |
| PostToolUse (Edit, Write, MultiEdit) | Records the time each file under the report directory (written findings) was last written. Always on, even with `SECURITY_ADVISOR_ENFORCE=off`. |
| SubagentStop (`security-advisor:reviewer`) | Reads the reviewer's transcript (`message.model` on its assistant rows). The model checks pass only when every model contains `mythos`, no assistant row lacks a model, the run did not end on an error row, and it has a start timestamp. A passing run that read at least one existing file settles the pending security review and reads `reviewer ran <model>: security review confirmed (<n> files read).` For written findings, confirmation is per report file: a file is confirmed only if the reviewer `Read` it, it exists, and it was not written after the review started. The line reads `reviewer ran <model>: cross-check confirmed for <files>.`, then lists any file read but written mid-review, and any written product still unconfirmed, as NOT CROSS-CHECKED. Anything else (another model, mixed models, no model, an unreadable transcript, any error) gives `NOT CROSS-CHECKED: <reason>` and confirms nothing. A Mythos run that read no file (a health check) gives `model confirmed, but it read no file: NOT CROSS-CHECKED`. The line is shown to you as a system message. |
| PostToolUse (Agent, Task) | Hands the session the verdict SubagentStop recorded for that reviewer run. No recorded verdict reads as NOT CROSS-CHECKED. (SubagentStop output cannot reach the main session: it would go to the reviewer and keep it running.) |
| Stop | While a security review is pending, or any written report file is unconfirmed (never confirmed, or written again after its last confirmed review started), holds the turn once, asking the session to run the review or tell you the work is NOT CROSS-CHECKED. It respects `stop_hook_active` and does not repeat until a new security prompt, report write or confirmation (confirming some files can re-hold once for the rest), so it cannot loop. |

## Environment variables

| Variable | Default | Effect |
|---|---|---|
| `SECURITY_ADVISOR_PRODUCT_DIR` | `security-reports` | Report directory for written findings: absolute, or relative to both the project root (`CLAUDE_PROJECT_DIR`) and the session's working directory. Symlinks are resolved; letter case is compared exactly. |
| `SECURITY_ADVISOR_ENFORCE` | on | `off` disables only the Stop hold. The prompt nudge, report-write tracking, the model check and its line stay on, so a product written during a review is still NOT CROSS-CHECKED. |
| `SECURITY_ADVISOR_HOME` | `~/.claude/security-advisor` | Where per-session state and `events.log` live. |

If fable-advisor is also installed, it is not changed and still handles
normal development. The two plugins do not know about each other, so on a
security task both may nudge, and fable-advisor's own gates (plan gate,
4-file hold) can still ask for its advisor as well.

## Workspace context

System-specific material does not belong in this plugin. Put the threat
model, trust boundaries and accepted risks in `.security-advisor/context.md`
in your workspace; the reviewer reads it when it exists and proceeds without it
otherwise.

## Data handling

Everything the session or the reviewer reads is sent to the model API and
kept in local transcripts under `~/.claude/projects/`. That includes details of undisclosed
vulnerabilities. Keep material you may not share out of the workspace. The
SessionStart reminder cannot enforce this.

## Limits

- A review is not a penetration test. Human sign-off is still required.
- Routing is a nudge, not a gate: a security task phrased without any of
  the hook's keywords relies on the session following the policy.
- A confirmed code review means Mythos ran and read files; the hook does not
  check that it read the changed files, or that they were not edited after
  the review started. That check exists only for report files.
- Unverified: whether a plugin-shipped agent honours a full model ID such as
  `claude-mythos-5-2` in its frontmatter (the live test used a project-level
  `.claude/agents/` file). If it does not, the hook reports NOT
  CROSS-CHECKED on every review; it never confirms a non-Mythos run.
- The SubagentStop payload fields (`agent_id`, `agent_type`,
  `agent_transcript_path`) and the Agent tool's `tool_response.agentId` are
  taken from the hooks documentation and the repo's other plugins, not from a
  live run of this plugin. If a build omits them, the result is NOT
  CROSS-CHECKED, not a false confirmation.
- Product writes are tracked through Edit, Write and MultiEdit only. A file
  written by a shell command is not seen.
- A Read counts by its request, not its result: a Read that errored still
  counts if the file exists when the reviewer stops. A Read is also not proof
  of review: a product the reviewer read only as a source for another product
  is confirmed too.
- Files are tracked by resolved path. A deleted or renamed product stays
  unconfirmed (named in the Stop hold and in every later confirm line) for
  the rest of the session. On a
  case-insensitive filesystem, or with hard links, two spellings of one file
  are tracked as two files, so a write through one spelling during a review
  of the other is not caught as a mid-review write.
- Hook messages show product files relative to the session's working
  directory; files outside it appear as absolute resolved paths.
- A product write between the reviewer stopping and its verdict being relayed
  does not change the relayed line; the Stop hold still catches it.
- A model ID counts as Mythos when it contains `mythos`, so any Mythos
  release confirms, not only the pinned `claude-mythos-5-2`.
- Dispatch the reviewer in the foreground. A background reviewer's verdict
  is not relayed to the session (its PostToolUse fires at launch and reads
  NOT CROSS-CHECKED), though a confirmed run still clears the hold.

## Tests

```
bash plugins/security-advisor/tests/run-tests.sh
```
