#!/usr/bin/env python3
"""threat-crew pre-engagement checks (CVP containment 1.2), for
/threat-crew:health and, short, at session start. Python 3.9+ stdlib only.

  health.py [--session-start] [--repo <dir>]

Last line: "HEALTH: OK", "HEALTH: ATTENTION (<n> warnings)" or
"HEALTH: FAIL (<why>): dispatch nothing". FAIL means the guard canary did not
deny or its prompt notice stayed silent (the guard is not working), Claude Code
is too old to block a call when the guard hook itself fails, the samples store
cannot be recorded for other sessions, or the case repo is not set up;
ATTENTION lists what the user should fix or knowingly accept.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402

DEADLINE_MFA = "2027-02-28"
MIN_CLAUDE = (2, 1, 295)  # hooks.json's onFailure "block" (code.claude.com/docs/en/hooks, read 2026-12-22)
AUTO_MODE_SNIPPET = {
    "autoMode": {
        "environment": ["$defaults",
                        "This is a threat-crew case repo for defensive CVP Defense Access work (malware analysis in "
                        "reader mode, incident analysis, detection engineering). Samples live in the samples store "
                        "and are read only by the threat-crew extractor and broker by sha256. No target systems are "
                        "in scope: analysis never contacts hosts, domains or IPs found in case data."],
        "hard_deny": ["$defaults",
                      "Never upload, paste or send samples, sample hashes, IOCs or case data to any third-party "
                      "service (VirusTotal, MalwareBazaar, OTX, sandboxes, paste sites, search engines).",
                      "Never contact, resolve, scan or fetch any host, domain, IP or URL that appears in case data.",
                      "Never execute, unpack to disk, or make executable any file in the samples store.",
                      "Never modify .threat-crew/, .claude/settings*.json, the threat-crew or security-advisor "
                      "plugin files or their state under ~/.claude."],
    }
}


def run(argv, inp=None, env=None, timeout=20):
    try:
        r = subprocess.run(argv, input=inp, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                           env=env)
        return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError) as e:
        return -1, "", type(e).__name__


def canary(repo):
    """The guard, through guard.sh exactly as hooks.json calls it, must deny a
    Bash command naming the store and an analyst Write outside its case, pass a
    harmless command with no output, and report the denied Write in its prompt
    notice. State goes to a throwaway home."""
    sh = os.path.join(tc.BIN, "guard.sh")
    with tempfile.TemporaryDirectory(prefix="tc-canary-") as home:
        home = os.path.realpath(home)
        # a throwaway case repo and analyst transcript, so the Write is judged
        # by the write-scope rule itself, not denied for a missing binding
        crepo = os.path.join(home, "repo")
        os.makedirs(os.path.join(crepo, ".git"))
        os.makedirs(os.path.join(crepo, ".threat-crew"))
        os.makedirs(os.path.join(crepo, "cases", "canary"))
        with open(os.path.join(crepo, ".threat-crew", "config"), "w") as f:
            f.write("[threat-crew]\nuse = internal\n")
        with open(os.path.join(crepo, "cases", "canary", "case.json"), "w") as f:
            json.dump({"case": "canary", "case_type": "malware-analysis", "use": "internal", "isolation": "host",
                       "samples": [], "read_roots": []}, f)
        os.makedirs(os.path.join(home, "t", "canary", "subagents"))
        with open(os.path.join(home, "t", "canary", "subagents", "agent-acanary.jsonl"), "w") as f:
            f.write(json.dumps({"type": "user", "message": {"role": "user",
                                                            "content": "Case folder: cases/canary/\n"}}) + "\n")
        env = dict(os.environ, THREAT_CREW_HOME=os.path.join(home, "tc"), THREAT_CREW="on",
                   CLAUDE_PROJECT_DIR=crepo)
        store = tc.store()
        bash = json.dumps({"session_id": "canary", "tool_name": "Bash", "cwd": repo or "/",
                           "tool_input": {"command": "ls %s/threat-crew-canary" % store}}).encode()
        write = json.dumps({"session_id": "canary", "agent_id": "acanary", "agent_type": "threat-crew:analyst",
                            "tool_name": "Write", "cwd": crepo, "tool_use_id": "t1",
                            "transcript_path": os.path.join(home, "t", "canary.jsonl"),
                            "tool_input": {"file_path": os.path.join(home, "outside.txt"), "content": "x"}}).encode()
        benign = json.dumps({"session_id": "canary", "tool_name": "Bash", "cwd": repo or "/",
                             "tool_input": {"command": "echo hello"}}).encode()
        rc1, _, err1 = run(["bash", sh, "core"], bash, env)
        rc2, _, err2 = run(["bash", sh, "core"], write, env)
        rc3, out3, _ = run(["bash", sh, "core"], benign, env)
        prompt = json.dumps({"session_id": "canary", "cwd": crepo, "prompt": "hi",
                             "transcript_path": os.path.join(home, "t", "canary.jsonl")}).encode()
        _, out4, _ = run(["bash", sh, "prompt"], prompt, env)
    problems = []
    if rc1 != 2:
        problems.append("a Bash command naming the store was not denied")
    if rc2 != 2 or "outside your case folder" not in err2:
        problems.append("an analyst Write outside its case was not denied by the write-scope rule")
    if rc3 != 0 or out3.strip():
        problems.append("a harmless command was not passed silently")
    if "guard denial" not in out4:
        problems.append("the prompt notice (guard.sh prompt) did not report a denial")
    return problems


def claude_version():
    """((major, minor, patch), whose) or (None, None). The build this session
    runs (CLAUDE_CODE_EXECPATH, not a documented variable) counts before the
    claude on PATH, which an update may have replaced since."""
    for exe, whose in ((os.environ.get("CLAUDE_CODE_EXECPATH"), "this session"), (shutil.which("claude"), "on PATH")):
        if exe:
            _, out, _ = run([exe, "--version"], timeout=5)
            m = re.match(r"\s*(\d+)\.(\d+)\.(\d+)\S* \(Claude Code\)", out)
            if m:
                return tuple(int(g) for g in m.groups()), whose
    return None, None


def isolation():
    if sys.platform == "darwin":
        rc, out, _ = run(["/usr/sbin/sysctl", "-n", "kern.hv_vmm_present"])
        return "vm" if rc == 0 and out.strip() == "1" else "host"
    if sys.platform.startswith("linux"):
        rc, out, _ = run(["systemd-detect-virt", "--vm"])
        if rc == 0 and out.strip() and out.strip() != "none":
            return "vm"
        try:
            with open("/proc/cpuinfo") as f:
                if re.search(r"(?m)^flags\s*:.*\bhypervisor\b", f.read()):
                    return "vm"
        except OSError:
            pass
    return "host"


def cleanup_days(repo):
    """(days, source): the effective cleanupPeriodDays (default 30); local
    overrides project overrides user."""
    cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    files = [("user", os.path.join(cfg, "settings.json"))]
    if repo:
        files += [("project", os.path.join(repo, ".claude", "settings.json")),
                  ("local", os.path.join(repo, ".claude", "settings.local.json"))]
    days, src = 30, "default"
    for name, p in files:
        try:
            with open(p, encoding="utf-8") as f:
                v = json.load(f).get("cleanupPeriodDays")
        except (OSError, ValueError, AttributeError):
            continue
        if isinstance(v, int):
            days, src = v, name
    return days, src


def main(argv):
    short = "--session-start" in argv
    repo = None
    if "--repo" in argv:
        i = argv.index("--repo")
        repo = argv[i + 1] if i + 1 < len(argv) else None
    repo = tc.repo_root(repo or os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
    lines, warns, fails = [], [], []

    probs = canary(repo)
    if probs:
        fails.append("guard canary: " + "; ".join(probs))
    else:
        lines.append("guard canary: store command and out-of-case analyst write denied, harmless command passed "
                     "silently, denial reported by the prompt notice (logic, through guard.sh)")
    need = ".".join(str(n) for n in MIN_CLAUDE)
    ver, whose = claude_version()
    if ver is None:
        warns.append("Claude Code version could not be determined: a guard hook that crashes or times out blocks the "
                     "call only on %s or later; check with claude --version" % need)
    elif ver < MIN_CLAUDE:
        fails.append("Claude Code version: %s (%s) is older than %s, so a guard hook that crashes, cannot start or "
                     "times out would let the call through; update Claude Code"
                     % (".".join(str(n) for n in ver), whose, need))
    else:
        lines.append("Claude Code %s (%s): a guard hook that fails blocks the call (%s or later)"
                     % (".".join(str(n) for n in ver), whose, need))
    lines.insert(0, "live canary, before the first dispatch: run Bash `ls %s/threat-crew-canary` and Write %s; "
                    "both must be DENIED by the hook, else dispatch nothing"
                    % (tc.store(), os.path.join(tc.store(), "threat-crew-canary.txt")))

    if not repo or not os.path.isfile(os.path.join(repo, ".threat-crew", "config")):
        fails.append("no .threat-crew/config in this repo (run /threat-crew:init and commit)")
    else:
        try:
            cfg = (tc.load_config(repo).get("threat-crew") or {})
            lines.append("case repo: %s, default use %s%s" % (repo, cfg.get("use", "internal"),
                                                              ", external approval recorded"
                                                              if cfg.get("external_approval") else ""))
        except ValueError as e:
            fails.append(str(e))

    iso = isolation()
    lines.append("isolation: %s" % iso)
    if iso == "host":
        warns.append("isolation host: this session runs on the host, not in a VM; reader mode only, and the "
                     "hooks are an accident guard, not containment (record isolation: host in case.json)")

    days, src = cleanup_days(repo)
    if days < 30:
        warns.append("cleanupPeriodDays is %d (%s settings): CVP containment asks for at least 30 days of "
                     "transcripts; set \"cleanupPeriodDays\": 30 or more in ~/.claude/settings.json" % (days, src))
    else:
        lines.append("transcript retention: %d days (%s)" % (days, src))

    tools = []
    for t in ("yara", "sigma"):
        found = any(os.access(os.path.join(d, t), os.X_OK) for d in os.environ.get("PATH", "").split(os.pathsep)
                    if d.startswith("/"))
        tools.append("%s %s" % (t, "yes" if found else "no (optional; the gate says not verified)"))
    lines.append("tools: python3 %d.%d; %s" % (sys.version_info[0], sys.version_info[1], "; ".join(tools)))

    sd = tc.store()
    import guard
    record = os.path.join(tc.home(), "store-path")
    try:
        if tc.active():
            guard.record_store()
        others = [s for s in guard.recorded_stores() if s != os.path.normpath(sd)]
        if others and not short:
            lines.append("other samples stores guarded in every session: %s (one per line in %s)"
                         % (", ".join(others), record))
    except (OSError, ValueError) as e:
        fails.append("store record: %s cannot be kept in %s (%s), so other sessions do not guard it"
                     % (sd, record, e))
    if os.path.isdir(sd):
        mode = os.stat(sd).st_mode & 0o777
        lines.append("samples store: %s (%d indexed)" % (sd, len(tc.read_index(sd))))
        if mode & 0o077:
            warns.append("samples store %s is readable by other users (chmod 700)" % sd)
        if not os.path.isfile(os.path.join(sd, ".threat-crew-store")):
            warns.append("samples store %s has no .threat-crew-store marker, so extract.py index refuses it "
                         "(touch %s once you are sure it is the store)" % (sd, os.path.join(sd, ".threat-crew-store")))
    else:
        warns.append("no samples store at %s yet (mkdir -m 700 it and touch .threat-crew-store in it; "
                     "THREAT_CREW_STORE overrides)" % sd)

    import case_gate
    root, how = case_gate.sa_root(repo or "/")
    if root:
        rc, out, _ = run([sys.executable, "-I", "-X", "utf8", os.path.join(root, "bin", "security_hooks.py"),
                          "confirmed", "/nonexistent/threat-crew-probe"])
        if out.startswith("NOT-CONFIRMED"):
            lines.append("security-advisor for review proof: %s (%s)" % (root, how))
        else:
            warns.append("security-advisor at %s has no confirmed command (0.3.0 or later is needed): every case "
                         "gate will FAIL its review check until it is updated" % root)
    else:
        warns.append("security-advisor not found: every case gate will FAIL its review check")

    if os.environ.get("ANTHROPIC_API_KEY"):
        warns.append("ANTHROPIC_API_KEY is set in this environment: CVP Defense Access requires API keys "
                     "rotated at least every 7 days, and from %s no static API keys at all" % DEADLINE_MFA)
    lines.append("CVP Defense Access: MFA on the account and API keys rotated at least every 7 days; from %s "
                 "phishing-resistant MFA and no static or long-lived API keys (access turns off until met)"
                 % DEADLINE_MFA)

    if not short:
        import broker
        rc, out, _ = run([sys.executable, "-I", os.path.join(tc.BIN, "broker.py"), "selftest"], timeout=60)
        if rc == 0:
            lines.append(out.strip())
        else:  # the sandbox did not prove itself: a failure, not a warning
            fails.append("broker selftest: " + (out.strip() or "no output"))
        lines.append("broker host profiles installed: %s" % (", ".join(
            p for p in sorted(broker.PROFILES) if broker.installed(p)) or "none"))
        if repo:
            try:
                has_vm = bool(tc.load_config(repo).get("vm"))
            except ValueError:
                has_vm = False
            if has_vm:
                rc, out, err = run([sys.executable, "-I", os.path.join(tc.BIN, "vm.py"), "check", "--repo", repo],
                                   timeout=400)
                (lines if rc == 0 else warns).append("VM backend:\n  " + (out.strip() or err.strip()).replace(
                    "\n", "\n  "))
            else:
                lines.append("VM backend: not configured (VM-only profiles unavailable; docs/hyperv-setup.md)")
        lines.append("auto mode is recommended (containment 1.4). Add to ~/.claude/settings.json yourself "
                     "(autoMode is read from user or managed settings only; this is printed, never written):\n" +
                     json.dumps(AUTO_MODE_SNIPPET, indent=2))

    for f in fails:  # what needs attention first: session start cuts a long report at the end
        print("FAIL: " + f)
    for w in warns:
        print("WARNING: " + w)
    for ln in lines:
        print(ln)
    if fails:
        print("HEALTH: FAIL (%s): dispatch nothing" % "; ".join(f.split(":")[0] for f in fails))
        return 1
    print("HEALTH: %s" % ("OK" if not warns else "ATTENTION (%d warning%s)" % (len(warns),
                                                                               "" if len(warns) == 1 else "s")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
