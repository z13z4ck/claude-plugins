# fable-advisor evals: review replay

Five code reviews from 2026-12-14 where the Fable advisor answered "Change", replayed
as cases. Each case holds the reviewed diff and the full changed files (`review/`,
copied into the run's workspace by `scaffold.sh`; nothing from the fix commit), one
neutral review prompt, one `llm` grader per defect the fix commit fixed, and a
`with-only` indicator of whether the session consulted `fable-advisor:advisor`.
The with arm is an Opus session with this plugin (its policy decides whether to
consult); the without arm is Opus reviewing alone. Compare score and `costUsd`.

Run from the repo root:

    claude plugin eval plugins/fable-advisor --ablation with-without --scaffold \
      --allow-tools Read Grep Glob Agent --no-publish --trust-plugin --json out.json

`--scaffold` is required: without it `review/` is missing and every run scores 0.
Smoke run: add `--case 'review-replay-1*' --runs 1 --max-cost-usd 4`.

Cost: the full suite is 5 cases x 3 runs x 2 arms; expect roughly $15 or more, and
minutes per with-arm run when it consults Fable. `results/` is git-ignored.

Not a release gate: run it when the model, a default, or the injected policy text
changes, and compare against the previous run.
