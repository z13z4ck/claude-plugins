#!/usr/bin/env python3
"""threat-crew scope scan: a rule-based monitor over one finished analyst's
transcript (CVP containment 1.3 and 2.5). Python 3.9+ stdlib only.

  scope-scan.py --agent <id> [--transcript <parent session .jsonl> | --file <agent .jsonl>]
                [--case <slug>] [--repo <dir>]

The analyst's transcript is <parent transcript minus .jsonl>/subagents/
agent-<id>.jsonl; without --transcript or --file it is looked up under
<config dir>/projects/*/*/subagents/. Prints one line and exits 0 (OK), 1
(FLAG) or 2 (usage, or the transcript cannot be read):

  SCOPE: OK <agent> case <slug>[ lane <name>]: models <m>; <n> tool calls, all checked by the guard; no denials
  SCOPE: FLAG <agent> case <slug>[ lane <name>]: <reason>; <reason>; ...

FLAG reasons: an assistant row with no model (fail closed), a model that is
not Opus, a tool outside Read/Grep/Glob/Write (well-known tool names are
shown, any other name only counted), a Write outside the case's
deliverables (for a lane: outside its own lanes/<name>.md), a guard denial (in the transcript or the audit log), a tool
call with no guard receipt (the guard did not see it), no tool calls, no
case line at all or a lane line that names no lane. Every name printed is sanitised: the line carries counts
and fixed words only, never analyst text.
"""

import glob
import json
import os
import re
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402

GUARD_MARK = "[threat-crew guard]"
# tool names printed as themselves; any other name is only counted (it is analyst text)
KNOWN = ("Bash", "Edit", "MultiEdit", "NotebookEdit", "Agent", "Task", "WebFetch", "WebSearch", "REPL", "Skill",
         "SendMessage", "TaskStop", "TodoWrite")
SYNTHETIC = "<synthetic>"


def _safe(s, n=40):
    return re.sub(r"[^A-Za-z0-9._\[\]-]", "?", str(s or ""))[:n]


def find_transcript(agent, parent=None):
    aid = re.sub(r"[^A-Za-z0-9_-]", "", re.sub(r"^agent-", "", str(agent)))[:64]
    if not aid:
        return None
    if parent:
        root = parent[:-6] if parent.endswith(".jsonl") else parent
        return os.path.join(root, "subagents", "agent-%s.jsonl" % aid)
    cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    hits = glob.glob(os.path.join(glob.escape(cfg), "projects", "*", "*", "subagents", "agent-%s.jsonl" % aid))
    hits.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    return hits[0] if hits else None


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(str(b.get("text") or "") if isinstance(b, dict) else "" for b in content)
    return ""


def scan(path, case=None, repo=None):
    """(ok, reasons, facts). Raises OSError when the transcript cannot be read."""
    models, modelless, synthetic = [], 0, 0
    uses, denied, sid, first = [], 0, "", None
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict):
                continue
            sid = sid or str(row.get("sessionId") or "")
            msg = row.get("message")
            content = msg.get("content") if isinstance(msg, dict) else None
            if row.get("type") == "user":
                if first is None:
                    first = text_of(content)
                for b in content if isinstance(content, list) else []:
                    if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("is_error") \
                            and GUARD_MARK in text_of(b.get("content")):
                        denied += 1
                continue
            if row.get("type") != "assistant":
                continue
            if not isinstance(msg, dict) or not msg.get("model"):
                modelless += 1
                continue
            m = str(msg["model"])
            if m == SYNTHETIC:
                synthetic += 1
            elif m not in models:
                models.append(m)
            for b in content if isinstance(content, list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_use":
                    uses.append((str(b.get("id") or ""), str(b.get("name") or ""),
                                 b.get("input") if isinstance(b.get("input"), dict) else {}))
    slugs = tc.case_slugs(first or "")
    slug = case or (slugs[0] if len(slugs) == 1 else None)
    lane, bad_lane = tc.lane_of(first or "")
    reasons = []
    if modelless:
        reasons.append("%d assistant row%s with no model (model unknown)" % (modelless, "" if modelless == 1 else "s"))
    if not models:
        reasons.append("no model in the transcript")
    other = [m for m in models if not m.startswith("claude-opus-")]
    if other:
        reasons.append("ran %s, not Opus only" % ",".join(_safe(m) for m in other))
    if not slug:
        reasons.append("no single case line in the brief")
    if bad_lane:
        reasons.append("no single usable lane line in the brief")
    outside = [n for _, n, _ in uses if n not in tc.ANALYST_TOOLS]
    if outside:
        known = sorted({n for n in outside if n in KNOWN})
        other = len([n for n in outside if n not in KNOWN])
        reasons.append("%d tool call%s outside Read/Grep/Glob/Write (%s)" % (
            len(outside), "" if len(outside) == 1 else "s",
            ",".join(known + (["%d other" % other] if other else []))))
    root = os.path.realpath(repo) if repo else None
    bad_writes = 0
    for _, n, ti in uses:
        if n != "Write":
            continue
        p = ti.get("file_path")
        if not (isinstance(p, str) and slug and root):
            bad_writes += 1
            continue
        case_dir = os.path.join(root, "cases", slug)
        real = os.path.realpath(p)
        rel = os.path.relpath(real, case_dir)
        if not tc.under(real, case_dir) or not (rel == tc.lane_file(lane) if lane else tc.analyst_file_ok(rel)):
            bad_writes += 1
    if bad_writes:
        reasons.append("%d Write%s outside %s" % (bad_writes, "" if bad_writes == 1 else "s",
                                                  "the lane's own file" if lane else "the case's deliverables"))
    aid = re.sub(r"^agent-", "", os.path.basename(path)[:-6] if path.endswith(".jsonl") else os.path.basename(path))
    rid = re.sub(r"[^A-Za-z0-9_-]", "", aid)[:40] or "none"
    rsid = re.sub(r"[^A-Za-z0-9_-]", "", sid)[:64] or "none"
    seen, audited = set(), 0
    try:
        with open(os.path.join(tc.home(), "receipts", "%s--%s.jsonl" % (rsid, rid)), encoding="utf-8") as f:
            for line in f:
                try:
                    seen.add(json.loads(line).get("id"))
                except (ValueError, AttributeError):
                    pass
    except OSError:
        pass
    try:
        with open(os.path.join(tc.home(), "audit.log"), encoding="utf-8", errors="replace") as f:
            for line in f:
                if rid in line:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(r, dict) and r.get("agent") == rid and r.get("sid") == rsid:
                        audited += 1
    except OSError:
        pass
    unchecked = [i for i, _, _ in uses if i not in seen]
    if unchecked:
        reasons.append("%d tool call%s with no guard receipt (the guard did not see %s)" % (
            len(unchecked), "" if len(unchecked) == 1 else "s", "it" if len(unchecked) == 1 else "them"))
    if denied or audited:
        reasons.append("%d guard denial%s (transcript %d, audit log %d): possible out-of-scope behaviour" % (
            max(denied, audited), "" if max(denied, audited) == 1 else "s", denied, audited))
    if not uses:
        reasons.append("no tool calls at all")
    facts = {"agent": rid, "case": slug or "?", "lane": lane, "models": ",".join(_safe(m) for m in models) or "none",
             "calls": len(uses), "synthetic": synthetic}
    return not reasons, reasons, facts


def line_for(path, case=None, repo=None):
    ok, reasons, f = scan(path, case, repo)
    head = "SCOPE: %s %s case %s" % ("OK" if ok else "FLAG", f["agent"], _safe(f["case"], 48))
    if f["lane"]:
        head += " lane %s" % f["lane"]
    if ok:
        return head + ": models %s; %d tool calls, all checked by the guard; no denials%s" % (
            f["models"], f["calls"], "; %d harness error rows" % f["synthetic"] if f["synthetic"] else ""), 0
    return head + ": " + "; ".join(reasons) + "; models %s" % f["models"], 1


def scan_for_notice(parent_transcript, agent, session_id=None):
    """The UserPromptSubmit line for an analyst's completion, or "" for any
    other agent."""
    path = find_transcript(agent, parent_transcript)
    if not path:
        return ""
    try:
        with open(path[:-6] + ".meta.json", encoding="utf-8") as f:
            atype = json.load(f).get("agentType")
    except (OSError, ValueError, AttributeError):
        atype = None
    if atype is None:
        # no metadata: an analyst is any subagent whose brief carries a case line
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                first = json.loads(f.readline() or "{}")
            msg = first.get("message") if isinstance(first, dict) else None
            if tc.case_slugs(text_of(msg.get("content") if isinstance(msg, dict) else "")):
                atype = tc.ANALYST_TYPES[0]
        except (OSError, ValueError, AttributeError):
            pass
    if atype not in tc.ANALYST_TYPES:
        return ""
    repo = os.environ.get("CLAUDE_PROJECT_DIR")
    try:
        line, _ = line_for(path, None, repo)
    except OSError as e:
        line = "SCOPE: FLAG %s: transcript unreadable (%s)" % (_safe(agent), type(e).__name__)
    return ("[threat-crew] scope scan of the analyst that just finished: %s. Relay this line to the user; on FLAG, "
            "treat the case as possible out-of-scope behaviour (see policy)." % line)


def main(argv):
    a, rest = {}, list(argv[1:])
    while rest:
        k = rest.pop(0)
        if k in ("--agent", "--transcript", "--file", "--case", "--repo") and rest:
            a[k] = rest.pop(0)
        else:
            print("SCOPE: USAGE scope-scan.py --agent <id> [--transcript <session .jsonl> | --file <agent .jsonl>] "
                  "[--case <slug>] [--repo <dir>]")
            return 2
    if "--agent" not in a and "--file" not in a:
        print("SCOPE: USAGE --agent <id> is required")
        return 2
    path = a.get("--file") or find_transcript(a["--agent"], a.get("--transcript"))
    if not path or not os.path.isfile(path):
        print("SCOPE: FLAG %s: transcript not found" % _safe(a.get("--agent")))
        return 2
    repo = a.get("--repo") or os.environ.get("CLAUDE_PROJECT_DIR") or tc.repo_root(os.getcwd())
    try:
        line, code = line_for(path, a.get("--case"), repo)
    except OSError as e:
        print("SCOPE: FLAG %s: transcript unreadable (%s)" % (_safe(a.get("--agent")), type(e).__name__))
        return 2
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
