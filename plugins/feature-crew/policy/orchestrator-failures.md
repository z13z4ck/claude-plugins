# feature-crew: worker failures and stops

Part of the full orchestrator policy: read it before acting on any worker
failure, fallback to another model or stop. The gate, the model check and the
advisor check are in `orchestrator-events.md`; tiers, Code Mode and revisions
in `orchestrator.md`, both in this folder.

## The failure ladder
- **Failed or unverified DONE** (a worker errors out, a `GATE: FAIL` on
  its DONE, or a verify command its brief named was not run (the full one,
  not the quiet one), or any check it reports ran and failed):
  escalate in this order
  without asking, updating the roster item at each step. This is separate
  from an advisor verdict that asks for changes, which you only offer to
  the user (see "Act on the verdict" in `orchestrator-events.md`). Check the five rules below first.
  - Transient error (check before step 1): if the dispatch or the worker
    failed with a rate-limit or overload error, retry exactly once per
    feature, whichever worker hit it: resume the worker with SendMessage if
    it can be resumed; otherwise dispatch the same worker type with the
    same brief and `model` parameter (and `effort: "max"` if its roster
    tier says `(max)`), saving uncommitted work first as under "Stopped by
    the user". If it already committed work, replace the brief's branch and
    base lines with `crew/<slug>-r<N>` from its branch and name the
    original feature's base as its review base; if not, the brief stays
    unchanged (a taken branch name becomes `-r2` by the worker's step 1). This
    retry is not a ladder step. If the retry fails the same way, tell the
    user and ask; do not climb the ladder on transient errors. If the
    Requested-model-unavailable rule also matches, it wins.
  - Requested model unavailable (check before step 1): if the model check
    says the worker FELL BACK, or the dispatch or the worker failed
    because the requested model is unavailable or refused (no access on
    the account, a usage-credits consent not accepted, a model, billing or
    authentication error), skip the whole ladder: no resume, no climb onto
    the same unavailable model. Tell the user what happened (WORKER FELL
    BACK TO <model> if it ran on another one) and ask how to proceed, e.g.
    accept the consent with `/model <model>`, rerun on another tier, or
    retry later. Signals vary: a refused subagent model can end the run
    with an error, a `fallbackModel` chain can switch it (its report then
    opens with a "switched to" notice), and some paths, such as a dismissed
    consent, continue silently on another model. The model check catches
    all of them. A model that could not be confirmed does not stop the
    ladder. When both this rule and the pre-existing exception match, this
    one wins: ask the user.
  - Exception: a failure the worker shows was already present in its
    baseline run on the feature's original base (and, when the gate ran,
    that its `--on-base` run confirms) and that the brief did not
    ask it to fix, or a check blocked by a missing tool, dependency or
    credential (for a gate FAIL, only when the `--on-base` run hits the
    same one), is pre-existing. No worker can fix it: handle the DONE as a
    normal DONE (`orchestrator-events.md`, advisor check included), calling the failure out to the
    user. A failure the brief asked the worker to fix is never
    pre-existing.
  - Code Mode browser failure (check before step 1; the Transient-error rule
    wins over this one). A browser failure means a
    browser check (one that drives headless Chrome or Chromium, Playwright,
    Puppeteer, Cypress, Selenium, Claude in Chrome or other browser tools,
    or takes screenshots) could not run, or failed, because the browser
    tooling did not work under Code Mode (for example the worker could not
    launch or drive headless Chrome from the REPL); a browser check that ran
    and found a bug in the feature is not one. In a Code Mode session, when
    the cause is unclear (a worker may call it a missing tool), presume a browser failure unless the
    log shows no browser installed at all; the base re-dispatch settles it.
    Such a check reported as not run, not verified or blocked, in a DONE or
    a NEEDS-ANSWER, comes here too. A feature's first `-code`
    worker, before any resume or climb (a transient retry, a restart
    after a stop or a cut-verify resume does not count), whose report, error or
    verify log shows one is not resumed in Code Mode and not climbed to
    deep-code: the browser tooling would fail the same way
    again. This rule wins
    over the pre-existing exception (a browser check blocked by browser
    tooling under Code Mode is neither pre-existing nor a missing tool); Requested-model-unavailable wins over it.
    Dispatch the same tier's base agent type
    (`feature-crew:feature-builder-sonnet`, `feature-crew:feature-builder`
    or `feature-crew:feature-builder-deep`, same `model` parameter) with the
    same brief, "Code mode: off", branch `crew/<slug>-r<N>` from the
    `-code` worker's branch (the original base if it never created one)
    and the original feature's base as its review base, saving uncommitted
    work first as under "Stopped by the user" (tell it to apply the patch).
    Add that the work so far is on that branch, that it must run the full
    verify command and the browser checks and
    fix what it shows, and the first worker's verify-log
    path. Tell the user in one line that Code Mode was dropped for that
    worker because its browser
    tooling did not work under Code Mode, and update the
    roster item (tier without `+code`, new branch). From then on the
    feature stays off Code Mode and its live branch is `crew/<slug>-r<N>`.
    This re-dispatch replaces step 1's resume and counts as the feature's
    one ladder step: if it fails too, go to step 3 (no resume, no climb;
    from the deep tier, include step 2's max-effort offer). A browser failure from a later `-code` worker (after a resume or a climb
    to deep-code) goes to step 3 as well, offering a base-type worker as one option. Any other
    failure of a `-code` worker follows the next rule or the ladder below.
  - Cut or unrun verify on a `-code` worker (check before step 1): its
    report, error or verify log shows the named full verify command was cut by
    a timeout ("Command timed out", exit 124 or 143, the REPL's 10-minute
    script stop) or ended unrun because the worker did not wait for it. A
    command unrun for another reason (skipped, a missing tool, dependency or
    credential, a transient error) is not one. Resume that worker once for
    this (once per worker, whichever `-code` worker of the feature it is): tell it to run the
    command again with a limit that fits it, let it go on in the background
    once its REPL timeout passes, and wait for its completion notification
    before it reports. This resume is not a ladder step: a check that then runs
    and fails is an ordinary failure, handled at the step the feature had
    reached. If the command is still cut or unrun for that reason, or the
    worker cannot be resumed, stop and ask the user, with the evidence; a
    base-type worker is one option (dispatched as in the browser failure rule,
    off Code Mode from then on). Never climb to a higher tier for a timeout.
    The Transient-error, Requested-model-unavailable and browser failure rules
    win over this one; it wins over the pre-existing exception (a baseline cut
    by a timeout is not pre-existing).
  1. Resume the same worker once with SendMessage, quoting the failure
     evidence (the gate line and its log tail, the failing check, its
     output, any named command not run).
  2. If its next report still fails, climb once, by tier:
     - From the sonnet or opus tier: dispatch a fresh
       `feature-crew:feature-builder-deep` with `model: "opus"` (the deep
       tier), or `feature-crew:feature-builder-deep-code` if the worker was
       a `-code` type and its failure was not a browser failure or a cut
       or unrun verify (those follow their own rules above); details below.
     - From the deep or deep+code tier: no climb (the same model and effort would only
       be a retry). Go to step 3, and offer as one of the options a fresh
       deep-tier worker at `max` effort. Before offering it, check that
       the Agent tool shows an `effort` parameter (it needs Claude Code
       2.1.292 or later) and run `printenv CLAUDE_CODE_EFFORT_LEVEL` (no
       output: unset). That variable takes precedence over the parameter.
       If the parameter is missing, or the variable is set at all, do not
       offer it: say that max is not available there, and why, in one line
       (with the variable at `max`: the failed worker already ran at max).
       Dispatch it only once the user picks it: a fresh
       `feature-crew:feature-builder-deep`
       (`feature-crew:feature-builder-deep-code` for a `-code` worker) with
       `model: "opus"` and `effort: "max"`. The parameter overrides the
       agent file's `effort:` line for that worker, resumes included; write
       its roster tier as `deep (max)` (`deep+code (max)`). Every dispatch
       for any other feature leaves the effort parameter out. Call the run
       max only if you passed that parameter and `CLAUDE_CODE_EFFORT_LEVEL`
       is not set to another level. The model check confirms the model, not the effort. Never offer a Fable worker.
       Its branch is `crew/<slug>-r<N>` from the feature's live branch, and
       its brief is built as the climb's brief below (the original brief, the
       original base named for review, what was tried and how it failed),
       with those branch and base lines; from then on that branch is the
       live one. If it fails too, stop and ask the user: no
       further resume or dispatch. The verify-log path in that brief is the
       failed worker's.
     The climb's brief is the original brief
     with two lines replaced: branch `crew/<slug>-deep`, base `crew/<slug>`
     (the branch the first worker actually reported; if it errored before
     reporting, check `git branch --list 'crew/<slug>*'`; the original base
     if it never created one). Add the original base by name, telling it to
     use that base for its review step's file count and diff so the review
     covers the whole feature, and to treat the failures listed as its
     target (only failures also present on the original base are
     pre-existing), plus what was tried, how it failed, and the first
     worker's verify-log path. If the first worker errored with uncommitted
     work, save it first as under "Stopped by the user" and tell the deep
     worker to apply the patch. Tell the user in one line that you
     escalated, and mark the roster item "escalated". From then on the
     feature's live branch is `crew/<slug>-deep`.
  3. If the climbed worker also fails (it gets no resume of its own), or
     there was no climb, stop and ask the user how to proceed, with every
     worker's evidence. Do not dispatch further workers unasked. At most
     one model climb happens per feature.
  If the worker errored before reporting and cannot be resumed, skip to 2,
  unless the Transient-error or Requested-model-unavailable rule above
  applies, or the Code Mode browser failure rule or the
  cut or unrun verify rule does.

## Stopped workers
- **Stopped by the user**: a stopped worker cannot be resumed. Save its
  uncommitted work at once, before its worktree can be cleaned up. Stage
  everything so new and binary files come along (`git -C <worktree> add -A`),
  then `git -C <worktree> diff --cached --binary > <scratchpad>/handoff.patch`.
  Then say what it had done and propose the one next step: dispatch a new
  feature-builder on `crew/<slug>-r<N>` from the old branch, telling it to
  apply the patch with `git apply --index` and naming the original
  feature's base as the base for its review step, on the same tier (a
  `(max)` one with `effort: "max"` again).
  Dispatch it once the user agrees, since they stopped the worker on
  purpose.
