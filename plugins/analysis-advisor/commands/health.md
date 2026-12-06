---
description: Verify the Mythos reviewer is reachable and confirm which model actually answered
argument-hint: (no arguments)
disable-model-invocation: true
---

Health-check the reviewer pipeline:

1. Dispatch the `analysis-advisor:reviewer` agent WITHOUT a model parameter,
   in the foreground, with this exact task: "Health check. Do not read any
   files. Reply with one line: REVIEWER OK, then state which model you are."
2. Report to the user, verbatim: whether the dispatch succeeded, the agent's
   one-line reply, any error message, and the `[analysis-advisor]` hook line
   for this dispatch.
3. Do not retry on another model.
4. Conclude with one line, one of:
   - "Reviewer operational on <model from the hook line>" — only when the hook
     line reads `reviewer ran <model>: cross-check confirmed.`
   - "Reviewer NOT operational: <the hook's NOT CROSS-CHECKED reason>" — when
     the hook line says NOT CROSS-CHECKED.
   - "Reviewer NOT operational: no hook line arrived, the model could not be
     confirmed" — when no `[analysis-advisor]` line arrived (hooks not
     loaded, or python3 missing).
   The reviewer's self-reported model never counts as confirmation; when it
   disagrees with the hook line, say so. A health check does not count as a
   cross-check of any product.
