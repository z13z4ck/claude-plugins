---
description: Security code review or vulnerability analysis by the Mythos reviewer (no fallback model)
argument-hint: <files, dirs or "the current diff"> [question: <what to judge>] [advisory: <file>]
---

The user wants a security review or vulnerability analysis of: $ARGUMENTS

Do the following:

1. Build a brief for the `security-advisor:reviewer` agent containing:
   - The mode: code review (a diff or source files) or analysis (a system,
     a component or a suspected vulnerability).
   - Exact, absolute file paths. The reviewer cannot run commands, so for a
     diff write `git diff` output to a file outside the repository (your
     scratchpad if you have one) and give that path plus the paths of the
     changed files.
   - The question to judge, verbatim if the user stated it.
   - Paths of any advisory text or written findings to check. The reviewer
     has no web access: to match a known advisory, save its text to a file
     first.
   If the target is unclear, ask the user before dispatching.
2. Dispatch the `security-advisor:reviewer` agent with that brief. Do NOT pass
   a model parameter: the reviewer's model is pinned in its frontmatter, and a
   passed model overrides the pin. Dispatch it in the foreground.
3. If the dispatch fails, do not retry on another model and do not do the
   review yourself in its place. Tell the user the work is NOT CROSS-CHECKED
   and quote the exact error. If the hook line says the reviewer's model is
   not available to this account, there is no hand-over: say so, and use the
   session's usual advisor for the task instead.
4. When the reviewer reports back, look for the hook line. The review counts
   only if a `[security-advisor] reviewer ran <model>: security review
   confirmed` or `cross-check confirmed for <files>` line arrived for this
   dispatch. If the reviewer runs in the background, that line arrives later,
   with its report: wait for it before calling the work reviewed. If the line reads NOT CROSS-CHECKED, lists a report file as NOT
   CROSS-CHECKED, or no line arrived, put `NOT CROSS-CHECKED: <the hook's
   reason, or "the reviewer's model could not be confirmed">` on its own
   line above everything else. The reviewer's own MODEL line does not count
   as confirmation.
5. Quote the reviewer's MODEL, VERDICT and RISKS lines word for word in a
   block quote, then list its FINDINGS, most serious first. State whether you
   agree, and if you disagree, say why in one or two sentences.
6. End with: "A review is not a penetration test; human sign-off is still
   required."
7. Do not change code or reports to apply the findings until the user
   confirms.
