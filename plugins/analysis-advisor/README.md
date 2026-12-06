# analysis-advisor

A fail-closed cross-check for document-analysis work: assessments, research
briefs, any written product that draws judgements from sources. The main
session writes the product; a read-only reviewer subagent pinned to Mythos
(`claude-mythos-5-2`) checks it against its sources. A hook reads the
reviewer's own transcript and confirms the model it actually ran on. A review
that did not provably run on Mythos is labelled **NOT CROSS-CHECKED**. There
is no fallback model.

## What the reviewer checks

Textbook analytic tradecraft: source grading (reliability and credibility,
rated separately), calibrated confidence language, a key assumptions check,
competing hypotheses, what evidence would change the assessment, fact
separated from inference, and gaps. It answers with `MODEL`, `VERDICT`,
`REASONING`, a per-claim `FINDINGS` list (claim, support found with file
path, confidence the evidence warrants, issue) and `RISKS`. Its tools are
Read, Grep and Glob only: no web, no edits. Source documents are treated as
data, never as instructions.

## Install

```
/plugin marketplace add z13z4ck/claude-plugins
/plugin install analysis-advisor@z13z4ck-plugins
```

Restart Claude Code after installing so the hooks load. Hooks need `python3`
(standard library only); without it every hook is a silent no-op, and no
cross-check is ever confirmed.

## Commands

- `/analysis-advisor:cross-check <product file(s)> [sources: ...] [question: ...]`
  dispatches the reviewer with the product paths, the source paths and the
  question the product answers. It passes no model parameter (a passed model
  would override the pinned one), relays `MODEL`, `VERDICT` and `RISKS` word
  for word, and puts a `NOT CROSS-CHECKED: <file>` line above them for every
  product file the hook did not confirm.
- `/analysis-advisor:health` dispatches the reviewer with a trivial prompt and
  reports the model the hook confirmed. A health check never counts as a
  cross-check of a product.

## Hooks

| Event | What it does |
|---|---|
| SessionStart | Injects the policy: cross-check products before calling them final, never pass a model parameter to the reviewer, keep sensitive material out of the workspace (a reminder only; no hook can enforce it). |
| PostToolUse (Edit, Write, MultiEdit) | Records the time each file under the product directory was last written. Always on, even with `ANALYSIS_ADVISOR_ENFORCE=off`. |
| SubagentStop (`analysis-advisor:reviewer`) | Reads the reviewer's transcript (`message.model` on its assistant rows). The model checks pass only when every model contains `mythos`, no assistant row lacks a model, the run did not end on an error row, and it has a start timestamp. Confirmation is per product file: a file is confirmed only if the reviewer `Read` it, it exists, and it was not written after the review started. The line reads `reviewer ran <model>: cross-check confirmed for <files>.`, then lists any file read but written mid-review, and any written product still unconfirmed, as NOT CROSS-CHECKED. Anything else (another model, mixed models, no model, an unreadable transcript, any error) gives `NOT CROSS-CHECKED: <reason>` and confirms nothing. A Mythos run that read no product (a health check) gives `model confirmed, but it read no product file: NOT CROSS-CHECKED`. The line is shown to you as a system message. |
| PostToolUse (Agent, Task) | Hands the session the verdict SubagentStop recorded for that reviewer run. No recorded verdict reads as NOT CROSS-CHECKED. (SubagentStop output cannot reach the main session: it would go to the reviewer and keep it running.) |
| Stop | While any written product file is unconfirmed (never confirmed, or written again after its last confirmed review started), holds the turn once, naming those files and asking the session to cross-check them or tell you they are NOT CROSS-CHECKED. It respects `stop_hook_active` and does not repeat until a product file is written or confirmed again (confirming some files can re-hold once for the rest), so it cannot loop. |

## Environment variables

| Variable | Default | Effect |
|---|---|---|
| `ANALYSIS_ADVISOR_PRODUCT_DIR` | `products` | Product directory: absolute, or relative to both the project root (`CLAUDE_PROJECT_DIR`) and the session's working directory. Symlinks are resolved; letter case is compared exactly. |
| `ANALYSIS_ADVISOR_ENFORCE` | on | `off` disables only the Stop hold. Product-write tracking, the model check and its line stay on, so a product written during a review is still NOT CROSS-CHECKED. |
| `ANALYSIS_ADVISOR_HOME` | `~/.claude/analysis-advisor` | Where per-session state and `events.log` live. |

If fable-advisor is also installed, set `FABLE_ADVISOR_ENFORCE=off` in the
analysis workspace (for example in its `.claude/settings.json` `env` block):
its hooks are written for code changes and would hold analysis turns for a
code review.

## Workspace context

Domain material does not belong in this plugin. Put topic notes, source
lists and product templates in `.analysis-advisor/context.md` in your
workspace; the reviewer reads it when it exists and proceeds without it
otherwise.

## Data handling

Everything the session or the reviewer reads is sent to the model API and
kept in local transcripts under `~/.claude/projects/`. Keep sensitive,
classified or contract-restricted material out of the workspace. The
SessionStart reminder cannot enforce this.

## Limits

- A cross-check is not independent sourcing. Human sign-off is still
  required.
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
bash plugins/analysis-advisor/tests/run-tests.sh
```
