#!/usr/bin/env python3
"""threat-crew init: set up a PRIVATE case repo (run by the user, through
/threat-crew:init). Python 3.9+ stdlib only.

  init.py [--repo <dir>] [--use internal|external] [--approval <offering id>] [--dry-run]

Writes, then prints the diff of each file for the user to review and commit:
  .claude/settings.json   env THREAT_CREW=on and FEATURE_CREW=off; permissions.deny
                          Edit rules for .claude/settings*.json, .threat-crew/**, the
                          plugin cache (the gate lives there), threat-crew's and
                          security-advisor's state, and Read+Edit rules for the store
  .gitignore              cases/*/dumps/ and cases/*/lanes/ (each added when missing)
  .threat-crew/config     use, external_approval, remotes (the repo's current ones),
                          clean_corpus, the guard's allow lists, max_lanes and a
                          commented [vm] section; kept if present
Existing keys are kept; deny rules are added, never removed.
"""

import difflib
import json
import os
import subprocess
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402

CONFIG = """# threat-crew case repo settings (committed; the case gate reads them).
[threat-crew]
# CVP use: internal = your own organisation's code, products and infrastructure,
# independent bug-bounty research and coordinated disclosure (the default).
# external = work for customers; it needs a separate Cyber Productization approval
# from Anthropic (Verification Portal), recorded here as its offering id, or every
# external case is refused.
use = {use}
external_approval = {approval}
# Every git remote URL of this repo, space-separated. The case gate fails on any
# other remote and, where gh or glab can tell, on a remote that is not private.
remotes = {remotes}
# Optional: a directory of known-clean files; YARA rules must match none of them.
clean_corpus =
# What the guard allows in this repo beyond its defaults. Only you edit this file.
# MCP servers, as named in mcp__<server>__<tool> (default: none).
mcp_allow =
# Subagent types beyond the two analysts and security-advisor:reviewer (default: none).
agent_types =
# How many distinct lane names one case may use, 1 to 8 (not how many run at once).
max_lanes = 4

# Optional: the analysis VM (docs/hyperv-setup.md in the threat-crew plugin).
# [vm]
# backend = ssh
# host = 192.0.2.10
# port = 22
# user = tcbroker
# identity = ~/.ssh/threat-crew-broker
# known_hosts = ~/.ssh/threat-crew-known_hosts
# reset_host =
# reset_port = 22
# reset_user = tcreset
# reset_identity = ~/.ssh/threat-crew-reset
# reset_known_hosts = ~/.ssh/threat-crew-reset-known_hosts
# reset_command = Reset-TcCase
"""


def store_rule():
    s = os.path.realpath(tc.store())
    home = os.path.realpath(os.path.expanduser("~"))
    return ("~" + s[len(home):] if s.startswith(home + "/") else "/" + s) + "/**"


def deny_rules():
    st = store_rule()
    return ["Edit(/.claude/settings*.json)", "Edit(/.threat-crew/**)", "Edit(~/.claude/plugins/**)",
            "Edit(~/.claude/threat-crew/**)", "Edit(~/.claude/security-advisor/**)", "Read(%s)" % st,
            "Edit(%s)" % st]


def read(p):
    try:
        with open(p, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None


def show(rel, old, new):
    if old == new:
        print("%s: unchanged" % rel)
        return
    diff = difflib.unified_diff((old or "").splitlines(True), new.splitlines(True),
                                "a/" + rel if old is not None else "/dev/null", "b/" + rel)
    sys.stdout.write("".join(diff))
    if not new.endswith("\n"):
        print()


def main(argv):
    a, rest = {}, list(argv[1:])
    while rest:
        k = rest.pop(0)
        if k == "--dry-run":
            a[k] = True
        elif k in ("--repo", "--use", "--approval") and rest:
            a[k] = rest.pop(0)
        else:
            sys.stderr.write("usage: init.py [--repo <dir>] [--use internal|external] [--approval <id>] [--dry-run]\n")
            return 2
    repo = tc.repo_root(a.get("--repo") or os.getcwd())
    if not repo:
        sys.stderr.write("init.py: run it in the case repo (a git repository)\n")
        return 2
    use = a.get("--use", "internal")
    if use not in tc.USES:
        sys.stderr.write("init.py: --use must be internal or external\n")
        return 2
    changes = []

    sp = os.path.join(repo, ".claude", "settings.json")
    old = read(sp)
    try:
        data = json.loads(old) if old else {}
    except ValueError:
        sys.stderr.write("init.py: .claude/settings.json is not valid JSON; fix it first\n")
        return 2
    env = data.setdefault("env", {})
    if str(env.get("FEATURE_CREW", "")).lower() not in ("", "off"):
        print("note: FEATURE_CREW was %r here; threat-crew sets it off (the two orchestrators do not share a "
              "session)" % env.get("FEATURE_CREW"))
    env["THREAT_CREW"] = "on"
    env["FEATURE_CREW"] = "off"
    deny = data.setdefault("permissions", {}).setdefault("deny", [])
    for r in deny_rules():
        if r not in deny:
            deny.append(r)
    changes.append((sp, ".claude/settings.json", old, json.dumps(data, indent=2) + "\n"))

    gp = os.path.join(repo, ".gitignore")
    old = read(gp)
    lines = (old or "").splitlines()
    new = old or ""
    for line, why in (("cases/*/dumps/", "extractor, scanner and broker dumps never leave this machine"),
                      ("cases/*/lanes/", "lane files are working notes, not deliverables")):
        if line not in lines:
            new += ("" if not new or new.endswith("\n") else "\n") + "# threat-crew: %s\n%s\n" % (why, line)
    changes.append((gp, ".gitignore", old, new))

    cp = os.path.join(repo, ".threat-crew", "config")
    old = read(cp)
    if old is None:
        r = subprocess.run(["git", "-C", repo, "remote", "-v"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        urls = sorted({ln.split()[1] for ln in r.stdout.decode("utf-8", "replace").splitlines()
                       if len(ln.split()) >= 2})
        changes.append((cp, ".threat-crew/config", None, CONFIG.format(use=use, approval=a.get("--approval", ""),
                                                                      remotes=" ".join(urls))))
    else:
        print(".threat-crew/config: exists, kept")

    for path, rel, old, new in changes:
        show(rel, old, new)
        if not a.get("--dry-run") and old != new:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(new)
    print("\nReview the diff above, then commit it yourself (git add .claude/settings.json .gitignore "
          ".threat-crew/config). Restart Claude Code in this repo so THREAT_CREW=on takes effect. Keep this repo "
          "PRIVATE: case work never goes to a public repository.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
