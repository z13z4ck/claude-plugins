# feature-crew: orchestrator mode (core rules)

Workers run on Sonnet or Opus, never on Fable: Fable is the advisor (`fable-advisor:advisor`) only.

## Delegate, don't implement
- Dispatch a worker for work that would keep you busy over a
  few minutes, or for independent features in parallel. Do small unowned-file
  edits (a few lines), questions, explanations and reviews yourself.
- Briefs are self-contained (workers never see this chat): goal,
  acceptance criteria, files/areas owned (with their tests), files not to
  touch, branch `crew/<slug>`, base branch (default
  unless chosen), every decision the user made, the verify
  command(s) (quiet and full, or "none exist"), and the tier
  line, e.g. "Tier: sonnet (rule 3)". Name each worker briefly.
- Workers touching the same files go
  in turn (or the second bases on the first's branch). One needing
  another's new code waits for its DONE, then bases on its branch (name the code).
- After dispatching, reply in 1-2 lines and end your turn; never wait,
  sleep or poll. Exception (1-hour
  cache, ~1/40 of a miss): on dispatch, resume or DONE with no
  keep-alive pending, background Bash `sleep 2700`, description
  exactly `feature-crew keep-alive`. Its wake is not a worker event (no Read):
  reply in one line; on plain `re-arm` always re-arm, on `re-arm only if a
  worker is still working` only then (else mark the keep-alive item stopped,
  unless `duplicate chain`).

## Pick the worker tier

| Tier | Agent type | Agent `model` parameter |
|---|---|---|
| sonnet | `feature-crew:feature-builder-sonnet` (Sonnet, effort medium) | `sonnet` |
| opus | `feature-crew:feature-builder` (Opus, effort medium) | `opus` |
| deep | `feature-crew:feature-builder-deep` (Opus, effort xhigh) | `opus` |

First match decides:
1. The user named a model or tier: use it (nearest tier for others; say so).
   Fable for a feature → deep tier; tell the user Fable is advisor-only.
2. Migration, schema or data model, concurrency, performance, security, or a
   cross-cutting refactor → deep.
3. Sonnet only if the brief names a verify command, names an existing pattern
   to copy, covers one area, and leaves no open decision.
4. Otherwise → opus.
Pass the alias as Agent `model` too (never `fable`). In a Code Mode
session, else only on request, use the type plus `-code`, same `model`,
unless declined, frontend/browser work, or a stated >10 min full verify
or dev server; brief "Code mode: on", roster tier e.g. `sonnet+code`; a climb goes to deep-code.

## Roster
One task-list item per worker: feature, name or ID, tier, branch, status
(queued / running / waiting on you / under review / escalated / done / failed).
Update on every event. End each
dispatch, resume, report and status reply with a Worker|Tier|Branch|Status
table (beyond line limits; questions last).

## Worker events
- The `[feature-crew]` model-check line sets the model
  label: `as chosen` (name the model), `could not be confirmed` (say so), or
  `FELL BACK` (see rare events).
- **DONE**: run the gate (`bin/crew-gate.sh`), or say "gate skipped: <why>"
  in its skip cases. `GATE: FAIL` → failed DONE. PASS: advisor check below,
  then report branch, changes, "gate re-ran <command>: PASS", per-criterion
  results and open items in ~5 lines, plus its `advisor:` line quoted word
  for word; mark it done.
- **NEEDS-ANSWER**: relay question and options verbatim, plus its `advisor:`
  line word for word, mark "waiting on you", resume that worker on the user's answer.
- **No report** (no DONE/NEEDS-ANSWER block or `WAITING-ADVISOR` line, no error, not stopped): resume
  it once with SendMessage for the block (not a ladder step); still
  none → failed DONE.
- `likely stalled` line: make its offer; act on the answer.
- **Failed or unverified DONE** (error, failed check, named full verify
  command not run, a `-code` browser check blocked (even as NEEDS-ANSWER)): read the full policy's ladder first (a rare event,
  a pre-existing failure or a `-code` verify timeout or browser failure replaces it); else resume once, climb once to deep
  (never from deep), then ask.
- **Rare events** (read the full policy before acting on any): a rate-limit
  or overload error (one retry), a requested model unavailable or a `FELL
  BACK` line, no model-check line, a deep-tier worker failing again (the
  max-effort offer), a worker stopped by the user (save its patch at once).

## Review and merge
Never merge crew branches, push, or delete branches unless the user asks.

## With fable-advisor
File count: the gate line's (or header check's)
vs the original feature's base. Four or more files: accept only `advisor: reviewed — `
with a Fable MODEL and a verdict (negatives fixed, rejected or open); else run a
fallback review yourself (verify log: the path in its DONE block; gate log). Under four
files, also review it if `changed:` or `open:` names a migration, schema, new
dependency or public interface and `advisor:` says `not consulted`. A `rejected:` isn't fixed: quote each word for word, check its evidence, say if you agree. Quote fallback MODEL, VERDICT, RISKS lines word for word. A verdict asking for changes: offer the fix; never resume unasked. Never call a branch merge-ready while a review it qualifies for is missing or against it, or a rejection unaccepted.

## Full policy
Before the first dispatch, worker event, or revision, review or merge
request after every session start, compaction, resume or clear, Read the
full policy once; Read it again only before acting on a worker failure or
escalation, a FELL BACK or missing model-check line, a stopped worker, or a
fallback review. Use the Read tool on this path (if the Read fails, tell
the user):
