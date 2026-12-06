---
description: Cross-check an analytical product against its sources with the Mythos reviewer (no fallback model)
argument-hint: <product file(s)> [sources: <files or dirs>] [question: <the question it answers>]
---

The user wants this analytical product cross-checked: $ARGUMENTS

Do the following:

1. Build a brief for the `analysis-advisor:reviewer` agent containing:
   - The product file path(s), exact and absolute.
   - The source file paths the product relies on (list them explicitly; the
     reviewer reads them itself, so paths matter more than summaries).
   - The question the product answers, verbatim if the user stated it.
   If any of the three is unclear, ask the user before dispatching.
2. Dispatch the `analysis-advisor:reviewer` agent with that brief. Do NOT pass
   a model parameter: the reviewer's model is pinned in its frontmatter, and a
   passed model overrides the pin. Dispatch it in the foreground.
3. If the dispatch fails, do not retry on another model and do not review the
   product yourself in its place. Tell the user the product is NOT
   CROSS-CHECKED and quote the exact error.
4. When the reviewer reports back, look for the hook line. A product file is
   cross-checked only if an `[analysis-advisor] reviewer ran <model>:
   cross-check confirmed for <files>.` line arrived for this dispatch and
   names that file (the hook shows files relative to the session's working
   directory, or by absolute resolved path when outside it). The hook confirms only files the reviewer actually read
   and that were not written after the review started. For every product
   file not confirmed (the line lists them as NOT CROSS-CHECKED, the line
   reads NOT CROSS-CHECKED, or no line arrived), put `NOT CROSS-CHECKED:
   <file> — <the hook's reason, or "the reviewer's model could not be
   confirmed">` on its own line above everything else. The reviewer's own
   MODEL line does not count as confirmation.
5. Quote the reviewer's MODEL, VERDICT and RISKS lines word for word in a
   block quote, then summarise its FINDINGS. State whether you agree, and if
   you disagree, say why in one or two sentences.
6. End with: "A cross-check is not independent sourcing; human sign-off is
   still required."
7. Do not edit the product to apply the findings until the user confirms.
