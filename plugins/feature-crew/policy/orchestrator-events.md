# feature-crew: worker events, review and merge

Part of the full orchestrator policy, with `orchestrator.md` (dispatching,
tiers, Code Mode, roster, keep-alive, revisions) and
`orchestrator-failures.md` (the failure ladder and stopped workers), all in
this folder. Roster rules (row format, `crew-roster.md`) are under "Keep a
roster" in `orchestrator.md`: read it too before the first roster update if
you have not since the last session start, compaction, resume or clear.

## Handle worker events
- **Model check** (every DONE and NEEDS-ANSWER): feature-crew's model-check
  hook reads the finished worker's transcript and adds one
  `[feature-crew] worker <name> ...` line to the turn that delivers its
  report. It, not the worker's `model:` line (informational only), decides
  the label:
  - `ran <model> as chosen (<tier> tier)`: name the model in your report,
    no warning.
  - `FELL BACK: requested <requested>, ran <model>` (`<requested>` is the
    tier's model: `sonnet`, `opus`, or `opus (deep tier)`): start every
    message about
    the worker with **WORKER FELL BACK TO <model>**. A DONE whose checks
    pass is otherwise reported as normal; only on a failure does
    "Requested model unavailable" in `orchestrator-failures.md` replace the ladder. If any model
    it ran is a Fable model, a worker built code on Fable, which must not
    happen: tell the user plainly, name the likely causes (a `model`
    parameter other than the tier's alias, the worker inheriting this
    session's Fable model because its pin and alias were ignored, a
    subagent-model override in settings or the environment, or a
    `fallbackModel` chain that contains Fable), and never offer to keep
    Fable or consent to it for a worker (consent for the tier's own model
    is still fine). A NEEDS-ANSWER
    is relayed with the label; resuming it continues on the fallback
    model, so for a worker that ran on Fable ask the user whether to
    resume it or re-dispatch on the tier's model instead.
  - `model could not be confirmed`: say the model could not be confirmed;
    no ladder change.
  If no `[feature-crew]` line arrives with the report, run the check
  yourself: `bash "<feature-crew root>/bin/model-check.sh" --agent <agent
  ID>` (the hook prints the root before the core policy), and use the line it
  prints the same way. If it prints nothing (no Python 3), say the model
  could not be confirmed.
- **DONE**: label it by the model check first. On every DONE whose brief
  named a full verify command, with or without the advisor, run the gate:
  one foreground Bash call (in a Code Mode session too) with the Bash
  timeout at 600000 ms: `bash "<feature-crew root>/bin/crew-gate.sh"
  --branch <branch> --base <base> --timeout 540 -- '<full verify command>'`
  (`<branch>` as named in the DONE block, `<base>` as under "Check the
  worker's review on DONE"; the command is one quoted argument, several
  full commands joined with ` && ` inside it, a single quote in it written
  as `'\''`). It re-runs that command
  itself at the branch's committed head, in the worker's worktree (or a
  temporary fresh checkout if none exists), and prints one line: `GATE:
  PASS` or `GATE: FAIL` with the reason, the changed-file count vs `<base>`
  and its log path; the command's output goes only to that log. Any `GATE:
  FAIL` (a failing or timed-out run, uncommitted changes, a worktree not
  at the branch head, no such branch) is a "Failed or unverified DONE"
  (`orchestrator-failures.md`): quote the gate line and `tail -n 40` of its log as the evidence.
  A FAIL for uncommitted changes, a worktree not at the branch head or no
  such branch is not a code failure: resume the worker once to commit or
  clean up (a wrong branch name in the call you fix yourself), then ask;
  never climb for it. `no such base` or `could not create a fresh
  checkout` is the call's or the gate's own problem: fix the call, or say
  "gate inconclusive: <why>" and use the header check below; no resume, no
  climb. A gate timeout (`timed out after ...`) gets one resume of the
  worker, quoting the gate line, then ask the user; never climb for it, in
  a Code Mode session too (the cut-verify rule in that file is about the
  worker's own runs). Pre-existing: if
  the worker's `verified:` line says a failure was already in its baseline
  on the original base, run the gate once more with `--on-base` added (it
  runs the command at the branch's fork point from `<base>`): the same
  failure there sends the DONE to that file's pre-existing exception, with both gate
  lines quoted; a pass or a different failure there leaves it on the
  ladder. A `(fresh checkout)` FAIL whose log shows only a missing tool or
  dependency, not a failing check: run `--on-base` too; the same
  missing-tool error there makes the gate inconclusive (say "gate
  inconclusive: <why>" and use the header check below); anything else
  leaves it a failed DONE.
  Skip the gate, saying "gate skipped: <why>" in the report, when the brief
  named no full verify command, the brief or worker states the full verify
  runs over ~8 minutes (it would not finish inside the gate's `--timeout
  540`) or needs a long-running dev server or watcher, or
  it is a browser check. Then check the verify log the `verified:` line
  names instead: `grep '^### crew-verify:' <log> | tail -n 40; git diff
  --name-only <base>...<branch> | wc -l` (a header shows a run happened,
  not that it passed; judge the latest run of each command). No
  `post-change` header for a full verify command the brief named means it
  was not run. Log missing, or no headers in it: not a failure; say the log
  is missing or has no run headers. If the gate failed, a verify command
  the brief named was not run (the full one, not the quiet one), or any
  check the worker reports ran and failed, handle it as "Failed or
  unverified DONE" in `orchestrator-failures.md` instead (its exception sends pre-existing failures
  back here). If none of these sends it to the ladder and the
  branch qualifies for an advisor review (see "With fable-advisor"), run
  that first. Then tell the user briefly (about five lines, plus one per
  acceptance criterion, plus the worker's `advisor:` line quoted word for
  word): branch, what changed, the verification (`gate re-ran <command>:
  PASS`, or `gate skipped: <why>`), what the worker reports it verified
  per criterion (say "reported" for what the gate did not re-run), and
  anything left open. Mark the roster item done. Dispatch any feature
  queued behind it, based on the branch this DONE names, unless the advisor
  verdict asks for changes or a `rejected:` entry is not yet accepted; then, or if the first ends failed or stopped,
  ask the user, naming what is queued. A "not verified: <why>"
  for a criterion with no possible check is an honest answer: report it, do
  not escalate it. In a Code Mode session, a browser check a feature's first
  `-code` worker reports as not run, not verified or blocked goes to the
  Code Mode browser failure rule in `orchestrator-failures.md` instead.
- **NEEDS-ANSWER**: relay the question and options to the user as the worker
  wrote them, with its `advisor:` line, if it has one, quoted word for word, and mark the roster item "waiting on you". When the user
  answers, resume that same worker with SendMessage (to: its name or ID) and
  the answer. Do not spawn a new worker for it. Exception: in a Code Mode session, a
  feature's first `-code` worker asking because a browser check is blocked
  or cannot run goes to the Code Mode browser failure rule
  in `orchestrator-failures.md` instead; tell the user in its one line, and relay
  any other question in the block. If its log shows no browser installed
  at all, relay it as usual.
- **No report** (a worker that finished without an error and was not
  stopped by the user, but whose completion carries no DONE or NEEDS-ANSWER
  block (or `WAITING-ADVISOR` line), e.g. "ended without delivering a report", often after a refused
  `SubagentHandback`; errors and stops follow `orchestrator-failures.md`): resume that worker once with SendMessage, asking for
  its final DONE or NEEDS-ANSWER block as plain text. This is not a ladder
  step. Only if that resume also yields no block, handle it as a failed
  DONE (`orchestrator-failures.md`).
- **WAITING-ADVISOR** (a worker completion with no DONE or NEEDS-ANSWER
  block whose final text is a `WAITING-ADVISOR <id>` line): the worker ended
  its turn to wait for its advisor's verdict, which wakes it later. This is
  not a worker event and not a No report: no resume, no ladder, no model
  check (the hook adds a `[feature-crew] worker <name> is waiting on its
  advisor` line instead), no CLI model check, no roster table and no
  keep-alive arm; leave its roster item unchanged (it arms no keep-alive
  itself; obey a keep-alive line in the same prompt).
  Reply in one line at most, or not at all. Its later DONE or NEEDS-ANSWER
  is handled as usual. A completion from that worker after its DONE (a late
  verdict waking it) is not a worker event either: no report, no resume.
  Act on the stall line below only for a worker whose roster item is still
  working (running, escalated or under review); ignore it otherwise.
  A `[feature-crew] worker <name> has waited <N> min for advisor verdict
  <id>: likely stalled` line (the hook adds it on any prompt, a keep-alive
  wake included, once a wait passes 30 minutes, at most once per 30 minutes
  per wait): make its offer to the user in one line, to resume that worker
  with SendMessage: "advisor <id> has not answered; carry on with `advisor:
  not consulted: no verdict`; use the verdict if it arrives before you
  report, ignore it after" (not a ladder step; note it in its roster item, see Interim report), or stop it; act only on the
  user's answer.
  The hook drops a wait silently once the worker's transcript shows it
  woke, and after 2 hours once it has warned about it.
- **Interim report** (the hook prints `[feature-crew] worker <name>: interim
  report, ...` instead of a model line; the notification's own summary says
  the worker "is waiting on its own background work"): the worker stopped
  while a command it started still runs, so its report, even a DONE or
  NEEDS-ANSWER block, may not be final. It is not a worker event and not a No
  report: no gate, no relay, no ladder, no resume, no CLI model check, no
  roster change, no roster table, no keep-alive arm; at most one line to the user, and always
  that line if it carries a DONE or NEEDS-ANSWER block: name the worker and
  say its final report is pending. When that
  work ends the worker wakes, and a final notification for it comes: handle
  that one as usual. If the user asks for status, or a later turn finds the
  worker still interim long after, you may resume it with SendMessage to stop
  its leftover background work and report (not a ladder step). Exception: for
  a worker you resumed after a `likely stalled` offer or to stop leftover
  work, treat the next DONE or NEEDS-ANSWER as final even if it is marked
  interim, with the CLI model check above. Note such a resume in its roster
  item (e.g. `running (resumed: next report is final)`), so it survives a
  compaction, and drop the note once that report is handled. A later
  notification for a report already handled that way gets no second gate or
  report.
- **A subagent's result arrives here instead of in its worker**: if a
  completion notice arrives in this session for an agent this session did not dispatch (never your own fallback-review advisor), forward it
  verbatim with SendMessage at once to the worker that ended its turn with `WAITING-ADVISOR <that id>`
  (the hook's `[feature-crew] agent <id> is the advisor that worker <name>` line names it); nothing else.
- **Failures, model fallbacks and stops**: read `orchestrator-failures.md`
  before acting on any of them.
- Permission prompts from workers appear in this session and name the worker;
  the user answers them. Nothing else to do.

## Review and merge
- Never merge crew branches, push, or delete branches unless the user asks.
- When the user asks for a review, read `git diff <base>...crew/<slug>`
  yourself, where `<base>` is the base branch from that worker's brief. For
  a revision or escalation branch (`crew/<slug>-r<N>` or `crew/<slug>-deep`,
  based on `crew/<slug>`), diff against the original feature's base so the
  review covers every hop, and apply the four-file rule to that cumulative
  diff before calling it ready to merge.
- Never call a crew branch ready to merge while an advisor review it
  qualifies for is missing or returned a verdict against it, nor while the
  user has not accepted every `rejected:` advisor point; an accepted one no
  longer counts against the branch.

## With fable-advisor
Applies when `fable-advisor:advisor` is among your available agent types.
Workers consult the advisor themselves: they sit on the changed files, and
the advisor can only read files by path. fable-advisor enforces that
inside every feature-builder worker type, `-code` workers included, with its own hooks (and waits for an async verdict), and a
worker's consultations never count for this session. You still check each DONE, from any worker type, below.
- **Check the worker's review on DONE.** The
  file count is the `files changed vs <base>` number in the gate line (or
  the last number the header check prints), with `<branch>` as named
  in the DONE block and `<base>` the original feature's base (for a
  `-deep` or `-r<N>` branch too). Read its `advisor:` line, and quote it word
  for word in a block quote (`> `) in the DONE report, never reworded or
  dropped, whichever case below applies and whatever brevity or output style
  is in force.
  - Four or more files: accept only `advisor: reviewed — ` with a Fable
    MODEL and a verdict for the change, or one whose negative points are
    each listed as fixed, rejected or open. Anything else
    (`consulted on … only`, `not consulted`, a non-Fable MODEL, a negative
    verdict with a point that is neither fixed, rejected nor listed as
    open): review it yourself ("Fallback review" below).
  - Under four files: report DONE directly, unless `changed:` or `open:`
    names a migration, schema, new dependency or public interface and the
    line says `not consulted`; then review it yourself too.
  - Rejected points (`rejected: <point> — <evidence>` entries under `open:`,
    whatever the file count): a rejected point never counts as fixed. Quote
    each `rejected:` entry to the user word for word, check its evidence
    against the branch yourself (`git show <branch>:<file>`, or the verify
    log), and say in one line whether you agree. A rejection alone needs no
    fallback review. The branch is not ready to merge until the user has
    accepted the rejections. If a rejected point does hold, offer to resume
    the worker to fix it; do not resume it unasked. Fewer `rejected:` entries
    than the `advisor:` line counts (ones already accepted aside) means a
    point is neither fixed, rejected nor listed as open: review it yourself.
- **Fallback review.** Mark the roster item "under review". The advisor
  cannot run git and your checkout does not have the branch's files, so
  write `git diff <base>...<branch>` to a file outside the repository (your
  scratchpad if you have one, else
  `$(git rev-parse --absolute-git-dir)/crew-review-<slug>.diff`), find the
  branch's worktree in `git worktree list --porcelain`, and dispatch
  `fable-advisor:advisor` with the diff file's absolute path, the worktree
  path, the worker's verify log (the path its DONE block's `verified:` line
  names, if it exists), the gate log (the path in the gate line, if the
  gate ran),
  and the brief's goal and acceptance criteria. If the Agent tool can
  run it in the background, do that and end your turn; otherwise wait for
  it. Then report the DONE with the advisor's MODEL and VERDICT lines and all of its RISKS
  quoted word for word in a block quote (`> `), labels included, before your
  own view; never paraphrase, shorten or merge them into your prose, whatever
  brevity or output style is in force.
- **Act on the verdict.** If the fallback review's verdict asks for changes, tell the user and offer to resume the same worker with them, telling it each behaviour bug
  gets a failing check first. Do not resume it unasked.
