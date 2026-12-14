# fable-advisor evals: review replay

Five reviews from 2026-12-14 where the Fable advisor answered "Change". Each case
has the reviewed diff plus the changed files (`review/`, copied into the workspace by
`scaffold.sh`), one neutral review prompt, `llm` graders for the defects the fix
commit fixed (a subset: skips are listed in each case's description) and a `with-only`
indicator of a `fable-advisor:advisor` consult. With arm: Opus plus this plugin; the
prompt says "Review", so the review nudge fires and it usually consults at once, and
the result is mostly Fable's review relayed. Without arm: Opus alone. Compare score
and `costUsd`. `context.sh build|check` rebuilds or verifies `review/` from git.

    claude plugin eval plugins/fable-advisor --ablation with-without --scaffold \
      --allow-tools Read Grep Glob Agent --no-publish --trust-plugin \
      --json plugins/fable-advisor/evals/results/$(date +%F-%H%M).json

`--scaffold` is required, or `review/` is missing and every run scores 0. Smoke run:
add `--case 'review-replay-1*' --runs 1`. Cost: one run of both arms on case 1 was
$2.41 (with $2.07, 4 min); the suite (5 cases x 3 runs x 2 arms) is about $36 and
70 min. A `--max-cost-usd` ceiling cuts the run short, and skipped graders count as 0.

Limits: graders are defects Fable itself found, and only recall is scored (wrong line
numbers are not penalised). The with arm's injected policy and agent description carry
today's post-fix wording, which can tip it off on six graders. `results/` is git-ignored.
Not a release gate: run it when the model, a default, or the injected policy text
changes, and compare per-grader pass rates with the previous run.
