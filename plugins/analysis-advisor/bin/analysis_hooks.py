#!/usr/bin/env python3
"""analysis-advisor hooks: fail-closed cross-check tracking for analytical products.

  session-start  SessionStart: inject the cross-check policy.
  post-tool      PostToolUse:
                   Edit|Write|MultiEdit  record a write under the product directory;
                   Agent|Task            relay the reviewer's model verdict (recorded
                                         at SubagentStop) to the main session.
  subagent-stop  SubagentStop for analysis-advisor:reviewer: read the reviewer's
                 own transcript; a confirmed cross-check needs every model seen
                 to be a Mythos model. Anything else is NOT CROSS-CHECKED.
  stop           Stop: hold the turn once when a product file was written after
                 the last confirmed cross-check.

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


def product_dir(cwd):
    d = _msys_to_win(os.environ.get("ANALYSIS_ADVISOR_PRODUCT_DIR")) or "products"
    return os.path.normpath(os.path.join(cwd or os.getcwd(), os.path.expanduser(d)))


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
# Copied from feature-crew/bin/model-check.py (worker_run), models only.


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


def _text(content):
    if isinstance(content, list):
        return " ".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return str(content or "")


def reviewer_run(path):
    """(models, first prompt): the models the reviewer's assistant rows ran on,
    first-seen order (skipping "<synthetic>"), and the text of its first user
    row; raises OSError when the transcript cannot be read."""
    models, prompt = [], None
    for row in _iter_rows(path, ['"assistant"', '"user"']):
        if row.get("type") == "user" and prompt is None:
            msg = row.get("message")
            prompt = _text(msg.get("content") if isinstance(msg, dict) else "")
            continue
        if row.get("type") != "assistant":
            continue
        msg = row.get("message")
        if not isinstance(msg, dict):
            continue
        model = str(msg.get("model") or "")
        if model and model != SYNTHETIC and model not in models:
            models.append(model)
    return models, prompt or ""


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


def verdict(inp):
    """(confirmed, line, models, health). Fail-closed: only an all-Mythos transcript confirms."""
    path = reviewer_transcript(inp)
    if not path:
        return False, "[analysis-advisor] NOT CROSS-CHECKED: reviewer transcript path unknown.", [], False
    try:
        models, prompt = reviewer_run(path)
    except OSError as e:
        return False, "[analysis-advisor] NOT CROSS-CHECKED: reviewer transcript unreadable (%s)." % (
            type(e).__name__), [], False
    health = bool(re.match(r"\s*health check\b", prompt, re.I))
    if not models:
        return False, "[analysis-advisor] NOT CROSS-CHECKED: no model in the reviewer transcript.", [], health
    if all("mythos" in m.lower() for m in models):
        return True, "[analysis-advisor] reviewer ran %s: cross-check confirmed." % ", ".join(models), models, health
    if len(models) > 1:
        why = "reviewer ran mixed models %s, not Mythos only" % ", ".join(models)
    else:
        why = "reviewer ran %s, not Mythos" % models[0]
    return False, "[analysis-advisor] NOT CROSS-CHECKED: %s." % why, models, health


# --- hooks ------------------------------------------------------------------


def policy_text():
    return " ".join([
        "[analysis-advisor] Cross-check policy for this session.",
        "Analytical products are files written under %s (ANALYSIS_ADVISOR_PRODUCT_DIR, default `products`)."
        % os.environ.get("ANALYSIS_ADVISOR_PRODUCT_DIR", "products"),
        "Before calling a product final, cross-check it with /analysis-advisor:cross-check, which dispatches",
        "the analysis-advisor:reviewer agent. Never pass a model parameter to that agent: its model is pinned",
        "in its frontmatter, and a passed model overrides the pin.",
        "A cross-check counts only when an `[analysis-advisor] reviewer ran <model>: cross-check confirmed.`",
        "line arrives; any other outcome, or no line at all, means the product is NOT CROSS-CHECKED and you",
        "say so to the user. There is no fallback model.",
        "A cross-check is not independent sourcing; human sign-off is still required.",
        "Reminder (not enforced by any hook): keep sensitive, classified or contract-restricted material out",
        "of this workspace; everything read here is sent to the API and kept in local transcripts.",
    ])


def session_start(inp):
    reap_state()
    context("SessionStart", policy_text())
    log("policy-injected", inp.get("session_id", ""), source=inp.get("source") or "startup")


def _in_dir(path, d):
    return path == d or path.startswith(d.rstrip(os.sep) + os.sep)


def post_tool(inp):
    tool = inp.get("tool_name")
    ti = inp.get("tool_input") if isinstance(inp.get("tool_input"), dict) else {}
    sid = inp.get("session_id", "")
    if tool in DISPATCH_TOOLS:
        if ti.get("subagent_type") == REVIEWER:
            relay(sid, inp.get("tool_response"))
        return
    if tool not in EDIT_TOOLS or not enforce():
        return
    fp = ti.get("file_path")
    if not isinstance(fp, str) or not fp:
        return
    cwd = _msys_to_win(inp.get("cwd") or "") or os.getcwd()
    path = os.path.normpath(os.path.join(cwd, os.path.expanduser(_msys_to_win(fp))))
    if not _in_dir(path, product_dir(cwd)):
        return
    state = load_state(sid)
    state["last_product_write"] = time.time()
    state["last_product_file"] = path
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
    unrelayed = [k for k, v in reviews.items() if isinstance(v, dict) and not v.get("relayed")]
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
        ok, line, models, health = verdict(inp)
    except Exception as e:  # fail closed
        ok, line, models, health = False, "[analysis-advisor] NOT CROSS-CHECKED: model check failed (%s)." % (
            type(e).__name__), [], False
    state = load_state(sid)
    reviews = state.get("reviews") if isinstance(state.get("reviews"), dict) else {}
    reviews[aid] = {"ok": ok, "line": line, "ts": time.time()}
    state["reviews"] = dict(list(reviews.items())[-50:])
    if ok and not health:  # a health check proves the model, not a review of any product
        state["last_confirmed"] = time.time()
    save_state(sid, state)
    # systemMessage only: additionalContext or a block here would keep the reviewer running.
    emit({"systemMessage": line})
    log("review-confirmed" if ok else "review-not-confirmed", sid, agent=aid, models=",".join(models) or "-")


def stop(inp):
    if not enforce() or inp.get("stop_hook_active"):
        return
    sid = inp.get("session_id", "")
    state = load_state(sid)
    wrote = state.get("last_product_write")
    if not isinstance(wrote, (int, float)):
        return
    confirmed = state.get("last_confirmed")
    if isinstance(confirmed, (int, float)) and confirmed >= wrote:
        return
    if state.get("stop_held_for") == wrote:
        return  # held once for this write already
    state["stop_held_for"] = wrote
    save_state(sid, state)
    emit({
        "decision": "block",
        "reason": (
            "[analysis-advisor] A product file (%s) was written after the last confirmed cross-check. Before "
            "finishing, run /analysis-advisor:cross-check on it, or tell the user plainly that the product is "
            "NOT CROSS-CHECKED. This hold fires once." % state.get("last_product_file", "?")
        ),
    })
    log("stop-hold", sid)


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
