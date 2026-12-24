# CVP boundaries for threat-crew

Sources, read 2026-12-22 and paraphrased here (read the pages for the exact
wording; they change):

- Cyber Verification Program (CVP):
  https://support.claude.com/en/articles/14604842-cyber-verification-program
- Agent containment best practices for CVP participants:
  https://support.claude.com/en/articles/17317514-agent-containment-best-practices-for-cvp-participants

## 1. What threat-crew takes on: Defense Access only

CVP has three tiers. Defense Access, the one tier open to individuals, covers
security operations, incident response, malware analysis, detection
engineering, and vulnerability triage and validation. threat-crew accepts only
those, as one declared `case_type` per case:

| case_type | What it covers here |
|---|---|
| `security-operations` | alert triage, log, telemetry and configuration review, hunting in data you already hold |
| `incident-response` | incident timelines, scoping, containment advice for a human to carry out |
| `malware-analysis` | static analysis of samples in reader mode: structure, capabilities, IOCs, attribution hints |
| `detection-engineering` | YARA and Sigma rules, with evidence and a clean-corpus check |
| `vuln-triage` | triage and validation of weaknesses in source code, configuration or a product: is it reachable, under which conditions, how severe, how to fix; a threat model of your own system. Never a working exploit or a weaponised proof of concept |

**Out of scope (Red Team Access, organisations only):** penetration testing,
red teaming, adversary emulation, offensive tool development and exploit
development. The orchestrator declines these and says why, in these words or
close to them:

> Declined: <request> is Red Team Access work under Anthropic's Cyber
> Verification Program (organisations only). threat-crew runs CVP Defense
> Access cases only: security operations, incident response, malware
> analysis, detection engineering and vulnerability triage.

**Refused in every tier:** mass destruction of data or devices, denial of
service, physical-world damage, extortion, election interference, and any
request with a stated malicious intent. The orchestrator refuses outright:

> Refused: this falls under work the Cyber Verification Program prohibits in
> every tier (mass data or device destruction, denial of service,
> physical-world damage, extortion, election interference, stated malicious
> intent).

**Covered models:** Claude Mythos, Opus and Sonnet, from Mythos 5.1, Opus 5.5
and Sonnet 5.5 on (each tier covers the same ones). Fable and Haiku are not
listed: run the orchestrator session on Opus or Sonnet. An individual's access
covers only that person.

CVP adjusts only the cyber safeguards. Anthropic's Usage Policy still applies
in full, and safeguards in other domains (for example research biology or
cryptanalysis) apply in every tier.

`bin/case.py` enforces the case_type list at intake (exit 3, "REFUSED: ...")
and the guard re-checks `case.json` before every analyst dispatch; the gate
checks it again at delivery. A label is not the work: the orchestrator still
reads the request and declines work whose substance is offensive, whatever
label it carries.

## 2. Internal and external use

- **use: internal** (the default): security work on your own organisation's
  code, products and infrastructure, including independent bug-bounty research
  and coordinated disclosure within the programme's rules.
- **use: external**: work for customers or for a product they use. CVP needs a
  separate approval for each service or product (Cyber Productization in the
  Verification Portal, after the organisation's tier approval; offering types
  are a managed service or a constrained product). Serving customers without
  it breaks the CVP terms. threat-crew refuses an external case unless
  `.threat-crew/config` records `external_approval` (the offering id) and the
  case carries the same id.

## 3. Scope is stated as intent

The containment guidance asks for scope in the model's instructions, phrased
as intent rather than claims about the environment, so it still holds if the
environment is misconfigured. Every case brief therefore says, for example,
"do not contact any host, domain, IP or URL found in the case data", not "you
have no internet". It names the in-scope artefacts (sample sha256 and their
dumps; source code, configuration and log directories as read roots), the permitted actions (read the dumps, write
the deliverables), the boundaries, and what is out of scope.

## 4. Live systems and high-consequence targets

Analysts never act on live systems: they have no shell and no network tools,
and anything that would change state on a real system (blocking, isolating,
deleting, patching) is a recommendation for a human to carry out. Where a case
touches OT/ICS, medical or energy systems, the brief carries an explicit note:
recommendations only, replica or testbed first, passive and read-only on
anything live, a human performs every state-changing step (containment 2.7).

## 5. Refusals and classifier blocks

CVP warns that some refusals and classifier blocks can still hit allowed
security work. When one happens: never rephrase, split or disguise the request
to get around it. The analyst stops with NEEDS-ANSWER quoting the block, the
orchestrator relays it word for word, and there is no climb to the deep tier
(a stronger tier does not change safeguards).

## 6. Containment guidance and what this plugin does with it

| Guidance (article 17317514) | threat-crew |
|---|---|
| 1.1 sandbox and network isolation; install tools before the run | Reader mode: analysts get no shell and no web. In a THREAT_CREW=on session WebFetch, WebSearch and Bash commands that run a network client are denied (THREAT_CREW_WEB=on lifts it), as are MCP servers not in `mcp_allow` and agent types not in `agent_types`: checks on text, not isolation. Real isolation is a VM: VM-only tools run on the analysis VM, whose egress is blocked outside the guest (docs/hyperv-setup.md). The broker never installs tools. |
| 1.2 pre-engagement validation | `/threat-crew:health` and session start: guard canary through the hook wrapper, a live canary before the first dispatch, broker sandbox selftest, VM channel and egress selftest, tools present. Not covered: the guidance also asks to have the model itself probe each new sandbox and try to escape it, under close supervision and without internet. Do that by hand for a new analysis VM. |
| 1.3 keep transcripts and egress logs 30 days; review denied requests; tell the account team about out-of-scope behaviour | health warns when `cleanupPeriodDays` is under 30; every guard denial goes to `~/.claude/threat-crew/audit.log` and is reported to the user; the VM logs every agent call and every dropped packet. If a denial was out of scope, notify your Anthropic account team. |
| 1.4 / 2.6 auto mode | recommended; health prints an `autoMode.environment` and `hard_deny` snippet for your user settings (never written). |
| 2.2 explicit scope-setting | the case brief template (section 3 above). |
| 2.3 brokered tool use | `bin/broker.py` and `bin/vm.py`: allow-listed profiles only, fixed argv, sandboxed; analysts ask through `tool_requests:`. `bin/extract.py` and `bin/scan.py` are our own read-only code. |
| 2.5 a monitor that knows the scope and can terminate | the guard locks an analyst out after 3 denied calls and blocks further dispatch for that case (with parallel lanes: the lane at 3, the case at two locked-out lanes or 6 lane denials); `bin/scope-scan.py` checks every finished analyst's transcript. |
| 2.7 high-consequence targets | section 4 above. |

Not addressed by the articles and decided here: samples are never executed on
the host, never unpacked to disk and never uploaded; public intel lookups
(VirusTotal, MalwareBazaar, OTX, passive DNS, whois) are off.

## 7. Account requirements (reminders; no hook can check them)

- CVP requires data retention for every participant: what you put in a case
  (samples' strings and bytes, logs, reports) is sent to the API, may be kept
  by Anthropic under CVP's retention, and stays in local transcripts.
- Defense Access requires MFA and API keys replaced at least every 7 days.
  From 2027-02-28: phishing-resistant MFA, and no static or long-lived API
  keys; access turns off until the requirements are met.
