---
description: Set up this repository as a private threat-crew case repo (settings, .gitignore, .threat-crew/config); shows the diff, the user commits
argument-hint: [--use internal|external] [--approval <offering id>]
disable-model-invocation: true
---

Set up the current git repository as a threat-crew case repo:

1. Confirm it is a git repository and remind the user that case work must live
   in a PRIVATE repository (GitHub or GitLab), never a public one. If its remote
   looks public, say so before going on.
2. Run this with the Bash tool in the repository root:

   ```
   python3 -I "${CLAUDE_PLUGIN_ROOT}/bin/init.py" $ARGUMENTS
   ```

   If `${CLAUDE_PLUGIN_ROOT}` was not substituted, threat-crew is installed under
   `~/.claude/plugins/cache/<marketplace>/threat-crew/<version>/`: use the newest
   version directory there (in an active session the root is also printed at
   session start).
   It writes .claude/settings.json (env THREAT_CREW=on and FEATURE_CREW=off,
   deny rules), .gitignore (cases/*/dumps/ and cases/*/lanes/) and
   .threat-crew/config (kept if present), and prints a diff of each file. It is
   safe to run again in a repo set up by an older version: it adds only what is
   missing.
3. Show the diff to the user verbatim. Do not commit: the user reviews and
   commits it. Tell them to restart Claude Code in this repo so THREAT_CREW=on
   applies, then run /threat-crew:health.
4. For use external, explain that CVP needs a separate Cyber Productization
   approval for each service or product (Verification Portal), recorded as
   external_approval in .threat-crew/config; without it every external case is
   refused.
