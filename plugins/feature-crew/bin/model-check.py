#!/usr/bin/env python3
"""feature-crew model check: did a finished worker run on the tier chosen for it?

Hook mode (UserPromptSubmit, JSON on stdin): the model check acts only when
the prompt carries a worker completion, in either form seen in practice:
  - <task-notification> with <task-id> (the agent id) and <tool-use-id>
  - a subagent hand-back, <agent-message from="<agent id or name>">
For each feature-crew worker it finds, it reads the worker's transcript
(<parent transcript minus .jsonl>/subagents/agent-<id>.jsonl), resolves the
requested tier from the agent type of the parent's Agent call (matched by
tool-use id; .meta.json agentType as the fallback), reads the models the
worker's assistant rows ran on (skipping "<synthetic>"), sums usage
deduplicated by message.id, and
  - injects one "[feature-crew] worker ..." line as additionalContext;
  - appends a ledger row to <config dir>/feature-crew/ledger/<session_id>.jsonl.
A completion that is only a `WAITING-ADVISOR <id>` line (the worker ended its
turn to wait for its advisor's verdict) gets one "... is waiting on its
advisor" line instead, with no check and no ledger row, and is recorded; once
that wait passes 30 minutes with no report from the worker, any prompt gets
one "... likely stalled" line (at most once per 30 minutes), unless the
worker's transcript shows it woke; after 2 hours a warned wait is dropped
(a never-warned one warns once first); see stalls().
A notification whose own <summary> says the worker "is waiting on its own
background work" (it stopped while a command it started still runs) gets one
"... interim report" line instead, with no check and no ledger row: the same
worker notifies again when that work ends, and that one is checked.
On a keep-alive wake (the orchestrator's background "feature-crew keep-alive"
sleep finished) it also injects one "[feature-crew] keep-alive: re-arm",
"... re-arm only if a worker is still working" or "... keep-alive: stop
(<reason>)" line; see keepalive(). With FEATURE_CREW_REFRESH=on, on every
10th genuine user prompt it injects a fixed refresher of core rules; see refresher().

CLI mode, the policy fallback when no [feature-crew] line arrived:
  model-check.py --agent <agent id> [--transcript <parent transcript.jsonl>]
                 [--session <session id>] [--no-ledger]
prints the same line to stdout. Without --transcript it finds the worker's
transcript under <config dir>/projects/*/*/subagents/. With --transcript,
--agent may also be the worker's name.

Fail-open: any error, or input it does not understand, exits 0 with no output
in hook mode. Python 3 standard library only.
"""

import datetime
import glob
import json
import os
import re
import subprocess
import sys
import time

PLUGIN = "feature-crew"
# agent type -> (tier label, model family the tier must run on). The deep
# tier runs on Opus (at effort xhigh): workers never run on Fable, which is
# the advisor only. Each type's -code variant maps here too (tier_of).
TIERS = {
    "feature-builder-sonnet": ("sonnet", "sonnet"),
    "feature-builder": ("opus", "opus"),
    "feature-builder-deep": ("deep", "opus"),
}
SYNTHETIC = "<synthetic>"
USAGE_KEYS = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")


# --- paths --------------------------------------------------------------------


def _msys_to_win(p, nt=None):
    """Git Bash hands native Windows Python MSYS paths (/c/Users/x): map them
    to C:/Users/x on Windows. Anything else is returned unchanged."""
    if not p or not (os.name == "nt" if nt is None else nt):
        return p
    m = re.match(r"^/([A-Za-z])(/|$)", p)
    if m:
        return m.group(1).upper() + ":/" + p[m.end():]
    return p


def config_dir():
    return _msys_to_win(os.environ.get("CLAUDE_CONFIG_DIR")) or os.path.expanduser("~/.claude")


def _bare_id(agent_id):
    a = str(agent_id or "")
    return a[6:] if a.startswith("agent-") else a


def subagent_root(parent_transcript):
    root = parent_transcript[:-6] if parent_transcript.endswith(".jsonl") else parent_transcript
    return os.path.join(root, "subagents")


# --- tiers ----------------------------------------------------------------------


def tier_of(agent_type):
    """(tier label, model family) for a feature-crew worker type, else None.
    Plugin agents arrive plugin-scoped (feature-crew:feature-builder); a
    bare name is accepted too, a name scoped to another plugin is not. A
    -code (Code Mode) variant is its base tier."""
    t = str(agent_type or "")
    if ":" in t:
        scope, _, bare = t.rpartition(":")
        if scope != PLUGIN:
            return None
        t = bare
    return TIERS.get(t[:-5] if t.endswith("-code") else t)


# --- the prompt -------------------------------------------------------------------

_RE_TN_ID = re.compile(r"<task-id>\s*([^<\s]+)\s*</task-id>")
_RE_TN_USE = re.compile(r"<tool-use-id>\s*([^<\s]+)\s*</tool-use-id>")
_RE_AM = re.compile(r"<agent-message\s+from=\"([^\"]+)\"\s*>")
_RE_REPORT = re.compile(r"^\s*`*\s*(DONE|NEEDS-ANSWER)\b", re.M)
_RE_WAITING = re.compile(r"^\s*`*\s*WAITING-ADVISOR\s+([^\s`]+)\s*`*\s*$", re.M)
_RE_TN_RESULT = re.compile(r"<result>(.*?)</result>", re.S)
# The harness's own words, in the fields it writes before <result> (seen on
# 2.1.341 and 2.1.355); the final notification's summary says "finished".
_RE_TN_INTERIM = re.compile(r'<summary>\s*Agent ".*" is waiting on its own background work\s*</summary>')


def _waiting(report):
    """The advisor id of a `WAITING-ADVISOR <id>` line (the worker ended its
    turn to wait for its advisor's verdict), unless the text is a report."""
    if _RE_REPORT.search(report):
        return None
    m = _RE_WAITING.search(report)
    return m.group(1) if m else None


def completions(text):
    """[(kind, agent_ref, tool_use_id, waiting, interim)] for each worker
    completion in a prompt. kind is "notification" (agent_ref is the agent id)
    or "hand-back" (agent_ref is an agent id or name); waiting is the advisor
    id of a WAITING-ADVISOR completion, else None; interim is True for a
    notification that says the worker waits on its own background work. Each
    ref is listed once (an interim one beside its report), a report before any
    waiting completion and that before an interim one, so a report always wins;
    run() has the one exception."""
    out = []
    parts = text.split("<task-notification>")
    before = parts[0]
    for chunk in parts[1:]:
        # Inside a still open <result> or hand-back this is a worker's quote, not
        # the harness's. shortcut: a stray, unclosed one of those tags earlier in the
        # prompt makes a real interim notification look quoted too: it gets no line,
        # and the policy's CLI check then gives the model line.
        quoted = (before.count("<result>") > before.count("</result>")
                  or before.count("<agent-message ") > before.count("</agent-message>"))
        before += chunk
        chunk = chunk.split("</task-notification>")[0]
        interim = bool(_RE_TN_INTERIM.search(chunk.split("<result>")[0]))
        m = _RE_TN_ID.search(chunk)
        if not m or (quoted and interim):
            continue
        u = _RE_TN_USE.search(chunk)
        r = _RE_TN_RESULT.search(chunk)
        waiting = _waiting(r.group(1) if r else chunk)
        out.append(("notification", m.group(1), u.group(1) if u else None, waiting, interim and not waiting))
    starts = list(_RE_AM.finditer(text))
    for i, m in enumerate(starts):
        end = starts[i + 1].start() if i + 1 < len(starts) else len(text)
        body = text[m.end():end].split("</agent-message>")[0]
        # Only a hand-back is a completion; a mid-run SendMessage from a
        # worker is not.
        if not (re.search(r"hand-back", body, re.I) or _RE_REPORT.search(body)):
            continue
        out.append(("hand-back", m.group(1), None, _waiting(body), False))
    out.sort(key=lambda c: (c[4], c[3] is not None))  # stable: reports, waiting, interim
    seen, uniq = set(), []
    for c in out:
        if (c[1], c[4]) not in seen:  # an interim one stays beside a report, for run()
            seen.add((c[1], c[4]))
            uniq.append(c)
    return uniq


# --- the parent transcript ----------------------------------------------------------

_RE_AGENT_ID_TEXT = re.compile(r"agentId:\s*([A-Za-z0-9_-]+)")


def _iter_rows(path, needles):
    """JSON rows of a transcript whose raw line contains any needle (a cheap
    filter so a long session transcript is not parsed line by line)."""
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


def parent_calls(parent_transcript, needles):
    """(uses, results): uses maps an Agent/Task tool_use id to its input;
    results maps a tool_use id to the agent id its result reported."""
    uses, results = {}, {}
    if not parent_transcript or not os.path.isfile(parent_transcript):
        return uses, results
    for row in _iter_rows(parent_transcript, needles):
        msg = row.get("message")
        content = msg.get("content") if isinstance(msg, dict) else None
        if not isinstance(content, list):
            continue
        for b in content:
            if not isinstance(b, dict):
                continue
            if (row.get("type") == "assistant" and b.get("type") == "tool_use"
                    and b.get("name") in ("Agent", "Task") and b.get("id")):
                inp = b.get("input")
                uses[b["id"]] = inp if isinstance(inp, dict) else {}
            elif b.get("type") == "tool_result" and b.get("tool_use_id"):
                tur = row.get("toolUseResult")
                aid = tur.get("agentId") if isinstance(tur, dict) else None
                if not aid:
                    c = b.get("content")
                    if isinstance(c, list):
                        c = " ".join(str(x.get("text", "")) for x in c if isinstance(x, dict))
                    m = _RE_AGENT_ID_TEXT.search(str(c or ""))
                    aid = m.group(1) if m else None
                if aid:
                    results[b["tool_use_id"]] = _bare_id(aid)
    return uses, results


def read_meta(sub_root, agent_id):
    try:
        with open(os.path.join(sub_root, "agent-%s.meta.json" % agent_id), encoding="utf-8") as f:
            meta = json.load(f)
        return meta if isinstance(meta, dict) else {}
    except (OSError, ValueError):
        return {}


def resolve(parent_transcript, ref, tool_use_id):
    """Who finished: {agent_id, agent_type, description, name, transcript},
    or None when the ref names no agent of this session."""
    sub_root = subagent_root(parent_transcript)
    ref = _bare_id(ref)
    uses, results = parent_calls(parent_transcript, [n for n in (ref, tool_use_id) if n])

    def more(use_id):
        if use_id and (use_id not in uses or use_id not in results):
            u2, r2 = parent_calls(parent_transcript, [use_id])
            uses.update(u2)
            results.update(r2)

    if tool_use_id:  # a task-notification: the ref is the agent id
        agent_id = ref
        if tool_use_id not in uses:
            # Not an Agent call in this transcript: find the call by the
            # agent id its launch result reported, before .meta.json.
            tool_use_id = next((k for k, v in results.items() if v == ref), tool_use_id)
    elif ref in results.values() or os.path.isfile(os.path.join(sub_root, "agent-%s.jsonl" % ref)):
        agent_id = ref
        tool_use_id = next((k for k, v in results.items() if v == ref), None)
    else:  # a name: the latest Agent call that gave it
        tool_use_id = next((k for k, inp in reversed(list(uses.items())) if inp.get("name") == ref), None)
        more(tool_use_id)
        agent_id = results.get(tool_use_id) if tool_use_id else None
    if not agent_id:
        return None
    meta = read_meta(sub_root, agent_id)
    tool_use_id = tool_use_id or meta.get("toolUseId")
    more(tool_use_id)
    call = uses.get(tool_use_id) if tool_use_id else None
    if call is None and meta.get("toolUseId") and meta["toolUseId"] != tool_use_id:
        more(meta["toolUseId"])
        call = uses.get(meta["toolUseId"])
    if call is not None:
        agent_type = call.get("subagent_type") or "general-purpose"
    else:
        agent_type = meta.get("agentType")
    call = call or {}
    return {
        "agent_id": agent_id,
        "agent_type": agent_type,
        "description": call.get("description") or meta.get("description") or "",
        "name": call.get("name") or meta.get("name") or "",
        "transcript": os.path.join(sub_root, "agent-%s.jsonl" % agent_id),
    }


# --- the worker transcript ---------------------------------------------------------


def worker_run(path):
    """(models in first-seen order, usage totals, ended_at) from a worker
    transcript; (None, None, None) if it cannot be read."""
    models, usage, ended = [], {}, None
    try:
        rows = list(_iter_rows(path, ['"assistant"']))
    except OSError:
        return None, None, None
    for i, row in enumerate(rows):
        if row.get("type") != "assistant":
            continue
        msg = row.get("message")
        if not isinstance(msg, dict):
            continue
        model = str(msg.get("model") or "")
        if not model or model == SYNTHETIC:
            continue
        if model not in models:
            models.append(model)
        u = msg.get("usage")
        if isinstance(u, dict):
            # Several rows share one message.id, each repeating its usage: keep
            # the last per id, so the total is not overcounted.
            usage[msg.get("id") or row.get("uuid") or "row-%d" % i] = u
        if row.get("timestamp"):
            ended = row["timestamp"]
    totals = {k: 0 for k in USAGE_KEYS}
    for u in usage.values():
        for k in USAGE_KEYS:
            v = u.get(k)
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                totals[k] += int(v)
    totals["messages"] = len(usage)
    return models, totals, ended


# --- the check ---------------------------------------------------------------------------


def check(who):
    """(line, ledger row) for a resolved feature-crew worker."""
    tier, family = tier_of(who["agent_type"])
    # "opus" for the opus tier, "opus (deep tier)" where label and model differ.
    requested = family if family == tier else "%s (%s tier)" % (family, tier)
    label = who["name"] or who["description"] or who["agent_id"]
    models, usage, ended = worker_run(who["transcript"])
    if not models:
        verdict = "unknown"
        reason = "transcript unreadable" if models is None else "no model in its transcript"
        line = ("[feature-crew] worker %s (%s tier): model could not be confirmed (%s). Say so in your "
                "report; no ladder change." % (label, tier, reason))
    elif all(family in m.lower() for m in models):
        verdict = "as-chosen"
        line = "[feature-crew] worker %s ran %s as chosen (%s tier)." % (label, ", ".join(models), tier)
    else:
        verdict = "fell-back"
        other = [m for m in models if family not in m.lower()]
        line = ("[feature-crew] worker %s FELL BACK: requested %s, ran %s. Start every message about it "
                "with WORKER FELL BACK TO %s; if it failed or left a named check unrun, apply "
                "\"Requested model unavailable\"."
                % (label, requested, ", ".join(models), other[0]))
    row = {
        "agent_id": who["agent_id"],
        "agent_type": who["agent_type"],
        "description": who["description"],
        "requested": tier,
        "actual": models or [],
        "verdict": verdict,
        "usage": usage or {},
        "ended_at": ended or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
    }
    return line, row, bool(ended)


def append_ledger(session_id, row, dedupe):
    """Append the row; with dedupe, skip it when a row for the same agent and
    ended_at exists (the hook and the CLI fallback may both run)."""
    if not session_id:
        return
    d = os.path.join(config_dir(), "feature-crew", "ledger")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "%s.jsonl" % re.sub(r"[^A-Za-z0-9_.-]", "_", session_id))
    if dedupe and os.path.isfile(path):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    old = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(old, dict) and old.get("agent_id") == row["agent_id"]
                        and old.get("ended_at") == row["ended_at"]):
                    return
    with open(path, "a", encoding="utf-8") as f:
        f.write(json.dumps(row, sort_keys=True) + "\n")


WAITING_LINE = ("[feature-crew] worker %s is waiting on its advisor (WAITING-ADVISOR %s): not a worker event "
                "and not a No report. No resume, ladder, model check or roster table, and it arms no keep-alive "
                "itself; obey a keep-alive line in the same prompt. Leave its roster item unchanged; reply in "
                "one line at most, or not at all.")


# --- advisor waits ----------------------------------------------------------------------
# A wait is recorded in one file per worker (parallel hooks never write the
# same file). Two sources, deduped by worker: a WAITING-ADVISOR completion
# in the prompt, and a scan of this session's worker transcripts for a final
# WAITING-ADVISOR row (on Claude Code 2.1.341 the waiting stop sends the main
# session no notification at all). The worker's next report clears it.
# Files outlive compaction, so the stall line still comes.
STALL_SECONDS = 30 * 60  # fable-advisor also drops a pending consultation after 30 minutes
STALL_DROP_SECONDS = 4 * STALL_SECONDS  # then a stopped or orphaned worker's record stops repeating
ACTIVE_SLACK_SECONDS = 60  # transcript writes this long after the wait began mean the worker woke
WAIT_TAIL_BYTES = 64 * 1024  # a waiting worker's transcript ends in its short WAITING row
SCAN_MAX_FILES = 40  # newest subagent transcripts looked at per prompt
STALL_LINE = ("[feature-crew] worker %s has waited %d min for advisor verdict %s: likely stalled. Offer the "
              "user: resume it with SendMessage telling it the verdict did not arrive (it reports advisor: "
              "not consulted), or stop it. Ignore this line unless the roster shows that worker still working.")
FORWARD_LINE = ("[feature-crew] agent %s is the advisor that worker %s (agent %s) waits on (WAITING-ADVISOR %s): "
                "forward this completion to that worker with SendMessage at once, verbatim; it is not a worker "
                "event.")

INTERIM_LINE = ("[feature-crew] worker %s: interim report, its own background work is still running. Not a worker "
                "event, whatever block it carries: no gate, relay, ladder, roster change or roster table; one line to the user at "
                "most, needed if it carries a DONE or NEEDS-ANSWER block: name the worker, final report pending. "
                "Its final notification comes when that work ends; handle that one as usual. Exception: if you "
                "resumed it after a stall offer or to stop leftover work, treat this report as final.")


def _wait_path(session_id, agent_id=None):
    """The wait file of one worker; with no agent id, a glob for all of the
    session's (only its directory needs escaping: the names are sanitized)."""
    d = os.path.join(config_dir(), "feature-crew", "ledger")
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id)
    if agent_id is None:
        return os.path.join(glob.escape(d), "%s.wait-*.json" % safe)
    return os.path.join(d, "%s.wait-%s.json" % (safe, re.sub(r"[^A-Za-z0-9_.-]", "_", agent_id)))


def _load(path):
    try:
        with open(path, encoding="utf-8") as f:
            st = json.load(f)
        return st if isinstance(st, dict) else None
    except Exception:
        return None


def note_wait(session_id, who, advisor):
    """Record a WAITING-ADVISOR completion; the same wait seen again keeps its time."""
    path = _wait_path(session_id, who["agent_id"])
    old = _load(path)
    # shortcut: a repeat WAITING with the same id after some other wake keeps the first
    # time, so the activity check may drop a record that is still waiting; keep a
    # last-seen time if that shows up live.
    if old and old.get("advisor") == advisor:
        return
    _ka_save(path, {"agent_id": who["agent_id"], "advisor": advisor, "ts": time.time(), "warned": None,
                    "name": who["name"] or who["description"] or who["agent_id"],
                    "transcript": who["transcript"]})


def clear_wait(session_id, agent_id):
    try:
        os.remove(_wait_path(session_id, agent_id))
    except OSError:
        pass


def _active_since(transcript, ts):
    """True when the worker's transcript was written well after the wait
    began: the verdict woke it, which this session never sees."""
    try:
        return os.path.getmtime(transcript) > ts + ACTIVE_SLACK_SECONDS
    except (OSError, TypeError, ValueError):
        return False


def _final_wait(transcript):
    """(advisor id, attributionAgent) when the transcript's last user or
    assistant row is a text-only assistant row with a `WAITING-ADVISOR <id>`
    line and no report (the notification path's rule), else None. Only the
    tail is read; bookkeeping rows are skipped."""
    try:
        with open(transcript, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - WAIT_TAIL_BYTES))
            rows = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    for line in reversed(rows):
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if not isinstance(row, dict) or row.get("type") not in ("user", "assistant"):
            continue
        msg = row.get("message")
        content = msg.get("content") if isinstance(msg, dict) else None
        if row["type"] != "assistant" or not isinstance(content, list) or not content:
            return None
        if any(not isinstance(b, dict) or b.get("type") != "text" for b in content):
            return None
        advisor = _waiting("\n".join(str(b.get("text", "")) for b in content))
        return (advisor, row.get("attributionAgent")) if advisor else None
    return None


def scan_waits(parent_transcript, min_age, now):
    """{agent id: (advisor id, mtime, transcript)} for this session's
    feature-crew workers whose transcript ends in a WAITING-ADVISOR row and
    was last written at least min_age seconds ago. Stats every subagent
    transcript; reads the .meta.json and, for a worker, the tail of only the
    newest SCAN_MAX_FILES of those old enough."""
    sub = subagent_root(parent_transcript)
    found = []
    for path in glob.glob(os.path.join(glob.escape(sub), "agent-*.jsonl")):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        if now - mtime >= min_age:
            found.append((mtime, path))
    found.sort(reverse=True)
    out = {}
    for mtime, path in found[:SCAN_MAX_FILES]:
        aid = os.path.basename(path)[len("agent-"):-len(".jsonl")]
        agent_type = read_meta(sub, aid).get("agentType")
        if agent_type and not tier_of(agent_type):
            continue
        w = _final_wait(path)
        if w and tier_of(agent_type or w[1]):
            out[aid] = (w[0], mtime, path)
    return out


def _who_name(parent_transcript, agent_id):
    who = resolve(parent_transcript, agent_id, None) or {}
    return who.get("name") or who.get("description") or agent_id


def forwards(parent_transcript, session_id, refs, now=None):
    """FORWARD_LINE for each completion in the prompt that belongs to the
    advisor a worker waits on (a misrouted verdict)."""
    now = time.time() if now is None else now
    sub = subagent_root(parent_transcript)
    # Only other subagents (an advisor has its own transcript here); not workers, not Bash tasks.
    ids = [r for kind, r, _, _, _ in refs if kind == "notification"
           and os.path.isfile(os.path.join(sub, "agent-%s.jsonl" % r))
           and not tier_of(read_meta(sub, r).get("agentType"))]
    if not ids:
        return []
    waits = {}
    for path in glob.glob(_wait_path(session_id)):
        st = _load(path)
        if (st and not st.get("dropped") and st.get("advisor")
                and not _active_since(st.get("transcript"), st.get("ts"))):  # a woken worker waits no more
            waits[st["advisor"]] = (st.get("agent_id"), st.get("name"))
    if any(i not in waits for i in ids):
        for aid, (advisor, _, _) in scan_waits(parent_transcript, 0, now).items():
            if advisor in ids and advisor not in waits:
                waits[advisor] = (aid, _who_name(parent_transcript, aid))
    return [FORWARD_LINE % (i, waits[i][1], waits[i][0], i) for i in ids if i in waits]


def stalls(session_id, parent_transcript=None, now=None):
    """One STALL_LINE per wait older than STALL_SECONDS, at most once per
    STALL_SECONDS per wait. A wait whose worker is active again is removed
    with no line; one older than STALL_DROP_SECONDS that was warned about is
    kept as a dropped marker with no line (a never-warned old wait warns
    once first), so the scan does not bring it back unless the transcript
    shows a later wait."""
    now = time.time() if now is None else now
    lines = []
    if not session_id:
        return lines
    if parent_transcript:
        for aid, (advisor, mtime, path) in scan_waits(parent_transcript, STALL_SECONDS, now).items():
            wpath = _wait_path(session_id, aid)
            old = _load(wpath)
            old_ts = (old or {}).get("ts")
            if (old and old.get("advisor") == advisor and isinstance(old_ts, (int, float))
                    and mtime <= old_ts + ACTIVE_SLACK_SECONDS):
                continue  # the same wait: from a notification, an earlier scan, or dropped
            _ka_save(wpath, {"agent_id": aid, "advisor": advisor, "ts": mtime, "warned": None,
                             "name": _who_name(parent_transcript, aid), "transcript": path})
    for path in sorted(glob.glob(_wait_path(session_id))):
        st = _load(path)
        ts, warned = (st or {}).get("ts"), (st or {}).get("warned")
        if not isinstance(ts, (int, float)) or now - ts < STALL_SECONDS or st.get("dropped"):
            continue
        # A woken worker appends to the same agent-<id>.jsonl (seen live on 2.1.341).
        if _active_since(st.get("transcript"), ts):
            try:
                os.remove(path)
            except OSError:
                pass
            continue
        # Past the 2-hour mark a wait is dropped only once it has been warned about.
        if isinstance(warned, (int, float)) and now - ts >= STALL_DROP_SECONDS:
            _ka_save(path, dict(st, dropped=True))
            continue
        if isinstance(warned, (int, float)) and now - warned < STALL_SECONDS:
            continue
        lines.append(STALL_LINE % (st.get("name") or st.get("agent_id"), (now - ts) // 60, st.get("advisor")))
        _ka_save(path, dict(st, warned=now))
    return lines


def run(parent_transcript, session_id, refs, ledger=True):
    lines, done = [], set()
    found = [(c, resolve(parent_transcript, c[1], c[2])) for c in refs]
    found = [(c, who) for c, who in found if who and tier_of(who["agent_type"])]
    still_busy = {who["agent_id"] for c, who in found if c[4]}
    for (kind, _, _, waiting, interim), who in found:
        # A hand-back report beside an interim notification is the same stop's.
        if who["agent_id"] in done or (kind == "hand-back" and not waiting and who["agent_id"] in still_busy):
            continue
        done.add(who["agent_id"])  # a notification and a hand-back for one worker give one line
        if interim:
            lines.append(INTERIM_LINE % (who["name"] or who["description"] or who["agent_id"]))
            continue
        if waiting:
            # No check or row: the worker's later report covers its whole transcript.
            lines.append(WAITING_LINE % (who["name"] or who["description"] or who["agent_id"], waiting))
            if ledger:
                note_wait(session_id, who, waiting)
            continue
        if ledger:
            clear_wait(session_id, who["agent_id"])
        line, row, dedupe = check(who)
        lines.append(line)
        if ledger:
            try:
                append_ledger(session_id, row, dedupe)
            except OSError:
                pass
    return lines


# --- entry points ----------------------------------------------------------------------


# --- keep-alive ----------------------------------------------------------------------
# The orchestrator keeps its 1-hour prompt cache warm while workers run with a
# background `sleep 2700` described "feature-crew keep-alive"; its completion
# wakes the session. This decides whether that wake re-arms the sleep.

KEEPALIVE_WAKE = 'Background command "feature-crew keep-alive" completed'
KEEPALIVE_MAX_WAKES = 8  # about 6 hours of 45-minute pings with nothing else happening
KEEPALIVE_IDLE_WAKES = 1  # wakes that re-arm with no worker working: cache warm ~1.75-2.5 h after the last activity
KEEPALIVE_DUP_SECONDS = 40 * 60  # under the 45-minute sleep, with slack for clock steps (slow turns only lengthen the gap)
TAIL_BYTES = 1 << 20


def _keepalive_path(session_id):
    d = os.path.join(config_dir(), "feature-crew", "ledger")
    return os.path.join(d, "%s.keepalive" % re.sub(r"[^A-Za-z0-9_.-]", "_", session_id))


def cache_ttl_5m_only(transcript):
    """True when the main session's last cache write was 5-minute only, False
    when it was 1-hour or no write is in the transcript's tail; raises on an
    unreadable transcript."""
    with open(transcript, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - TAIL_BYTES))
        lines = f.read().decode("utf-8", "replace").splitlines()
    for line in reversed(lines):
        if '"cache_creation"' not in line:
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue  # the cut first line, or a torn write
        if not isinstance(row, dict) or row.get("type") != "assistant" or row.get("isSidechain"):
            continue
        msg = row.get("message")
        usage = msg.get("usage") if isinstance(msg, dict) else None
        cc = usage.get("cache_creation") if isinstance(usage, dict) else None
        if not isinstance(cc, dict):
            continue
        m5, h1 = cc.get("ephemeral_5m_input_tokens") or 0, cc.get("ephemeral_1h_input_tokens") or 0
        if m5 or h1:  # a turn that only read the cache says nothing about the TTL
            return m5 > 0 and h1 == 0
    return False


def _ka_load(path):
    """{"wakes": consecutive keep-alive wakes, "last": epoch seconds of the
    last wake that was not a duplicate, or None, "prompts": genuine user
    prompts so far (for the refresher)}; empty state on any error, and a
    missing key (an older file) reads as its empty value."""
    def num(v, kinds):
        return v if isinstance(v, kinds) and not isinstance(v, bool) else None
    try:
        with open(path, encoding="utf-8") as f:
            st = json.load(f)
        return {"wakes": num(st.get("wakes"), int) or 0,
                "last": num(st.get("last"), (int, float)),
                "prompts": num(st.get("prompts"), int) or 0}
    except Exception:
        return {"wakes": 0, "last": None, "prompts": 0}


def _ka_save(path, st):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(st, f)
    except OSError:
        pass


def keepalive(text, tp, sid):
    """The [feature-crew] keep-alive line for a keep-alive wake, else None. Any
    other prompt resets the wake counter (not the last-wake time); so does a
    wake batched with another task notification or an <agent-message>. Typed
    text beside a wake does not: harness wrapper text would reset every wake."""
    path = _keepalive_path(sid)
    # Only inside a task notification, and only a completed sleep: a quoted
    # string (a paste, a worker report) or a killed sleep is not a wake.
    # A worker's notification carries its report in <result>: look before it.
    chunks = [c.split("</task-notification>")[0].split("<result>")[0]
              for c in text.split("<task-notification>")[1:]]
    if not any(KEEPALIVE_WAKE in c for c in chunks):
        if os.path.exists(path):
            st = _ka_load(path)
            if st["wakes"]:
                _ka_save(path, dict(st, wakes=0))
        return None
    if os.environ.get("FEATURE_CREW_KEEPALIVE", "on") == "off":
        return "[feature-crew] keep-alive: stop (FEATURE_CREW_KEEPALIVE=off)"
    # Print mode (claude -p) sets 0 and stays open until a background sleep
    # exits, so a keep-alive would hold a headless run open.
    if os.environ.get("CLAUDE_CODE_SESSION_ATTENDED") == "0":
        return "[feature-crew] keep-alive: stop (unattended session)"
    st, now = _ka_load(path), time.time()
    if any(KEEPALIVE_WAKE not in c for c in chunks) or "<agent-message" in text:
        st = dict(st, wakes=0)  # batched with other activity; keeps "last"
        _ka_save(path, st)
    # A surviving chain wakes at least 45 minutes after its last wake, so a
    # wake sooner than that is a second chain. It stops without updating the
    # state, so the surviving chain's next wake still counts from its own.
    if st["last"] is not None and 0 <= now - st["last"] < KEEPALIVE_DUP_SECONDS:
        return "[feature-crew] keep-alive: stop (duplicate chain)"
    wakes = st["wakes"] + 1
    _ka_save(path, dict(st, wakes=wakes, last=now))
    try:
        if cache_ttl_5m_only(tp):
            return ("[feature-crew] keep-alive: stop (this session's cache writes are 5-minute only, so "
                    "every 45-minute ping would be a full cache miss); set the keep-alive item to "
                    "keep-alive off: 5-minute cache and never arm again this session")
    except Exception:
        pass  # cannot decide: re-arm, worst case is cheap pings
    if wakes >= KEEPALIVE_MAX_WAKES:
        return "[feature-crew] keep-alive: stop (%d keep-alive wakes in a row, about 6 hours, with no other prompt)" % wakes
    if wakes <= KEEPALIVE_IDLE_WAKES:
        return "[feature-crew] keep-alive: re-arm"
    return "[feature-crew] keep-alive: re-arm only if a worker is still working"


# --- refresher ----------------------------------------------------------------------
# Every REFRESH_EVERY-th genuine user prompt gets a short, fixed reminder of
# the most-forgotten core rules, instead of a re-Read of the full policy.
# Hook output is appended to the conversation, so the cached prefix stays.

REFRESH_EVERY = 10
REFRESHER = (
    "[feature-crew] refresher (core rules still apply):\n"
    "- Dispatch multi-minute or parallel work; do small unowned edits yourself.\n"
    "- Never merge, push or delete branches unless the user asks.\n"
    "- DONE needs every named full verify command run and passing, plus the advisor check.\n"
    "- Quote `advisor:` and fallback MODEL/VERDICT/RISKS lines word for word.\n"
    "- Relay NEEDS-ANSWER question and options verbatim.\n"
    "- Read orchestrator-failures.md before acting on a worker failure, FELL BACK or stop; "
    "orchestrator-events.md for no model-check line or a fallback review. In: %s"
)


def _plugin_root():
    return _msys_to_win(os.environ.get("CLAUDE_PLUGIN_ROOT")) or \
        os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def refresher(text, sid, cwd):
    """The refresher block on every REFRESH_EVERY-th genuine user prompt, else
    None. Keep-alive wakes, task notifications and worker hand-backs neither
    count nor get it."""
    # Off by default: the core policy is re-injected after compaction and current models keep rules stated once.
    if os.environ.get("FEATURE_CREW_REFRESH", "off") != "on":
        return None
    if "<task-notification>" in text or "<agent-message" in text or not text.strip():
        return None
    path = _keepalive_path(sid)
    st = _ka_load(path)
    n = st["prompts"] + 1
    _ka_save(path, dict(st, prompts=n))
    if n % REFRESH_EVERY:
        return None
    policy = os.path.join(_plugin_root(), "policy")
    # Like session-start.sh: no orchestrator mode outside a git work tree
    # (judged by the prompt-time cwd, not the SessionStart verdict).
    try:
        git = subprocess.run(["git", "-C", cwd or ".", "rev-parse", "--is-inside-work-tree"],
                             capture_output=True, text=True, timeout=5)
        if git.stdout.strip() != "true" or not all(
                os.path.isfile(os.path.join(policy, f)) for f in ("orchestrator-events.md", "orchestrator-failures.md")):
            return None
    except Exception:
        return None
    return REFRESHER % (policy + os.sep)


def hook():
    try:
        inp = json.loads(sys.stdin.read() or "null")
    except ValueError:
        return
    if not isinstance(inp, dict):
        return
    text = inp.get("prompt")
    tp = inp.get("transcript_path")
    if not isinstance(text, str) or not isinstance(tp, str) or not tp:
        return
    sid = str(inp.get("session_id") or os.path.basename(tp)[:-6])
    refs = completions(text)
    workers = run(tp, sid, refs) if refs else []
    ka = keepalive(text, tp, sid)
    lines = ([ka] if ka else []) + workers + forwards(tp, sid, refs) + stalls(sid, tp)
    cwd = inp.get("cwd") if isinstance(inp.get("cwd"), str) else os.environ.get("CLAUDE_PROJECT_DIR")
    rf = refresher(text, sid, cwd)
    if rf:
        lines.append(rf)
    if lines:
        sys.stdout.write(json.dumps({"hookSpecificOutput": {
            "hookEventName": "UserPromptSubmit",
            "additionalContext": "\n".join(lines),
        }}) + "\n")


def cli(argv):
    args, i = {}, 0
    while i < len(argv):
        a = argv[i]
        if a == "--no-ledger":
            args["no-ledger"] = True
        elif a in ("--agent", "--transcript", "--session") and i + 1 < len(argv):
            args[a[2:]] = argv[i + 1]
            i += 1
        else:
            sys.stderr.write("usage: model-check.py --agent <id> [--transcript <parent.jsonl>] "
                             "[--session <id>] [--no-ledger]\n")
            return 2
        i += 1
    ref = _bare_id(args.get("agent"))
    if not ref:
        sys.stderr.write("model-check.py: --agent is required\n")
        return 2
    tp = _msys_to_win(args.get("transcript"))
    if not tp:
        found = glob.glob(os.path.join(config_dir(), "projects", "*", "*", "subagents", "agent-%s.jsonl" % ref))
        if found:
            found.sort(key=os.path.getmtime)
            tp = os.path.dirname(os.path.dirname(found[-1])) + ".jsonl"
    if not tp:
        print("[feature-crew] worker %s: model could not be confirmed (no transcript found for it)." % ref)
        return 0
    sid = args.get("session") or os.path.basename(tp)[:-6]
    try:
        lines = run(tp, sid, [("cli", ref, None, None, False)], ledger=not args.get("no-ledger"))
    except Exception as e:  # the policy reads silence as "no Python 3"
        print("[feature-crew] worker %s: model could not be confirmed (check error: %s)." % (ref, type(e).__name__))
        return 0
    if lines:
        print("\n".join(lines))
    else:
        print("[feature-crew] %s is not a feature-crew worker this session dispatched; no model check." % ref)
    return 0


def main():
    if os.environ.get("FEATURE_CREW", "on") == "off":
        return 0
    if len(sys.argv) > 1:
        return cli(sys.argv[1:])
    try:
        hook()
    except Exception:
        pass  # fail-open: a broken check must never block a prompt
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except BaseException:
        sys.exit(0)
