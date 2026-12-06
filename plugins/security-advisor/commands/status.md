---
description: Show the reviewer's pinned model, whether a security review is pending, and which reviewer runs were confirmed
argument-hint: (no arguments)
allowed-tools: Bash(bash:*)
---

Report on security-advisor for this session.

1. Run exactly this with the Bash tool and show its output to the user
   verbatim in a code block:

   ```
   bash "${CLAUDE_PLUGIN_ROOT}/bin/hook.sh" status
   ```

   If `${CLAUDE_PLUGIN_ROOT}` was not substituted, the plugin is installed
   under `~/.claude/plugins/cache/<marketplace>/security-advisor/<version>/`:
   run `bin/hook.sh status` from the newest version directory there.
2. If the report shows a pending security review or report files not
   cross-checked, offer to run `/security-advisor:review` on them now. Do not
   edit anything as part of this command.
