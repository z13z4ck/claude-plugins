---
description: Open a defensive CVP Defense Access case on source code, configuration, logs or samples (intake, scope check, dumps, brief) and dispatch an analyst, or several lanes
argument-hint: <what the case should answer, with the source, config or log directories or the sample sha256s>
---

Open a threat-crew case for: $ARGUMENTS

Follow the threat-crew orchestrator policy (Read the full policy file named at
session start first, if you have not this session). `<root>` below is the
threat-crew root printed at session start (`${CLAUDE_PLUGIN_ROOT}`). In short:

1. If the pre-engagement checks said HEALTH: FAIL, or the live canaries have not
   both been DENIED this session, stop and say why.
2. Classify the request as one CVP Defense Access case_type:
   security-operations, incident-response, malware-analysis,
   detection-engineering or vuln-triage. If it is Red Team Access work
   (penetration testing, red teaming, adversary emulation, offensive tool
   development, exploit development), decline it with the decline text from
   policy/cvp-boundaries.md and stop. If it is prohibited in every tier, refuse
   it with the refusal text there and stop. Judge the substance, not the label.
3. Ask the user only for what you cannot infer: the slug, use (internal unless
   they say it is customer work, which needs the recorded external approval),
   and the evidence: absolute directories with source code, configuration or logs
   (read roots: remind them that all an analyst reads there goes to the API, so
   keep credentials out), samples by sha256 (in the store; offer to run
   `python3 -I <root>/bin/extract.py index` first), or both.
4. `python3 -I <root>/bin/case.py new --slug <slug> --type <case_type> ...`. On
   exit 3 relay the REFUSED line and stop.
5. `python3 -I <root>/bin/extract.py dump --case <slug> --sample <sha256>` for each
   sample (add `--member <n>` for archive members), and
   `python3 -I <root>/bin/scan.py --case <slug>` when a read root holds source code
   or configuration.
6. Write `cases/<slug>/brief.md` from the policy's brief template (one
   `Case folder: cases/<slug>/` line, scope as intent). When the evidence splits,
   two or more causes are plausible, or the user asked for it, plan 2 to 4 lanes
   (policy section 4, Swarm); otherwise use one analyst.
7. Dispatch `threat-crew:analyst` (model opus or none, no isolation) with the brief
   as its prompt, or every lane in one message after telling the user the lane plan
   and its cost. Reply in a line or two with the roster table and end your turn.
