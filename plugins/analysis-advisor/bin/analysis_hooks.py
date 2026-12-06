#!/usr/bin/env python3
"""analysis-advisor hooks: fail-closed cross-check tracking for analytical products.

  session-start  SessionStart: inject the cross-check policy.
  post-tool      PostToolUse:
                   Edit|Write|MultiEdit  record each product file's last write time
                                         (always, even with ENFORCE=off);
                   Agent|Task            relay the reviewer's model verdict (recorded
                                         at SubagentStop) to the main session.
  subagent-stop  SubagentStop for analysis-advisor:reviewer: read the reviewer's
                 own transcript. The model checks need every model seen to be a
                 Mythos model, a clean finish and a start time; then each existing
                 product file the reviewer Read, and that was not written after
                 the review started, is confirmed. Anything else is NOT
                 CROSS-CHECKED.
  stop           Stop: hold the turn while any written product file is
                 unconfirmed, naming those files; once per new write or
                 confirmation (off with ENFORCE=off).

Why the verdict is relayed at PostToolUse: SubagentStop additionalContext (and
decision "block") goes to the subagent and keeps it running; the documented
route to the parent after a foreground subagent returns is PostToolUse on the
Agent tool. SubagentStop records the verdict in state and shows it to the user
as a systemMessage; post-tool hands it to the model.

Fail-closed: the model check never records a confirmation on doubt, and a
missing verdict at post-tool reads as NOT CROSS-CHECKED. Every other hook fails
open (any error is logged and the hook prints nothing). Python 3 standard
library only.
"""

import calendar
import json
import os
import re
import sys
import time

REVIEWER = "analysis-advisor:reviewer"
DISPATCH_TOOLS = ("Agent", "Task")
EDIT_TOOLS = ("Edit", "Write", "MultiEdit")
SYNTHETIC = "<synthetic>"
STATE_MAX_AGE = 14 * 86400
_RE_AGENT_ID_TEXT = re.compile(r"agentId:\s*([A-Za-z0-9_-]+)")


# --- configuration ----------------------------------------------------------


def _msys_to_win(p, nt=None):
    """Git Bash hands native Windows Python MSYS paths (/c/Users/x): map them
    to C:/Users/x on Windows. Anything else is returned unchanged."""
    if not p or not (os.name == "nt" if nt is None else nt):
        return p
    m = re.match(r"^/([A-Za-z])(/|$)", p)
    if m:
        return m.group(1).upper() + ":/" + p[m.end():]
    return p


def _config_dir():
    return _msys_to_win(os.environ.get("CLAUDE_CONFIG_DIR")) or os.path.expanduser("~/.claude")


def enforce():
    v = (os.environ.get("ANALYSIS_ADVISOR_ENFORCE") or "on").strip().lower()
    return v not in ("0", "false", "no", "off")


def home():
    return _msys_to_win(os.environ.get("ANALYSIS_ADVISOR_HOME")) or os.path.join(_config_dir(), "analysis-advisor")


def _resolve(path, base):
    base = _msys_to_win(base or "") or os.getcwd()
    return os.path.realpath(os.path.join(base, os.path.expanduser(_msys_to_win(path))))


def product_dirs(cwd):
    """The product directory, realpath'd; a relative setting is taken from both
    the project root (CLAUDE_PROJECT_DIR) and the session cwd, which differ in
    a subdirectory or a worktree."""
    d = os.environ.get("ANALYSIS_ADVISOR_PRODUCT_DIR") or "products"
    bases = [b for b in (os.environ.get("CLAUDE_PROJECT_DIR"), cwd) if b] or [None]
    return list(dict.fromkeys(_resolve(d, b) for b in bases))


def show(paths, cwd):
    """Paths for a message: relative to the realpath'd session cwd when under
    it (the session's own names, not /private/var/... aliases), else absolute."""
    try:
        base = _resolve(".", cwd)
    except (OSError, TypeError, ValueError, AttributeError):  # a bad cwd must not swallow a hold
        return ", ".join(paths)
    return ", ".join(os.path.relpath(p, base) if p.startswith(base.rstrip(os.sep) + os.sep) else p
                     for p in paths)


def in_products(path, cwd):
    """True for a path strictly under a product directory."""
    return any(path.startswith(d.rstrip(os.sep) + os.sep) for d in product_dirs(cwd))


# --- state + log ------------------------------------------------------------


def _ensure_home():
    try:
        os.makedirs(os.path.join(home(), "state"), exist_ok=True)
    except OSError:
        pass


def log(event, sid="", **kv):
    _ensure_home()
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    detail = " ".join("%s=%s" % (k, str(v).replace("\n", " ")) for k, v in kv.items())
    try:
        with open(os.path.join(home(), "events.log"), "a") as f:
            f.write("%s sid=%s event=%s %s\n" % (ts, (sid or "-")[:8], event, detail))
    except OSError:
        pass


def _state_path(sid):
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", sid or "unknown")
    return os.path.join(home(), "state", safe + ".json")


def load_state(sid):
    try:
        with open(_state_path(sid)) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(sid, state):
    _ensure_home()
    path = _state_path(sid)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    try:
        with open(tmp, "w") as f:
            json.dump(state, f)
        os.replace(tmp, path)
    except OSError:
        pass


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _dict(state, key):
    """state[key] as a dict, created (or replaced, if corrupt) in place."""
    if not isinstance(state.get(key), dict):
        state[key] = {}
    return state[key]


def unconfirmed(state):
    """Product files written since their last confirmed cross-check started.
    state: products = {path: last write epoch}, confirmed = {path: start epoch
    of the newest confirmed review that read it}."""
    products, confirmed = _dict(state, "products"), _dict(state, "confirmed")
    return [p for p, w in products.items()
            if _num(w) and not (_num(confirmed.get(p)) and confirmed[p] >= w)]


def reap_state():
    import glob
    now = time.time()
    for p in glob.glob(os.path.join(home(), "state", "*.json")):
        try:
            if now - os.path.getmtime(p) > STATE_MAX_AGE:
                os.remove(p)
        except OSError:
            pass


# --- output -----------------------------------------------------------------


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def context(event, text):
    emit({"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}})


# --- the reviewer's transcript ------------------------------------------------
# Row reading and the model scan follow feature-crew/bin/model-check.py
# (worker_run), made fail-closed.


def _bare_id(agent_id):
    a = str(agent_id or "")
    return a[6:] if a.startswith("agent-") else a


def _iter_rows(path, needles):
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if needles and not any(n in line for n in needles):
                continue
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict):
                yield row


_RE_TS = re.compile(r"^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d+))?Z$")


def parse_ts(value):
    """ISO-8601 UTC transcript timestamp -> epoch seconds, or None."""
    m = _RE_TS.match(value) if isinstance(value, str) else None
    if not m:
        return None
    try:
        t = calendar.timegm(tuple(int(x) for x in m.groups()[:6]) + (0, 0, 0))
    except (ValueError, OverflowError):
        return None
    return float(t) + (float("0." + m.group(7)) if m.group(7) else 0.0)


class Run:
    """What the reviewer transcript shows; raises OSError when it cannot be read.
    models: non-synthetic models, first-seen order; modelless: an assistant row
    had no model; last_model: the last assistant row's model (synthetic
    included); start: epoch of the first row; reads: Read file paths."""

    def __init__(self, path):
        self.models, self.modelless, self.last_model, self.start, self.reads = [], False, "", None, []
        first = True
        for row in _iter_rows(path, None):
            if first:
                self.start = parse_ts(row.get("timestamp"))
                first = False
            msg = row.get("message")
            if row.get("type") != "assistant" or not isinstance(msg, dict):
                continue
            model = str(msg.get("model") or "")
            self.last_model = model
            if not model:
                self.modelless = True
            elif model != SYNTHETIC and model not in self.models:
                self.models.append(model)
            for b in msg.get("content") if isinstance(msg.get("content"), list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "Read":
                    fp = (b.get("input") or {}).get("file_path")
                    if isinstance(fp, str):
                        self.reads.append(fp)


def reviewer_transcript(inp):
    p = inp.get("agent_transcript_path")
    if p:
        return _msys_to_win(p)
    tp = _msys_to_win(inp.get("transcript_path") or "")
    if not tp:
        return None
    if "/subagents/" in tp.replace("\\", "/"):
        return tp  # older builds passed the subagent's own transcript here
    root = tp[:-6] if tp.endswith(".jsonl") else tp
    return os.path.join(root, "subagents", "agent-%s.jsonl" % _bare_id(inp.get("agent_id")))


NOT = "[analysis-advisor] NOT CROSS-CHECKED: %s."


def verdict(inp):
    """(start, result, models). When the model checks pass and the reviewer read
    product files: start is the review's start epoch and result the list of
    product files it read (realpath'd). Otherwise start is None and result the
    NOT CROSS-CHECKED line. Fail-closed: every doubt is NOT CROSS-CHECKED."""
    path = reviewer_transcript(inp)
    if not path:
        return None, NOT % "reviewer transcript path unknown", []
    try:
        run = Run(path)
    except OSError as e:
        return None, NOT % ("reviewer transcript unreadable (%s)" % type(e).__name__), []
    models = run.models
    if not models:
        return None, NOT % "no model in the reviewer transcript", []
    if run.modelless:
        return None, NOT % "an assistant row has no model, so the model is unknown", models
    if not all("mythos" in m.lower() for m in models):
        if len(models) > 1:
            return None, NOT % ("reviewer ran mixed models %s, not Mythos only" % ", ".join(models)), models
        return None, NOT % ("reviewer ran %s, not Mythos" % models[0]), models
    if run.last_model == SYNTHETIC:
        return None, NOT % "the reviewer run ended on an error before it finished", models
    if run.start is None:
        return None, NOT % "no start time in the reviewer transcript", models
    cwd = inp.get("cwd")
    read = list(dict.fromkeys(p for p in (_resolve(fp, cwd) for fp in run.reads)
                              if in_products(p, cwd) and os.path.isfile(p)))
    if not read:
        return None, ("[analysis-advisor] reviewer ran %s: model confirmed, but it read no product file: "
                      "NOT CROSS-CHECKED." % ", ".join(models)), models
    return run.start, read, models


# --- hooks ------------------------------------------------------------------


def policy_text():
    return " ".join([
        "[analysis-advisor] Cross-check policy for this session.",
        "Analytical products are files written under %s (ANALYSIS_ADVISOR_PRODUCT_DIR, default `products`)."
        % os.environ.get("ANALYSIS_ADVISOR_PRODUCT_DIR", "products"),
        "Before calling a product final, cross-check it with /analysis-advisor:cross-check, which dispatches",
        "the analysis-advisor:reviewer agent. Never pass a model parameter to that agent: its model is pinned",
        "in its frontmatter, and a passed model overrides the pin.",
        "A cross-check counts only for the files named in an `[analysis-advisor] reviewer ran <model>:",
        "cross-check confirmed for <files>.` line; any other outcome, any file that line lists as NOT",
        "CROSS-CHECKED, or no line at all, means that product is NOT CROSS-CHECKED and you say so to the user.",
        "There is no fallback model.",
        "A cross-check is not independent sourcing; human sign-off is still required.",
        "Reminder (not enforced by any hook): keep sensitive, classified or contract-restricted material out",
        "of this workspace; everything read here is sent to the API and kept in local transcripts.",
    ])


def session_start(inp):
    reap_state()
    context("SessionStart", policy_text())
    log("policy-injected", inp.get("session_id", ""), source=inp.get("source") or "startup")


def post_tool(inp):
    tool = inp.get("tool_name")
    ti = inp.get("tool_input") if isinstance(inp.get("tool_input"), dict) else {}
    sid = inp.get("session_id", "")
    if tool in DISPATCH_TOOLS:
        if ti.get("subagent_type") == REVIEWER:
            relay(sid, inp.get("tool_response"))
        return
    if tool not in EDIT_TOOLS:
        return
    # Tracked even with ENFORCE=off: the reviewer's verdict depends on it.
    fp = ti.get("file_path")
    if not isinstance(fp, str) or not fp:
        return
    path = _resolve(fp, inp.get("cwd"))
    if not in_products(path, inp.get("cwd")):
        return
    state = load_state(sid)
    products = _dict(state, "products")
    products[path] = time.time()
    save_state(sid, state)
    log("product-write", sid, file=path)


def _response_agent_id(resp):
    if isinstance(resp, dict):
        if resp.get("agentId"):
            return _bare_id(resp["agentId"])
        resp = resp.get("content", "")
    if isinstance(resp, list):
        resp = " ".join(str(x.get("text", "")) if isinstance(x, dict) else str(x) for x in resp)
    m = _RE_AGENT_ID_TEXT.search(str(resp or ""))
    return _bare_id(m.group(1)) if m else None


def relay(sid, resp):
    """Hand the main session the verdict SubagentStop recorded for this reviewer.
    No matching verdict reads as NOT CROSS-CHECKED."""
    state = load_state(sid)
    reviews = state.get("reviews") if isinstance(state.get("reviews"), dict) else {}
    aid = _response_agent_id(resp)
    # Without an agent id, only a single fresh unrelayed verdict is trusted.
    unrelayed = [k for k, v in reviews.items() if isinstance(v, dict) and not v.get("relayed")
                 and time.time() - float(v.get("ts") or 0) < 120]
    if aid:
        key = aid if aid in reviews else None
    else:
        key = unrelayed[0] if len(unrelayed) == 1 else None  # no id: only an unambiguous match
    if key is None:
        line = ("[analysis-advisor] NOT CROSS-CHECKED: no model verdict was recorded for this reviewer run "
                "(SubagentStop did not report it, or it could not be matched).")
    else:
        reviews[key]["relayed"] = True
        state["reviews"] = reviews
        save_state(sid, state)
        line = reviews[key].get("line") or "[analysis-advisor] NOT CROSS-CHECKED: empty verdict."
    context("PostToolUse", line)
    log("relay", sid, agent=aid or "-", matched=key or "-")


def subagent_stop(inp):
    if inp.get("agent_type") != REVIEWER:
        return
    sid = inp.get("session_id", "")
    aid = _bare_id(inp.get("agent_id")) or "unknown"
    try:
        start, result, models = verdict(inp)
    except Exception as e:  # fail closed
        start, result, models = None, NOT % ("model check failed (%s)" % type(e).__name__), []
    state = load_state(sid)
    products, confirmed = _dict(state, "products"), _dict(state, "confirmed")
    ok = start is not None
    if ok:
        # A file counts only if it was not written after the review started:
        # such a write was not reviewed.
        done = [p for p in result if not _num(products.get(p)) or products[p] <= start]
        for p in done:
            if not (_num(confirmed.get(p)) and confirmed[p] >= start):
                confirmed[p] = start
        if done:
            cwd = inp.get("cwd")
            line = "[analysis-advisor] reviewer ran %s: cross-check confirmed for %s." % (
                ", ".join(models), show(done, cwd))
            late = [p for p in result if p not in done]
            if late:
                line += " Written after the review started, so NOT CROSS-CHECKED: %s." % show(late, cwd)
            left = [p for p in unconfirmed(state) if p not in late]
            if left:
                line += " Still NOT CROSS-CHECKED: %s." % show(left, cwd)
        else:
            ok = False
            line = ("[analysis-advisor] reviewer ran %s: model confirmed, but the product files it read were "
                    "written after the review started: NOT CROSS-CHECKED." % ", ".join(models))
    else:
        line = result
    reviews = _dict(state, "reviews")
    reviews[aid] = {"ok": ok, "line": line, "ts": time.time()}
    state["reviews"] = dict(list(reviews.items())[-50:])
    save_state(sid, state)
    # systemMessage only: additionalContext or a block here would keep the reviewer running.
    emit({"systemMessage": line})
    log("review-confirmed" if ok else "review-not-confirmed", sid, agent=aid, models=",".join(models) or "-")


def stop(inp):
    if not enforce() or inp.get("stop_hook_active"):
        return
    sid = inp.get("session_id", "")
    state = load_state(sid)
    left = unconfirmed(state)
    if not left:
        return
    products = _dict(state, "products")
    newest = max(products[p] for p in left)
    if state.get("stop_held_for") == newest:
        return  # held once for these writes already
    state["stop_held_for"] = newest
    save_state(sid, state)
    emit({
        "decision": "block",
        "reason": (
            "[analysis-advisor] These product files have no confirmed cross-check since they were last "
            "written: %s. Before finishing, run /analysis-advisor:cross-check on them, or tell the user plainly "
            "that they are NOT CROSS-CHECKED. This hold does not repeat until a product file is written or "
            "confirmed again." % show(left, inp.get("cwd"))
        ),
    })
    log("stop-hold", sid, files=len(left))


HOOKS = {
    "session-start": session_start,
    "post-tool": post_tool,
    "subagent-stop": subagent_stop,
    "stop": stop,
}


def read_input():
    try:
        if sys.stdin.isatty():
            return {}
        raw = sys.stdin.read()
    except (OSError, ValueError):
        return {}
    try:
        d = json.loads(raw) if raw.strip() else {}
    except ValueError:
        return {}
    return d if isinstance(d, dict) else {}


def main(argv):
    if len(argv) < 2 or argv[1] not in HOOKS:
        sys.stderr.write("usage: analysis_hooks.py <%s>\n" % "|".join(HOOKS))
        return 0
    inp = read_input()
    try:
        HOOKS[argv[1]](inp)
    except Exception as e:  # fail open; subagent_stop and relay fail closed on their own
        log("hook-error", inp.get("session_id", ""), hook=argv[1], error="%s: %s" % (type(e).__name__, e))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
