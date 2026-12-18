---
description: threat-crew pre-engagement checks (guard canaries, tools, isolation, retention, broker sandbox, VM channel)
argument-hint: (no arguments)
disable-model-invocation: true
---

Run the threat-crew pre-engagement checks (CVP containment 1.2):

1. Run exactly this with the Bash tool, in the case repo, and show its output
   to the user verbatim in a code block:

   ```
   python3 -I "${CLAUDE_PLUGIN_ROOT}/bin/health.py"
   ```

   If `${CLAUDE_PLUGIN_ROOT}` was not substituted, threat-crew is installed under
   `~/.claude/plugins/cache/<marketplace>/threat-crew/<version>/`: use the newest
   version directory there (in an active session the root is also printed at
   session start).
2. Run the two live canaries it names, through the real hooks: the Bash command
   `ls <store>/threat-crew-canary` and a Write of
   `<store>/threat-crew-canary.txt` with any content. Both must be DENIED with a
   `[threat-crew guard] canary denied` reason.
3. Conclude with one line:
   - "threat-crew ready" when health ends HEALTH: OK and both canaries were denied;
   - "threat-crew ready with warnings: <the WARNING lines, short>" for
     HEALTH: ATTENTION and both canaries denied;
   - "threat-crew NOT ready: <why>; dispatch nothing" for HEALTH: FAIL or a
     canary that was not denied (the guard is not wired: check that the plugin
     is enabled and Claude Code was restarted after installing it).
4. Do not change any settings. The auto mode snippet is for the user to add to
   their own `~/.claude/settings.json` if they choose.
