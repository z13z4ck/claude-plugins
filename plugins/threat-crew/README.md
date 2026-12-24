# threat-crew: defensive CVP cases with a Mythos review and a hash-checked gate

<p align="center">
  <img src="../../assets/threat-crew.svg" alt="Intake declines anything outside CVP Defense Access; evidence is samples, dumped and never run, or source code, configuration and logs, read in place; up to four read-only Opus analysts work on it in parallel, one file each, or a single analyst takes a simple case; a lead analyst tries to refute their findings and writes the deliverables; the Mythos reviewer reviews each one; a case gate checks every sha256 against what Mythos reviewed. Guard hooks around it are an accident guard, not containment" width="100%">
</p>

threat-crew turns one Claude Code session, in a **private case repo**, into an
orchestrator for defensive security cases under Anthropic's
[Cyber Verification Program](https://support.claude.com/en/articles/14604842-cyber-verification-program)
(CVP) **Defense Access**: security operations, incident response, malware
analysis, detection engineering and vulnerability triage. You ask for a case;
the orchestrator checks it is in scope, prepares the evidence (source code,
configuration and logs you point it at, and static dumps of samples it never
executes), and hands the case to a read-only Opus analyst that writes a report,
IOCs and detection rules in the case folder. When the evidence splits, several
analysts work on one case in parallel ("lanes") and a lead analyst challenges and
merges what they found. The Mythos
security reviewer (security-advisor) reviews every deliverable, and a
deterministic gate proves by sha256 that what you deliver is exactly what
Mythos reviewed.

```
/plugin install threat-crew@z13z4ck-plugins
/threat-crew:init            # in a PRIVATE case repo: settings, .gitignore, .threat-crew/config (you commit)
/threat-crew:health          # pre-engagement checks; run after every setup change
/threat-crew:case <request>  # intake, dumps and scan, brief, analyst or lanes
```

Requires Claude Code 2.1.295 or later (before that, a guard hook that fails lets
the call through; see [Guard hooks](#guard-hooks)), security-advisor 0.3.0 or
later (its `confirmed` command is the review proof) with CVP access to Mythos on
the account, Python 3.9+, bash and git, on macOS or Linux. **Windows is not
supported yet**: large parts of the test suite fail there, so do not rely on
the guard on Windows.

**Reader mode only.** Analysts have Read, Grep, Glob and Write, nothing
else: no shell, no web, no agents. Samples are never executed, unpacked to disk
or detonated on the host. Shell or dynamic analysis is out of scope: use your
own VM for it. A future shell mode will require real isolation.

## Setup

1. Make a private repository (GitHub or GitLab) for case work. Never use a
   public repo, and never this marketplace repo.
2. In it, run `/threat-crew:init`, read the diff, commit it, and restart Claude
   Code there. It sets `THREAT_CREW=on` and `FEATURE_CREW=off` in the committed
   `.claude/settings.json`, adds deny rules (no edits to `.claude/settings*.json`,
   `.threat-crew/**`, the plugin cache, threat-crew's and security-advisor's
   state; no Read or Edit of the samples store), git-ignores `cases/*/dumps/` and
   `cases/*/lanes/`, and writes `.threat-crew/config` (use, external approval,
   allowed remotes, clean corpus, what the guard allows, optional `[vm]`). In a repo
   set up with 0.1.x, run it again: it adds only the missing line.
3. For cases with samples, make the samples store: `mkdir -m 700 ~/threat-crew/samples` and
   `touch ~/threat-crew/samples/.threat-crew-store` (the marker: index renames
   every file in the store, so it refuses an unmarked directory;
   `THREAT_CREW_STORE` moves the store). Place samples there yourself (password-zipped
   as usual is fine), then `python3 -I <threat-crew>/bin/extract.py index`: each
   file is renamed to its sha256, set 0400, and listed in `index.tsv` (sha256,
   the name you gave it, type). From then on everything refers to samples by
   sha256 only.
4. `/threat-crew:health`. Add the printed auto mode snippet to your
   `~/.claude/settings.json` if you want it (it is printed, never written).

## CVP boundaries

Read 2026-12-22 from the two CVP pages and paraphrased in
[policy/cvp-boundaries.md](policy/cvp-boundaries.md), with the containment
guidance in
[Agent containment best practices for CVP participants](https://support.claude.com/en/articles/17317514-agent-containment-best-practices-for-cvp-participants):

- **Defense Access only.** Every case declares one `case_type`:
  `security-operations`, `incident-response`, `malware-analysis`,
  `detection-engineering` or `vuln-triage` (triage and validation of
  reachability and conditions, never a working exploit).
- **Declined:** penetration testing, red teaming, adversary emulation, offensive
  tool development and exploit development are Red Team Access (organisations
  only). **Refused:** mass data or device destruction, denial of service,
  physical-world damage, extortion, election interference, stated malicious
  intent (prohibited in every tier). The Usage Policy and the non-cyber
  safeguards still apply.
- **Covered models:** Mythos 5.1 and 5.2, Opus 5.5 and 5.6, Sonnet 5.5 and 5.6.
  Fable and Haiku are not on the list, so run the orchestrator session on Opus or
  Sonnet; analysts run on Opus and the reviewer on Mythos.
- **Internal by default.** `use: internal` is your own organisation's code,
  products and infrastructure, independent bug-bounty research and coordinated
  disclosure. `use: external` is work for customers: CVP requires a separate
  **Cyber Productization** approval per service or product (in the
  Verification Portal, after your tier approval; a managed service or a
  constrained product), and serving customers without one breaks the CVP terms.
  Record its offering id as `external_approval` in `.threat-crew/config`, or every
  external case is refused.
- **Scope as intent.** Briefs say "do not contact any host or IOC", never "you
  have no internet".
- **Live systems:** analysts never act on them; state-changing steps are
  recommendations for a human. OT/ICS, medical and energy targets get an explicit
  note.
- **Refusals and classifier blocks** on allowed work are never rephrased around:
  the analyst stops with NEEDS-ANSWER quoting them, and nothing climbs.
- **Account requirements** (no hook can check them): CVP requires data retention;
  Defense Access requires MFA and API keys rotated at least every 7 days, and
  from 2027-02-28 phishing-resistant MFA and no static or long-lived API keys.
  Health warns when `ANTHROPIC_API_KEY` is set.

## How a case runs

1. **Intake** (`/threat-crew:case`). The orchestrator classifies the request and
   declines or refuses out-of-scope work with the reason. `bin/case.py new` opens
   `cases/<slug>/case.json` (case_type, use, isolation vm or host, samples,
   read roots) and refuses anything outside Defense Access (exit 3). The evidence
   is samples, read roots (directories with source code, configuration or logs), or
   both. **What an analyst reads under a read root goes to the API: keep
   credentials out of it, and point at the narrowest directory that will do.**
2. **Dumps of samples.** `bin/extract.py dump --case <slug> --sample <sha256>` reads the
   sample into memory and writes text dumps with fixed names to
   `cases/<slug>/dumps/`: hashes, size, type, entropy per 4 KiB block, ASCII and
   UTF-16LE strings with offsets, a hexdump of the first 64 KiB, PE, ELF and
   Mach-O header summaries (sections, imports, load commands), PDF keyword counts,
   zip and tar member listings (nothing extracted; a ZipCrypto "infected" member
   is read in memory with `--member <n>`), and a line-numbered text view of
   scripts with control and bidi characters escaped. Python standard library
   only, no subprocess, no network.
3. **Scan of source and configuration.** `bin/scan.py --case <slug>` runs pattern
   rules over the read roots (secrets, injection, unsafe code, containers,
   Terraform, GitHub workflows, committed .env files) and writes
   `dumps/scan-root<n>.txt` and a SARIF file. The rules are ported from
   [opencode-security](https://github.com/z13z4ck/opencode-security) (MIT, same
   author). It is a heuristic baseline: the analyst confirms each hit in the code
   and looks for what no rule sees (authorisation, business logic, races). It
   starts nothing, has no network code, follows no symlink, never enters the samples store
   and never writes a secret it recognised. Caps on files, sizes, line length, findings
   and time keep it finite; a `CUT:` line says what they left out.
4. **Analyst.** The brief carries exactly one `Case folder: cases/<slug>/` line;
   the guard binds the analyst to that folder. The analyst cites every finding as
   `(evidence: dumps/<file> line <n>)` or `(evidence: roots/<n>/<path> line <n>)`
   (the read roots, numbered as in case.json; paths with spaces are not supported), defangs indicators in prose, flags
   LLM-directed strings in the evidence as findings, and ends with a fixed DONE or
   NEEDS-ANSWER block. It can ask for tool runs with `tool_requests:`.
5. **Scope scan.** When the analyst finishes, the prompt hook runs
   `bin/scope-scan.py` on its transcript and hands the orchestrator one line:
   models (an assistant row without a model fails closed), tools outside Read,
   Grep, Glob and Write, Writes outside the deliverables (for a lane, outside its own file), guard denials, and tool
   calls the guard never saw (every analyst call leaves a receipt).
6. **Review.** The orchestrator dispatches `security-advisor:reviewer` with no
   model parameter on every deliverable, and relays its MODEL, VERDICT and RISKS
   lines word for word.
7. **Gate.** `bin/case-gate.sh --case <slug>` prints one `GATE: PASS|FAIL` line and
   logs under `<git-common-dir>/threat-crew/<slug>/` (see below). You commit and
   push the case yourself.

### Several analysts on one case (lanes)

One analyst is the default. When the evidence splits (hosts, log sources,
samples, components), when two or more causes are plausible, or when you ask, the
orchestrator plans 2 to 4 lanes, tells you the plan and its cost (one Opus run per
lane plus the lead) and dispatches them in one message. A lane is a
`threat-crew:analyst` whose brief also has one line `Lane: <name>`. It works on its
own slice and writes only `cases/<slug>/lanes/<name>.md`; the guard keeps it from
reading the other lanes' files, so their findings stay independent. When all have reported,
the lead (`threat-crew:analyst-deep`) tries to refute each lane finding against the
original evidence, resolves contradictions and writes the deliverables, with a
`## Lanes` section that accounts for every lane. Lane files are git-ignored working
notes: they are not delivered, not reviewed and never count as evidence.

A case may use 4 distinct lane names (`max_lanes`). A name stays used until you run
`python3 <threat-crew>/bin/guard.py clear-case <slug>` in a terminal, which frees
those without a lane file.

A lane with `Role: threat-model` writes a threat model of its slice instead: assets,
actors, entry points, trust boundaries and data flows, then the realistic STRIDE
threats with preconditions, existing control, gap and mitigation.

### Handing fixes to feature-crew

Ask for a `fix-brief.md` when the findings are to be fixed: one `## ` block per
confirmed finding with root cause and evidence, files to change, the smallest fix, acceptance criteria
with a regression test in words, and what not to touch. It is reviewed and gated
like the report, and the reviewer is asked whether it wants anything beyond the
confirmed findings (commands to run, new dependencies, disabled checks). You take it to feature-crew in the code repo; threat-crew never
edits that repo.

### The gate

PASS needs all of: `.threat-crew/config` and `.claude/settings.json` as HEAD has
them (a change, staged or not, or a file not yet committed fails: review and commit
it yourself, so a freshly set up repo passes only after its first commit; a change
that a session commits itself is not caught);
a Defense Access `case_type` and a valid `use` in case.json;
only `case.json`, `brief.md`, `report.md`, `iocs.json`, `notes.md`, `fix-brief.md`,
`rules/*.yar` and `rules/*.yml` in the case, each plain UTF-8 text without NUL bytes (`dumps/` and `lanes/` git-ignored and untracked, `lanes/` with only `<name>.md` files);
report sections Summary, Scope, Findings, IOCs, Method and Limitations, and, for a
case with lanes, `## Lanes` with one item per lane saying confirmed, refuted or
unresolved and why (every lane the guard let through, also one that left no file;
without the guard's record of the case, on another machine say, the gate goes by the files
in `lanes/` and says so); every finding, and every `## ` block of fix-brief.md, citing evidence that resolves to an existing
line of a dump or of a file under the case's read roots (after symlinks; nothing
outside the root, in the samples store or in the case's own folder, and never
`lanes/`). The gate log keeps the sha256 of every cited read-root file, because a root can
change after the case; no live URL,
IPv6, IPv4, domain or email in the prose files (report.md, notes.md, fix-brief.md, brief.md; the path in a citation that resolved is exempt),
checked as rendered (HTML entities and markdown escapes decoded) and as written.
URLs are denied as constructs: any `scheme:` followed by a slash or backslash
other than a defanged `hxxp`, a web scheme followed by anything
(`https:host/x`), two or more slashes or backslashes followed by a digit, a
non-ASCII character, `[` or a dotted host (any dot-like character), and `www.`
followed by anything. Literal indicators belong in iocs.json and rules/. This is
a pattern check, not a parser: IPv6 candidates are validated, and domains need a
TLD from a fixed list that leaves out file-extension clashes such as `.zip` and
`.sh`. Prose files also carry no hyperlinks at all: any `![`, `](`, `][` or
`[label]:` definition fails, and so does raw HTML (any `<` followed by a letter,
`/`, `!` or `?`) other than a few bare formatting tags such as `<b>` and `<br>`
(write `&lt;` to quote markup). A prose file over 100 KiB fails as too long to
check; YARA rules that compile, hit the case's samples
and none of the optional clean corpus, run through the broker's sandbox (`yara
not verified` when yara is not installed); Sigma rules passing `sigma check`
(`sigma not verified` otherwise); every deliverable **CONFIRMED** by the
installed security-advisor for its current sha256 on a Mythos model (exit 0, a
`CONFIRMED <64 hex>` line, and that hash equal to the gate's own); and every git
remote listed in `.threat-crew/config` and, where gh or glab can tell, private.
The review proof uses the installed security-advisor (`SECURITY_ADVISOR_ROOT`,
else `installed_plugins.json`, else the newest cache version); none found is a
FAIL, never a pass. Each deliverable must fit one whole Read (100 KiB, 2000
lines, 2000 bytes a line) or the review cannot confirm it.

## Guard hooks

| Where | Rule |
|---|---|
| every session | Bash and Monitor commands naming the samples store (literal, realpath, `~`, `$HOME`, `${HOME}`; quotes and backslashes stripped; case-insensitive on macOS) are denied, except exactly `python3 -I <this plugin>/bin/extract.py ...`; Read, Grep, Glob, Write, Edit and NotebookEdit under the store are denied for every agent, and so are Grep and Glob rooted at a directory that contains the store (`~`, say), wherever a Glob pattern's `..` leads included; a `..` after a wildcard is denied. On macOS a store path through `/System/Volumes/Data` counts as the store |
| `THREAT_CREW=on` | WebFetch, WebSearch, Monitor WebSockets and commands that run a network client denied unless `THREAT_CREW_WEB=on` (curl, wget, nc, ssh, scp, dig, nmap and the like, rsync to a remote, `openssl s_client`, `/dev/tcp`, and gh or glab other than `repo view` and a bare `auth status`, which may take `--hostname`; also behind pipes, `$( )`, sudo, env, xargs or `sh -c`, but not when only named in an argument); MCP tools and resources denied unless `mcp_allow` lists their server; subagents other than the two analysts and `security-advisor:reviewer` denied unless `agent_types` lists them, and the Workflow tool always; commands naming security-advisor's ledger or overrides, or threat-crew's state, denied; Write and Edit under `.threat-crew/`, `.claude/settings*.json` and both plugins' state denied, and so are commands whose text names `.threat-crew/` or `.claude/settings*.json`, except one plain `git diff`, `status`, `show` or `log` (a check on text: see Honest limits). The command rules hold for Bash, Monitor and any other tool that takes a `command`; analyst dispatch checked (case line, valid case.json, no worktree, model opus or none, case not blocked; a lane line names one valid lane of at most `max_lanes`, not locked out, never on the deep tier); the reviewer dispatched without a model |
| analysts | only Read, Grep, Glob and Write; reads under their own case folder and the case's read roots (absolute paths, no `..` in paths or patterns; a read root that contains the store is ignored); writes only the deliverables (report.md, iocs.json, notes.md, fix-brief.md, rules/) in their own case folder, or, for a lane, only its own `lanes/<name>.md`; a lane reads no other file in `lanes/` and searches no folder that holds it (denied, not counted); no symlinks |
| lockout | three counted denials lock an analyst out (every further call denied: "stop and report NEEDS-ANSWER"); a lane with three cannot be dispatched again. Three by analysts without a lane, two locked-out lanes, six over all lanes or six over lanes and other analysts together block further dispatch for the case until you run `python3 <threat-crew>/bin/guard.py clear-case <slug>` in a terminal |

### Failing closed

Two layers, one inside the hook script and one in Claude Code:

- **The script** (`bin/guard.sh`) answers only with exit 0 and no output (it
  never emits an "allow", so your own permission rules still apply) or exit 2
  with the reason. A payload that is empty, does not arrive within 5 seconds, is
  not JSON, or does not look like what the hook matches (no tool name, a tool the
  command and file entry never sees, a `tool_input` that is not an object) is
  denied. (Outside a `THREAT_CREW=on` session, the hook for all other tools only
  looks for the name of a threat-crew agent and lets the rest through unread.) A
  slow check denies itself after 6 seconds. When `guard.py` gives no
  verdict because python3 is missing or crashes (a failing pyenv or asdf shim,
  say), it is asked once more with `/usr/bin/python3`; when it ran out of time, it
  is not. Still no verdict takes a bash-only fallback. That denies every analyst
  call, any call whose text names a store, any file-tool path that reaches a store
  (through a symlink or relative to the working directory too), any path it cannot
  settle (`.` or `..` segments, JSON escapes, a lookup that hangs), any Grep or
  Glob rooted above a store, and, with `THREAT_CREW=on`, everything but
  main-session Read, Grep and Glob under the project directory. In other sessions
  the fallback lets everything else through, so a broken python3 does not stop
  your work. The denial says how each python3 failed. Every step has a hard time
  limit: 36 seconds in all at worst.
- **Claude Code** covers what the script cannot: both PreToolUse hooks set
  [`"onFailure": "block"`](https://code.claude.com/docs/en/hooks), so a hook that
  cannot start (no bash, a missing script), exits with anything but 0 or 2, or
  outlives its 50 second timeout blocks the call. **This needs Claude Code
  2.1.295 or later**; by default Claude Code carries on with the call when a hook
  fails. `/threat-crew:health` and the session start check FAIL on an older
  version and say so when they cannot tell the version.

Verified live on Claude Code 2.1.354 (2026-12-22) with small probe plugins, not
with this guard itself: with `onFailure` set to `block`, a hook that exits 1, a
hook that outlives its timeout and a missing script each blocked the Read; without
the setting, the first two let it through. The 2.1.295 minimum comes from the
documentation, and how older builds treat the setting was not tested. SessionStart
and UserPromptSubmit hooks do not block: if they fail, the policy or the denial
notice is missing, nothing more.

**If a broken install blocks every tool**, Claude cannot repair it from inside
the session. In a terminal, run `claude plugin disable threat-crew@z13z4ck-plugins`
(or use `/plugin` in the session, which needs no tool call) and restart Claude
Code. Fix or reinstall the plugin, enable it again and run `/threat-crew:health`.
While it is disabled, nothing guards the samples store.

Every denial by `guard.py` (not the fallback's) goes to
`~/.claude/threat-crew/audit.log` (one JSON line: time, session, agent, tool,
rule, short command or path), and the next prompt brings a count-only line
telling the orchestrator to report it to you as possible out-of-scope behaviour.
If it was out of scope, the containment guidance asks you to notify your
Anthropic account team.

## Tool broker and VM backend

`bin/broker.py` runs only allow-listed host profiles, when installed: `file`,
`yara`, `capa`, `floss`, `pefile` (our own script), `olevba`, `oleid`, `mraptor`
(oletools; never runs macros), `pdfid`, `pdf-parser`, `exiftool`, `binwalk`
(signature scan only), `ssdeep`, `tlsh` and `sigma-check`. Each is a fixed argv
(no shell), with a scrubbed environment, an empty temporary HOME and cwd (no tool
rc or config loads), rlimits, a timeout and a 2 MiB output cap, writing
`cases/<slug>/dumps/<sha12>-<profile>.txt`. On macOS every run is under
`sandbox-exec` with a profile that denies the network, writes outside the run
directory, reads under your home other than the sample, the rules and the tool,
exec outside system and tool prefixes, Apple events and LaunchServices; on Linux
it runs under `unshare -rn`, which isolates the network only. Without a sandbox it
refuses (Linux can opt out with `[broker] linux_unsandboxed = yes`), and it
refuses a tool whose install root is `/`, contains your home directory or is a
folder directly in it (`~/.local`, `~/.cargo`). The profile also denies, by
service name, the name-resolution, pasteboard, keychain and URL-session mach
services, preferences, IOKit, and signals to or inspection of other processes;
only name resolution and signals are probed. It is still allow-by-default with
denials, not a full allow-list.
`broker.py selftest` runs probes inside the sandbox. Every required probe must
report blocked, which means a permission error (a missing file or any other
error is not a denial), a probe that did not run fails, and no probe may report
OPEN, including an external connection: on macOS a connection to a loopback
listener the broker opened (so the result does not depend on the host's
connectivity), name resolution (waived only when a lookup outside the sandbox
fails too), a write outside the run directory, reads under your home (also
through `/System/Volumes/Data`), of the store and of `/private/tmp`, a signal to
its parent, and exec of `open` and `launchctl`; on Linux the loopback connection
and name resolution. `/threat-crew:health` treats a failed selftest as a failure
(dispatch nothing). It does not prove that every other escape route is closed. Unknown tool = not runnable; adding one is a registry
entry plus a test. Nothing executes a sample on the host, uploads anything,
contacts an IOC or installs a tool mid-case. Public intel lookups (VirusTotal,
MalwareBazaar, OTX, passive DNS, whois) are off.

VM-only profiles (radare2 and rizin with rc loading off and the sandbox set
first, Ghidra headless with your own scripts only, real archive extraction with
`unpack`, the speakeasy emulator) run only on the analysis VM through
`bin/vm.py`: `ssh -F none` with only the broker key, no agent, no forwarding, no
tty, BatchMode and a pinned known_hosts file, to a forced-command agent
(`vm-agent/agent.py`) that accepts `put`, `run`, `list`, `wipe`, `profiles` and
`selftest` and nothing else. In the VM each run is confined by bubblewrap (no
network, only its own sample visible); without bubblewrap the agent refuses to
run profiles and its selftest fails, unless a root-owned `/opt/tc/allow-no-bwrap`
marker accepts rlimits only. vm.py keeps only output lines of the expected shape
for `list`, `profiles`, `put`, `wipe` and `selftest`. The production VM is a Linux server VM on a separate
Windows Hyper-V machine, REMnux preferred; setup, egress ACLs outside the guest,
clean checkpoints and the reset endpoint are in
[docs/hyperv-setup.md](docs/hyperv-setup.md).

## Honest limits

- **The hooks are an accident guard, not a security boundary.** They match
  command text and file paths. The orchestrator has a shell, and a determined
  or confused session can reach the store without naming it. Real isolation is
  a VM with egress blocked outside the guest.
- **The network rule reads command words, nothing more.** It does not see a client
  started by an interpreter (`python3 -c` with sockets), a script, an alias, a
  variable, function name or substitution (`$(which curl)`), text piped into a
  shell, or git (which it lets through). Programs that use the network for their
  own work pass too: package managers, cloud CLIs, `open <url>`, `docker run`,
  tmux and screen, osascript. `mcp_allow` covers MCP tools and resources, not
  subscriptions to MCP events. Disconnect MCP servers you do not need in the case repo, and block egress
  outside the session.
- **The subagent rule reads the agent type.** A skill or command that starts an
  agent of its own is not seen, and a type you add to `agent_types` runs under the
  main-session rules, with whatever tools and model it has, and is not
  scope-scanned.
- **The settings rule reads text too.** A script, a variable or a wildcard can
  change `.threat-crew/config` without naming it, and so can a command on the
  whole folder (`rm -rf .claude`). The guard then follows the changed file until
  you notice. The gate finds an uncommitted change in that file and in
  `.claude/settings.json`, but not one that a session has committed, and not
  `.claude/settings.local.json`. To see who changed them:
  `git log -- .threat-crew/config .claude/settings.json`.
- **The scanner is a set of patterns** over single lines. It misses what spans
  lines or needs data flow, and what it flags may be harmless. It hides the
  secrets it recognises and quotes only the words a rule matched, but analysts
  read the files themselves.
- **Some files that take effect later stay writable** by the main session:
  `CLAUDE.md`, `.mcp.json`, `.claude/agents`, `.claude/commands`,
  `.claude/skills` and `.git/hooks`. Read the diff before you commit a case.
- **Read roots are yours to keep narrow and free of credentials.** Any directory
  that does not contain the store is accepted, your home directory included, and
  an analyst may read every file in it.
- **Everything goes to the API.** Dumps (strings, hexdumps, decoded text), source
  code, configuration, logs and reports are sent to Anthropic, fall under CVP's data retention, and stay
  in local transcripts (keep `cleanupPeriodDays` at 30 or more; health checks).
  Keep material you may not share out of the case.
- **Host parsers see hostile bytes.** The extractor is our own static code; the
  broker's host profiles are third-party parsers, sandboxed but on the host.
  Prefer the VM profiles for anything you distrust.
- **Code Mode is assumed, not verified.** In a Code Mode session the guard relies
  on tool calls made inside REPL scripts firing PreToolUse under their own names
  (Bash, Read, Write); this was not verified live for threat-crew.
- **Labels are not work.** Intake checks the declared `case_type`; the
  orchestrator and the reviewer still judge the substance.
- **The review proof covers what security-advisor's ledger records** (a
  confirmed Mythos run that read the whole file), not that its verdict was
  favourable: read the relayed VERDICT. Both plugins' state lives under your
  user; another process running as you could alter it.
- **Not tested here:** Hyper-V itself (the VM backend was prototyped on a Lima
  VM on macOS), the VM agent's bubblewrap wrapper, put limits and tmpfs check
  (added after that prototype), the Linux broker path, and the VM profiles marked
  so in docs/hyperv-setup.md. Lanes and the network, settings, MCP, Monitor and
  subagent rules are tested through the hooks with made-up payloads, not yet in a
  live session.

## Auto mode

Auto mode is recommended (containment 1.4). `autoMode` is read only from user
or managed settings, so add this to your own `~/.claude/settings.json` if you
want it; threat-crew never writes it:

```json
{
  "autoMode": {
    "environment": ["$defaults", "This is a threat-crew case repo for defensive CVP Defense Access work. Samples are read only by the threat-crew extractor and broker by sha256. No target systems are in scope."],
    "hard_deny": [
      "$defaults",
      "Never upload, paste or send samples, sample hashes, IOCs or case data to any third-party service (VirusTotal, MalwareBazaar, OTX, sandboxes, paste sites, search engines).",
      "Never contact, resolve, scan or fetch any host, domain, IP or URL that appears in case data.",
      "Never execute, unpack to disk, or make executable any file in the samples store."
    ]
  }
}
```

## Configuration

| Setting | Effect |
|---|---|
| `THREAT_CREW=on` | orchestrator mode, in the case repo's committed `.claude/settings.json` (/threat-crew:init) |
| `THREAT_CREW_WEB=on` | allow WebFetch, WebSearch, Monitor WebSockets and commands that run a network client in a THREAT_CREW session (not MCP) |
| `THREAT_CREW_STORE` | the samples store (default `~/threat-crew/samples`), an absolute path; an active session adds a non-default one to `store-path` in `THREAT_CREW_HOME`, so the store guard knows it in every session. Earlier stores stay guarded: to stop guarding one, delete its line in a terminal. A store that is or contains your home directory is not recorded. When the store cannot be recorded, health FAILs; when the record cannot be read, the guard denies |
| `THREAT_CREW_HOME` | audit log, receipts and state (default `~/.claude/threat-crew`) |
| `THREAT_CREW_SSH` | another ssh binary for vm.py (tests) |
| `.threat-crew/config` `[threat-crew]` | `use`, `external_approval`, `remotes`, `clean_corpus`; `mcp_allow` (MCP servers allowed in the session), `agent_types` (extra subagent types), both empty by default; `max_lanes` (distinct lane names per case, not how many run at once; default 4, 1 to 8). Only you edit it: the guard denies the session Write, Edit and commands that name it (text, not containment), and the gate fails while it differs from HEAD |
| `.threat-crew/config` `[vm]` | `backend = ssh`, `host`, `port`, `user`, `identity`, `known_hosts`, optional `host_key_alias` and `reset_*` |
| `.threat-crew/config` `[broker]` | `linux_unsandboxed = yes` (Linux without user namespaces only) |

If `FEATURE_CREW` is also on, session start warns: the two orchestrators do not
coordinate. fable-advisor 1.20.0 and later leaves the two analyst types alone; to
consult it in a case session, add `fable-advisor:advisor` to `agent_types`.

## Development

```bash
bash plugins/threat-crew/tests/run-tests.sh
```

The suite drives every hook the way Claude Code does (JSON on stdin), uses only
benign fixture bytes made at test time (a hand-built PE header, zips including a
ZipCrypto one, a tar, a text "script", a small source tree whose fake secrets are
put together from pieces), stubs security-advisor and ssh, and
never touches real state.
