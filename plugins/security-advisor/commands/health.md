---
description: Verify the Mythos reviewer is reachable and confirm which model actually answered
argument-hint: (no arguments)
disable-model-invocation: true
---

Health-check the reviewer pipeline:

1. Dispatch the `security-advisor:reviewer` agent WITHOUT a model parameter,
   in the foreground, with this exact task: "Health check. Do not read any
   files. Reply with one line: REVIEWER OK, then state which model you are."
2. Report to the user, verbatim: whether the dispatch succeeded, the agent's
   one-line reply, any error message, and the `[security-advisor]` hook line
   for this dispatch.
3. Do not retry on another model.
4. Conclude with one line, one of:
   - "Reviewer operational on <model from the hook line>" — when the hook line
     reads `reviewer ran <model>: model confirmed, but ...: NOT CROSS-CHECKED.`
     (for a health check, normally "but it read no file"). The model
     is confirmed; no product was reviewed.
   - "Reviewer operational on <model>, but it read a file, so this health
     check counted as a review" — when the hook line reads `security review
     confirmed` or `cross-check confirmed for <files>`. Tell the user, since
     that run cleared a hold without a real review.
   - "Reviewer NOT operational: <the hook's NOT CROSS-CHECKED reason>" — for
     any other NOT CROSS-CHECKED line.
   - "Reviewer NOT available to this account: security-advisor is standing
     down and security work stays with the usual advisor (CVP access to the
     reviewer's model is required)" — when the line says the model is not
     available to this account.
   - "Reviewer NOT operational: no hook line arrived, the model could not be
     confirmed" — when no `[security-advisor]` line arrived (hooks not
     loaded, or python3 missing).
   The reviewer's self-reported model never counts as confirmation; when it
   disagrees with the hook line, say so. A health check does not count as a
   review.
