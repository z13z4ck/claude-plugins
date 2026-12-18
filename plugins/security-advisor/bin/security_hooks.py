#!/usr/bin/env python3
"""security-advisor hooks: route security review and vulnerability analysis to
the Mythos reviewer, and confirm fail-closed that it ran on Mythos.

  session-start  SessionStart: inject the routing policy.
  prompt         UserPromptSubmit: a prompt that reads as security review or
                 vulnerability analysis is nudged to the reviewer and marks a
                 review as pending (cleared by a confirmed reviewer run).
  post-tool      PostToolUse:
                   Edit|Write|MultiEdit  record each product file's last write time
                                         (always, even with ENFORCE=off);
                   Agent|Task            relay the reviewer's model verdict (recorded
                                         at SubagentStop) to the main session.
  subagent-stop  SubagentStop for security-advisor:reviewer: read the reviewer's
                 own transcript. The model checks need every model seen to be a
                 Mythos model, a clean finish and a start time; then each existing
                 product file the reviewer Read, and that was not written after
                 the review started, is confirmed. Anything else is NOT
                 CROSS-CHECKED.
                 Each file such a run read and that nothing changed after the
                 review started (tracked write, mtime, ctime, a symlink on its
                 read path) is hashed and appended to the ledger
                 <home>/confirmations.jsonl (path, sha256, models, agent, ts,
                 start, complete, sid).
  stop           Stop: hold the turn while a security review is pending or any
                 report file the main session wrote is unconfirmed; once per
                 prompt, write or confirmation (off with ENFORCE=off). With
                 THREAT_CREW=on a report written by a subagent is not held.
  status         Plain-text summary for /security-advisor:status.
  confirmed      CLI, not a hook: confirmed <path> [--since <epoch>] prints
                 "CONFIRMED <sha256> <model> <iso-ts>" (exit 0) when the latest
                 ledger row for the file has its current sha256, else
                 "NOT-CONFIRMED <reason>" (exit 1; 2 for a usage error).

THREAT_CREW=on: the prompt nudge and the pending-review Stop hold are off
(threat-crew's gate replaces them, through the confirmed command).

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
import hashlib
import json
import os
import re
import stat
import sys
import time

REVIEWER = "security-advisor:reviewer"
DISPATCH_TOOLS = ("Agent", "Task")
EDIT_TOOLS = ("Edit", "Write", "MultiEdit")
SYNTHETIC = "<synthetic>"
STATE_MAX_AGE = 14 * 86400
DEFAULT_DIR = "security-reports"  # not `products`: that is a common source directory
_RE_AGENT_ID_TEXT = re.compile(r"agentId:\s*([A-Za-z0-9_-]+)")
# Prompts that read as security review or vulnerability analysis. A miss is
# covered by the SessionStart policy; a false hit costs one nudge and one hold.
_RE_SECURITY = re.compile(
    r"(?<![A-Za-z0-9_])(?:security[ -](?:review|audit|analysis|assessment|check|hardening|posture)"
    r"|(?:review|audit|analy[sz]e|assess|check)\b[^.\n]{0,60}\bsecurity|vulnerabilit(?:y|ies)|vulns?"
    r"|cve(?:-\d{4}-\d+)?|cwe-\d+|zero[ -]?days?|0[ -]?days?|exploit(?:s|able|ability|ation)?"
    r"|threat[ -]model(?:s|ing|ling)?|attack[ -](?:surface|vector|path)s?|pen(?:etration)?[ -]?test(?:s|ing)?"
    r"|privilege[ -]escalation|(?:sql|command|code|prompt)[ -]injection|xss|csrf|ssrf|rce"
    r"|auth(?:entication|orization)?[ -]bypass|defen[cs]e[ -](?:mechanism|in[ -]depth)s?|defen[cs]ive[ -]measures?"
    r")(?![A-Za-z0-9_])", re.I)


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


PIN_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir, "agents", "reviewer.md")
_RE_PIN = re.compile(r"^model:[ \t]*(\S+)[ \t]*$", re.M)
_RE_MODEL_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._\[\]-]{2,80}$")


def pinned_model():
    """The model the reviewer agent is pinned to: the `model:` line of
    agents/reviewer.md, the one place the ID lives."""
    try:
        with open(PIN_FILE, encoding="utf-8") as f:
            m = _RE_PIN.search(f.read(4000))
        return m.group(1) if m else ""
    except OSError:
        return ""


def family(model=None):
    """Model family a review must have run on: `claude-mythos-5-2` -> `mythos`
    (also behind a provider prefix such as `us.anthropic.`). Any release of
    that family confirms, so a new release needs no hook change."""
    s = (model if model is not None else pinned_model()).lower()
    m = re.search(r"(?:^|[^a-z0-9])claude-([a-z]+)", s)
    if not m:  # no claude- token: the last dot- or slash-separated word, never a region prefix
        words = [w for w in re.split(r"[./]", s) if re.match(r"[a-z]", w)]
        m = re.match(r"([a-z]+)", words[-1]) if words else None
    return m.group(1) if m else "mythos"


def of_family(model, fam):
    """True when the model ID names the family as a whole token, so `us` never
    matches `claude-opus-5-5`."""
    return re.search(r"(?:^|[^a-z])%s(?:[^a-z]|$)" % re.escape(fam), str(model).lower()) is not None


def apply_model_override():
    """SECURITY_ADVISOR_MODEL=<full model id> rewrites the pin in
    agents/reviewer.md (there is no model alias for the reviewer's family, and
    the Agent tool's model parameter takes aliases only). Returns a note for
    the session when the pin changed, else ''."""
    want = (os.environ.get("SECURITY_ADVISOR_MODEL") or "").strip()
    if not want:
        return ""
    if not _RE_MODEL_ID.match(want):
        return "[security-advisor] SECURITY_ADVISOR_MODEL is not a model ID; the reviewer pin is unchanged."
    try:
        with open(PIN_FILE, encoding="utf-8") as f:
            text = f.read()
        m = _RE_PIN.search(text)
        if not m or m.group(1) == want:
            return ""
        with open(PIN_FILE, "w", encoding="utf-8") as f:
            f.write(text[:m.start(1)] + want + text[m.end(1):])
    except OSError as e:
        return "[security-advisor] could not set the reviewer model to %s (%s)." % (want, type(e).__name__)
    return ("[security-advisor] reviewer model set to %s (SECURITY_ADVISOR_MODEL). Agents are loaded at session "
            "start: run /reload-plugins or restart before the next review." % want)


def _config_dir():
    return _msys_to_win(os.environ.get("CLAUDE_CONFIG_DIR")) or os.path.expanduser("~/.claude")


def enforce():
    v = (os.environ.get("SECURITY_ADVISOR_ENFORCE") or "on").strip().lower()
    return v not in ("0", "false", "no", "off")


def threat_crew():
    """THREAT_CREW=on: a threat-crew orchestrator gates delivery by content hash,
    so the prompt nudge and the pending-review hold stand aside."""
    return (os.environ.get("THREAT_CREW") or "").strip().lower() in ("1", "on", "true", "yes")


def home():
    return _msys_to_win(os.environ.get("SECURITY_ADVISOR_HOME")) or os.path.join(_config_dir(), "security-advisor")


def _joined(path, base):
    base = _msys_to_win(base or "") or os.getcwd()
    return os.path.join(base, os.path.expanduser(_msys_to_win(path)))


def _resolve(path, base):
    return os.path.realpath(_joined(path, base))


def product_dirs(cwd):
    """The product directory, realpath'd; a relative setting is taken from both
    the project root (CLAUDE_PROJECT_DIR) and the session cwd, which differ in
    a subdirectory or a worktree."""
    d = os.environ.get("SECURITY_ADVISOR_PRODUCT_DIR") or DEFAULT_DIR
    bases = [b for b in (os.environ.get("CLAUDE_PROJECT_DIR"), cwd) if b] or [None]
    return list(dict.fromkeys(_resolve(d, b) for b in bases))


def _name(p):
    """A path for a hook line. Anything beyond plain path characters is JSON-quoted,
    so a file name cannot pass as part of the hook's own sentence."""
    return p if re.match(r"^[A-Za-z0-9_./\\:@+~-]+$", p) else json.dumps(p)


def _model_names(models, sep=", "):
    return sep.join(re.sub(r"[^A-Za-z0-9._\[\]-]", "?", m)[:60] for m in models)


def show(paths, cwd):
    """Paths for a message: relative to the realpath'd session cwd when under
    it (the session's own names, not /private/var/... aliases), else absolute."""
    try:
        base = _resolve(".", cwd)
    except (OSError, TypeError, ValueError, AttributeError):  # a bad cwd must not swallow a hold
        return ", ".join(_name(p) for p in paths)
    return ", ".join(_name(os.path.relpath(p, base) if p.startswith(base.rstrip(os.sep) + os.sep) else p)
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


_RE_LOG_CTRL = re.compile("[\x00-\x1f\x7f\x85\u2028\u2029]")


def _logval(v):
    """One log field: no line breaks of any kind, and quoted when it has a
    space, so a value cannot pass as fields of its own."""
    s = _RE_LOG_CTRL.sub(" ", str(v))
    return json.dumps(s) if " " in s and not (len(s) > 1 and s[0] == s[-1] == '"') else s


def log(event, sid="", **kv):
    _ensure_home()
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    detail = " ".join("%s=%s" % (k, _logval(v)) for k, v in kv.items())
    try:
        with open(os.path.join(home(), "events.log"), "a") as f:
            f.write("%s sid=%s event=%s %s\n" % (ts, re.sub(r"[^A-Za-z0-9_.-]", "_", (sid or "-")[:8]), event, detail))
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


class locked:
    """Exclusive lock on the session's state for a load-modify-save, so hooks
    of parallel subagents do not lose each other's updates. Yields the state
    and saves it on exit. No fcntl (Windows): unlocked, as before."""

    def __init__(self, sid):
        self.sid, self.fd = sid, None

    def __enter__(self):
        _ensure_home()
        try:
            import fcntl
            self.fd = os.open(_state_path(self.sid) + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(self.fd, fcntl.LOCK_EX)
        except (ImportError, OSError):
            pass
        self.state = load_state(self.sid)
        return self.state

    def __exit__(self, *exc):
        if exc[0] is None:
            save_state(self.sid, self.state)
        if self.fd is not None:
            try:
                os.close(self.fd)
            except OSError:
                pass
        return False


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _dict(state, key):
    """state[key] as a dict, created (or replaced, if corrupt) in place."""
    if not isinstance(state.get(key), dict):
        state[key] = {}
    return state[key]


WRITES = ("products", "agent_writes")


def tracked(state, keys=WRITES):
    """{product file: newest tracked write epoch}. state: products = writes by
    the main session, agent_writes = writes made inside a subagent (the hook
    input carried agent_id); both {path: last write epoch}."""
    out = {}
    for k in keys:
        for p, w in _dict(state, k).items():
            if _num(w) and not (_num(out.get(p)) and out[p] >= w):
                out[p] = w
    return out


def unconfirmed(state, keys=WRITES):
    """Product files written since their last confirmed cross-check started.
    confirmed = {path: start epoch of the newest confirmed review that read it}."""
    confirmed = _dict(state, "confirmed")
    return [p for p, w in tracked(state, keys).items() if not (_num(confirmed.get(p)) and confirmed[p] >= w)]


def reap_state():
    import glob
    now = time.time()
    for p in glob.glob(os.path.join(home(), "state", "*.json")) + glob.glob(os.path.join(home(), "state", "*.lock")):
        try:
            if re.match(r"^[A-Za-z0-9_.-]+$", os.path.basename(p)) and now - os.path.getmtime(p) > STATE_MAX_AGE:
                os.remove(p)
        except OSError:
            pass


# --- confirmation ledger ------------------------------------------------------
# Append-only: one JSON row per file a confirmed reviewer run read, written only
# by subagent_stop after the fail-closed model checks. Readers take the latest
# row per path; nothing is rotated or rewritten.

_RE_SHA256 = re.compile(r"^[0-9a-f]{64}$")


def ledger_path():
    return os.path.join(home(), "confirmations.jsonl")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# What one plain Read is taken to show in full (lines, bytes per line, bytes):
# the Read tool's defaults, kept conservative. A bigger file is never
# recorded as read whole.
WHOLE_LINES, WHOLE_LINE_BYTES, WHOLE_BYTES = 2000, 2000, 100 * 1024


def digest(path):
    """(sha256 hex, fits): fits when one Read with no offset or limit shows the
    whole file. Raises OSError."""
    h, size, buf = hashlib.sha256(), 0, bytearray()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
            size += len(chunk)
            if size <= WHOLE_BYTES:
                buf += chunk
    lines = bytes(buf).split(b"\n")
    if lines and lines[-1] == b"":
        lines.pop()
    fits = size <= WHOLE_BYTES and len(lines) <= WHOLE_LINES and all(len(x) <= WHOLE_LINE_BYTES for x in lines)
    return h.hexdigest(), fits


def link_changed(path, since, depth=0):
    """True when a symlink met on the way to path was created or changed after
    since: retargeting a link leaves the new target's own times alone."""
    if depth > 40:
        return True  # a loop or a very deep chain: fail closed
    prefixes, head = [], path
    while True:
        prefixes.append(head)
        parent = os.path.dirname(head)
        if parent == head:
            break
        head = parent
    for pre in reversed(prefixes):
        st = os.lstat(pre)  # an error reaches the caller, which reads it as changed
        if stat.S_ISLNK(st.st_mode):
            if st.st_ctime > since:
                return True
            if link_changed(os.path.join(os.path.dirname(pre), os.readlink(pre)), since, depth + 1):
                return True
    return False


def append_ledger(rows):
    """Append the rows in one write, under an exclusive lock where fcntl exists.
    Raises OSError."""
    if not rows:
        return
    _ensure_home()
    data = "".join(json.dumps(r, sort_keys=True) + "\n" for r in rows).encode("utf-8")
    fd = os.open(ledger_path(), os.O_RDWR | os.O_APPEND | os.O_CREAT | getattr(os, "O_BINARY", 0), 0o600)
    try:
        try:
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_EX)
        except (ImportError, OSError):
            pass
        size = os.fstat(fd).st_size
        if size:
            os.lseek(fd, size - 1, os.SEEK_SET)
            if os.read(fd, 1) != b"\n":
                data = b"\n" + data  # a torn last line must not swallow this row
        data = memoryview(data)
        while data:
            data = data[os.write(fd, data):]
    finally:
        os.close(fd)


def latest_row(path):
    """The last well-formed ledger row for a realpath'd file, or None. A row
    that does not parse, or lacks a field, is skipped. Raises OSError (other
    than a missing ledger)."""
    row = None
    try:
        f = open(ledger_path(), encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return None
    with f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if (isinstance(d, dict) and d.get("path") == path and isinstance(d.get("sha256"), str)
                    and _RE_SHA256.match(d["sha256"]) and _num(d.get("ts")) and 0 <= d["ts"] < 1e11
                    and isinstance(d.get("models"), list) and d["models"]
                    and all(isinstance(m, str) and m for m in d["models"])):
                row = d
    return row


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


# Read input keys the whole-file rule understands; any other key (a future
# range parameter, say) makes a Read count as partial.
_READ_KEYS = {"file_path", "offset", "limit", "pages", "allow_large"}


class Run:
    """What the reviewer transcript shows; raises OSError when it cannot be read.
    models: non-synthetic models, first-seen order; modelless: an assistant row
    had no model; last_model: the last assistant row's model (synthetic
    included); start: epoch of the first row; reads: (file path, epoch or None,
    whole) for each Read whose result was not an error; whole: no offset, limit
    or pages, and a result on record."""

    def __init__(self, path):
        self.models, self.modelless, self.last_model, self.start, self.error = [], False, "", None, ""
        reads, failed, answered, first = [], set(), set(), True
        for row in _iter_rows(path, None):
            if first:
                self.start = parse_ts(row.get("timestamp"))
                first = False
            msg = row.get("message")
            content = msg.get("content") if isinstance(msg, dict) else None
            if row.get("type") == "user":
                for b in content if isinstance(content, list) else []:
                    if isinstance(b, dict) and b.get("type") == "tool_result":
                        (failed if b.get("is_error") else answered).add(b.get("tool_use_id"))
                continue
            if row.get("type") != "assistant":
                continue
            if not isinstance(msg, dict):
                self.modelless = True  # a row we cannot attribute: fail closed
                continue
            model = str(msg.get("model") or "")
            self.last_model = model
            if not model:
                self.modelless = True
            elif model == SYNTHETIC:  # the harness's own error row
                self.error = " ".join(str(b.get("text") or "") for b in (content if isinstance(content, list) else [])
                                      if isinstance(b, dict))[:400]
            elif model not in self.models:
                self.models.append(model)
            for b in content if isinstance(content, list) else []:
                if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "Read":
                    ti = b.get("input") if isinstance(b.get("input"), dict) else {}
                    fp = ti.get("file_path")
                    if isinstance(fp, str):
                        lim = ti.get("limit")
                        whole = (set(ti) <= _READ_KEYS and ti.get("offset") in (None, "", 0)
                                 and ti.get("pages") in (None, "")
                                 and (lim in (None, "") or (_num(lim) and lim >= WHOLE_LINES)))
                        reads.append((fp, parse_ts(row.get("timestamp")), b.get("id"), whole))
        self.reads = [(fp, ts, whole and tid in answered) for fp, ts, tid, whole in reads if tid not in failed]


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
    aid = re.sub(r"[^A-Za-z0-9_-]", "", _bare_id(inp.get("agent_id")))
    return os.path.join(root, "subagents", "agent-%s.jsonl" % aid)


NOT = "[security-advisor] NOT CROSS-CHECKED: %s."


# No access to the pinned model (the family needs CVP access on the account):
# the plugin stands down until a reviewer run is confirmed again, and security
# work stays with the session's usual advisor.
UNAVAILABLE = "is not available to this account"
_RE_NO_ACCESS = re.compile(r"issue with the selected model|not have access|model_not_found|not_found_error|"
                           r"permission_error|permission denied", re.I)


def _marker():
    return os.path.join(home(), "unavailable")


def standing_down():
    return os.path.isfile(_marker())


def set_standing_down(on, model=""):
    try:
        if on:
            _ensure_home()
            with open(_marker(), "w") as f:
                f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), model))
        elif standing_down():
            os.remove(_marker())
    except OSError:
        pass


def stand_down_text():
    fam = family().capitalize()
    return ("[security-advisor] Standing down: the reviewer's model (%s) %s. security-advisor needs CVP access to "
            "%s on the account. Until then there is no hand-over: security review and vulnerability analysis stay "
            "with the session's usual advisor, and this plugin sends no nudges and holds no turns. After access is "
            "granted, run /security-advisor:health to switch it back on."
            % (_model_names([pinned_model()]) or "unknown", UNAVAILABLE, fam))


def _is_context_file(p):
    return os.path.basename(p) == "context.md" and os.path.basename(os.path.dirname(p)) == ".security-advisor"


def verdict(inp):
    """(start, result, models, seen). When the model checks pass and the reviewer
    read at least one existing file (its own context file aside): start is the
    review's start epoch, result a dict {realpath'd file: epoch of its last
    Read, or None} and seen {"whole": {file: any whole Read}, "via": {file:
    the unresolved paths it was read by}}. Otherwise start is None, result the
    NOT CROSS-CHECKED line and seen {}. Fail-closed: every doubt is NOT
    CROSS-CHECKED."""
    seen = {}
    start, result, models = _verdict(inp, seen)
    return start, result, models, (seen if start is not None else {})


def _verdict(inp, seen):
    path = reviewer_transcript(inp)
    if not path:
        return None, NOT % "reviewer transcript path unknown", []
    try:
        run = Run(path)
    except OSError as e:
        return None, NOT % ("reviewer transcript unreadable (%s)" % type(e).__name__), []
    models, fam = run.models, family()
    shown = _model_names(models)
    if not models:
        if run.last_model == SYNTHETIC and _RE_NO_ACCESS.search(run.error):
            return None, NOT % ("the reviewer's model %s %s (CVP access to %s is required; a retired model ID "
                                "is fixed with SECURITY_ADVISOR_MODEL or a plugin update). No hand-over: use the "
                                "session's usual advisor for this task"
                                % (_model_names([pinned_model()]) or "(unknown)", UNAVAILABLE, fam.capitalize())), []
        if run.last_model == SYNTHETIC:
            return None, NOT % "the reviewer run ended on an error before any model answered; retry it", []
        return None, NOT % "no model in the reviewer transcript", []
    if run.modelless:
        return None, NOT % "an assistant row has no model, so the model is unknown", models
    if not all(of_family(m, fam) for m in models):
        if len(models) > 1:
            return None, NOT % ("reviewer ran mixed models %s, not %s only" % (shown, fam.capitalize())), models
        return None, NOT % ("reviewer ran %s, not %s" % (shown, fam.capitalize())), models
    if run.last_model == SYNTHETIC:
        return None, NOT % "the reviewer run ended on an error before it finished", models
    if run.start is None:
        return None, NOT % "no start time in the reviewer transcript", models
    if run.start > time.time() + 60:
        return None, NOT % "the reviewer transcript starts in the future", models
    cwd = inp.get("cwd")
    read, whole, via = {}, {}, {}
    for fp, ts, w in run.reads:
        raw = _joined(fp, cwd)
        p = os.path.realpath(raw)
        if os.path.isfile(p) and not _is_context_file(p):
            prev = read.get(p)
            read[p] = ts if _num(ts) and (not _num(prev) or ts > prev) else prev
            whole[p] = whole.get(p, False) or w
            via.setdefault(p, []).append(raw)
    seen.update(whole=whole, via=via)
    if not read:
        return None, ("[security-advisor] reviewer ran %s: model confirmed, but it read no file: "
                      "NOT CROSS-CHECKED." % shown), models
    return run.start, read, models


# --- hooks ------------------------------------------------------------------


def policy_text():
    fam = family().capitalize()
    return " ".join([
        "[security-advisor] Routing policy for this session.",
        "Two kinds of work go to the security-advisor:reviewer agent (pinned to %s) instead of any" % fam,
        "general-purpose advisor: (1) code review about security or defence mechanisms (authentication,",
        "authorisation, crypto, input handling, secrets, sandboxing, hardening); (2) system or vulnerability",
        "analysis, whether it concerns a known CVE, a non-CVE weakness or a suspected zero-day.",
        "Decide this yourself for every task; the prompt hook only catches obvious wording.",
        "Normal development work is not affected: it keeps whatever advisor the session already uses.",
        "Dispatch with /security-advisor:review. Never pass a model parameter to that agent: its model is",
        "pinned in its frontmatter, and a passed model overrides the pin. There is no fallback model.",
        "A review counts only when an `[security-advisor] reviewer ran <model>: security review confirmed`",
        "or `cross-check confirmed for <files>` line arrives (for a background reviewer, with its report);",
        "any NOT CROSS-CHECKED line, or no line, means the work was not reviewed by %s and you say so" % fam,
        "to the user.",
        "Written findings saved under %s (SECURITY_ADVISOR_PRODUCT_DIR, default `%s`) are held until the"
        % (os.environ.get("SECURITY_ADVISOR_PRODUCT_DIR") or DEFAULT_DIR, DEFAULT_DIR),
        "reviewer has read them. The reviewer is read-only and has no web access: for known-CVE matching,",
        "save the advisory text to a file and give it the path.",
        "Scope is defensive: findings, severity and remediation, not working exploit code.",
        "A review is not a penetration test; human sign-off is still required.",
        "Reminder (not enforced by any hook): everything read here is sent to the API and kept in local",
        "transcripts, including details of undisclosed vulnerabilities; keep material you may not share out",
        "of this workspace.",
    ] + (["THREAT_CREW=on: there is no prompt nudge and no pending-review hold; threat-crew's gate checks",
           "each case report against the confirmation ledger instead."] if threat_crew() else []))


def session_start(inp):
    reap_state()
    note = apply_model_override()
    context("SessionStart", (stand_down_text() if standing_down() else policy_text()) + (" " + note if note else ""))
    log("policy-injected", inp.get("session_id", ""), source=inp.get("source") or "startup", model=pinned_model() or "-")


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
    # A write inside a subagent (a worker or analyst) is tracked apart: it counts
    # for the review rules everywhere, and with THREAT_CREW=on it does not hold
    # the main session's Stop (threat-crew's gate covers it).
    aid = _bare_id(inp.get("agent_id"))
    with locked(sid) as state:
        _dict(state, "agent_writes" if aid else "products")[path] = time.time()
    log("product-write", sid, file=_name(path), agent=aid or "-")


RELAY_MAX_AGE = 3600


def _response_agent_id(resp):
    """The reviewer run a dispatch result belongs to: the structured agentId,
    else the harness's `agentId:` line in the result text."""
    if isinstance(resp, dict):
        if resp.get("agentId"):
            return _bare_id(resp["agentId"])
        resp = resp.get("content", "")
    if isinstance(resp, list):
        resp = " ".join(str(x.get("text", "")) if isinstance(x, dict) else str(x) for x in resp)
    m = _RE_AGENT_ID_TEXT.search(str(resp or ""))
    return _bare_id(m.group(1)) if m else None


def _unrelayed(reviews):
    now = time.time()
    return [k for k, v in reviews.items() if isinstance(v, dict) and not v.get("relayed")
            and _num(v.get("ts")) and now - v["ts"] < RELAY_MAX_AGE]


def relay(sid, resp):
    """Hand the main session the verdict SubagentStop recorded for this reviewer.
    Only an unrelayed, fresh verdict is used. None yet (a background reviewer,
    or a run SubagentStop never reported) reads as not cross-checked so far."""
    line = key = aid = None
    try:
        with locked(sid) as state:
            reviews = _dict(state, "reviews")
            aid = _response_agent_id(resp)
            fresh = _unrelayed(reviews)
            if aid:
                key = aid if aid in fresh else None
            else:
                key = fresh[0] if len(fresh) == 1 else None  # no id: only an unambiguous match
            if key is not None:
                reviews[key]["relayed"] = True
                line = reviews[key].get("line") or NOT % "empty verdict"
    except Exception as e:  # fail closed
        line = NOT % ("the verdict could not be read (%s)" % type(e).__name__)
    if line is None:
        line = ("[security-advisor] NOT CROSS-CHECKED so far: no model verdict is recorded for this reviewer run yet. "
                "If it runs in the background, its verdict line arrives with its report; until a `confirmed` line "
                "arrives, treat the work as not reviewed.")
    context("PostToolUse", line)
    log("relay", sid, agent=aid or "-", matched=key or "-")


def subagent_stop(inp):
    if inp.get("agent_type") != REVIEWER:
        return
    sid = inp.get("session_id", "")
    aid = _bare_id(inp.get("agent_id")) or "unknown"
    try:
        start, result, models, seen = verdict(inp)
    except Exception as e:  # fail closed
        start, result, models, seen = None, NOT % ("model check failed (%s)" % type(e).__name__), [], {}
    shown = _model_names(models)
    whole, via = seen.get("whole", {}), seen.get("via", {})
    # Hash each file the run read before the time checks below: a change after
    # the hash shows as a change after the review started.
    hashes, fits = {}, {}
    for p in result if start is not None else ():
        try:
            hashes[p], fits[p] = digest(p)
        except OSError:
            pass  # unreadable now: not confirmed, no ledger row
    rows, sealed = [], []
    with locked(sid) as state:
        confirmed = _dict(state, "confirmed")
        writes = tracked(state)
        ok = start is not None
        cwd = inp.get("cwd")
        pend = state.get("security_pending")
        if not ok:
            line = result
            if UNAVAILABLE in line:
                set_standing_down(True, pinned_model())
                state.pop("security_pending", None)  # nothing can settle it: the usual advisor takes over
        else:
            set_standing_down(False)  # a run on the pinned family: access works
            def late(p):
                # Changed after the review started, so not what the reviewer read: a
                # tracked write; the file's mtime (shell writes) or ctime (a rename,
                # cp -p, touch, extraction: anything that set the mtime back); or a
                # symlink on the path it was read by, created or retargeted since.
                try:
                    st = os.stat(p)
                    return ((_num(writes.get(p)) and writes[p] > start) or st.st_mtime > start
                            or st.st_ctime > start or any(link_changed(v, start) for v in via.get(p, ())))
                except OSError:
                    return True
            sealed = [p for p in result if p in hashes and not late(p)]
            # A tracked report write counts wherever it was made: a subagent's
            # worktree is not under this session's report directory.
            reports = [p for p in result if p in writes or in_products(p, cwd)]
            done = [p for p in reports if p in sealed]
            for p in done:
                if not (_num(confirmed.get(p)) and confirmed[p] >= start):
                    confirmed[p] = start
            # The pending prompt is settled only by a Read made after it.
            settles = _num(pend) and any(_num(ts) and ts > pend for ts in result.values())
            if reports and not done:
                ok = False
                line = ("[security-advisor] reviewer ran %s: model confirmed, but the product files it read were "
                        "written after the review started: NOT CROSS-CHECKED." % shown)
            elif done:
                line = "[security-advisor] reviewer ran %s: cross-check confirmed for %s." % (shown, show(done, cwd))
                part = [p for p in done if not (whole.get(p) and fits.get(p))]
                if part:
                    line += (" Not read whole in one Read, so the confirmed command will not accept: %s."
                             % show(part, cwd))
                gone = [p for p in reports if p not in done]
                if gone:
                    line += " Written after the review started, so NOT CROSS-CHECKED: %s." % show(gone, cwd)
                left = [p for p in unconfirmed(state) if p not in gone]
                if left:
                    line += " Still NOT CROSS-CHECKED: %s." % show(left, cwd)
            else:
                line = "[security-advisor] reviewer ran %s: security review confirmed (%d file%s read)." % (
                    shown, len(result), "" if len(result) == 1 else "s")
                left = unconfirmed(state)
                if left:
                    line += " Report files still NOT CROSS-CHECKED: %s." % show(left, cwd)
            if ok and settles:
                state.pop("security_pending", None)
            elif ok and _num(pend):
                line += (" The security prompt still pending is newer than anything this run read, so it "
                         "stays pending.")
        if ok and sealed:
            now = round(time.time(), 3)
            rows = [{"path": p, "sha256": hashes[p], "models": models, "agent": aid, "ts": now, "start": start,
                     "complete": bool(whole.get(p) and fits.get(p)), "sid": sid} for p in sealed]
            try:
                append_ledger(rows)
            except OSError as e:
                line += (" The confirmation ledger could not be written (%s): the confirmed command will not "
                         "see this run." % type(e).__name__)
                log("ledger-error", sid, agent=aid, error=type(e).__name__)
                rows = []
        reviews = _dict(state, "reviews")
        reviews[aid] = {"ok": ok, "line": line, "ts": time.time()}
        state["reviews"] = dict(list(reviews.items())[-50:])
    # systemMessage only: additionalContext or a block here would keep the reviewer running.
    emit({"systemMessage": line})
    log("review-confirmed" if ok else "review-not-confirmed", sid, agent=aid, models=_model_names(models, ",") or "-",
        sha256=",".join(r["sha256"] for r in rows) or "-", files=",".join(_name(r["path"]) for r in rows) or "-")


_HARNESS_PREFIXES = ("<task-notification", "<agent-message", "<side-sessions-event", "[SYSTEM NOTIFICATION",
                     "Another Claude session sent a message", "<cross-session-message")
_RE_REMINDER_OPEN = re.compile(r"<system-reminder>\s*")


def is_harness_message(text):
    """True for a prompt the harness sent, not the user (as in fable-advisor):
    a reviewer's report arrives this way and must not count as a new request."""
    text = text.lstrip()
    m = _RE_REMINDER_OPEN.match(text)
    if m:
        text = text[m.end():]
        if text.startswith('The session "'):
            return True
    return text.startswith(_HARNESS_PREFIXES)


def prompt(inp):
    text = inp.get("prompt")
    if not isinstance(text, str):
        return
    sid = inp.get("session_id", "")
    harness = is_harness_message(text)
    m = None if harness or standing_down() or threat_crew() else _RE_SECURITY.search(text)
    lines = []
    with locked(sid) as state:
        # A background reviewer's verdict has no PostToolUse to ride on: it is
        # delivered with the next prompt, normally the notice carrying its report.
        reviews = _dict(state, "reviews")
        for k in _unrelayed(reviews):
            reviews[k]["relayed"] = True
            lines.append(reviews[k].get("line") or NOT % "empty verdict")
        if m:
            state["security_pending"] = time.time()
    if m:
        lines.append(
            "[security-advisor] This prompt reads as security review or vulnerability analysis (matched \"%s\"). "
            "Route it to the %s reviewer: dispatch security-advisor:reviewer with /security-advisor:review "
            "(no model parameter) on the code, system or findings in question, and use its verdict in place of "
            "the general-purpose advisor's for this task. If the prompt is not security work, say so in one "
            "line and carry on." % (m.group(0)[:60], family().capitalize()))
        log("security-prompt", sid, match=m.group(0)[:60])
    if lines:
        context("UserPromptSubmit", "\n".join(lines))


def stop(inp):
    if not enforce() or inp.get("stop_hook_active") or standing_down():
        return
    sid = inp.get("session_id", "")
    with locked(sid) as state:
        # THREAT_CREW=on: threat-crew's gate replaces the pending-review hold.
        pend = None if threat_crew() else state.get("security_pending")
        hold_p = _num(pend) and state.get("pending_held") != pend
        own = tracked(state)
        if threat_crew():  # a subagent's report is its gate's, unless the session wrote it too
            mine = tracked(state, ("products",))
            own = {p: w for p, w in own.items() if p in mine}
        conf = _dict(state, "confirmed")
        left = [p for p, w in own.items() if not (_num(conf.get(p)) and conf[p] >= w)]
        newest = max(own[p] for p in left) if left else None
        hold_f = bool(left) and state.get("stop_held_for") != newest
        if not (hold_p or hold_f):
            return  # nothing new since the last hold
        fam = family().capitalize()
        parts = []
        if hold_p:
            state["pending_held"] = pend
            parts.append(
                "A prompt this session read as security review or vulnerability analysis and no reviewer run "
                "on %s has been confirmed since. Before finishing, run /security-advisor:review, or tell "
                "the user plainly that the work was NOT reviewed by %s (or that it was not security work). If a "
                "reviewer is still running in the background, say so instead." % (fam, fam))
        if hold_f:
            state["stop_held_for"] = newest
            parts.append(
                "These report files have no confirmed cross-check since they were last "
                "written: %s. Before finishing, run /security-advisor:review on them, or tell the user plainly "
                "that they are NOT CROSS-CHECKED." % show(left, inp.get("cwd")))
    emit({"decision": "block", "reason": "[security-advisor] " + " ".join(parts)
          + " This hold does not repeat until a new security prompt, report write or confirmation."})
    log("stop-hold", sid, files=len(left), pending=bool(hold_p))


def status(inp):
    """Plain-text summary for /security-advisor:status: the newest session's state."""
    import glob
    out = ["security-advisor status",
           "  reviewer model (agents/reviewer.md): %s" % (pinned_model() or "not found"),
           "  a review must run on: any %s model" % family().capitalize(),
           "  stop hold: %s" % ("on" if enforce() else "off (SECURITY_ADVISOR_ENFORCE)"),
           "  hand-over: %s" % ("STANDING DOWN: the reviewer's model %s (CVP access required); the usual "
                                "advisor handles security work" % UNAVAILABLE if standing_down() else "active"),
           "  threat-crew mode: %s" % ("on (THREAT_CREW): no prompt nudge, no pending-review hold"
                                       if threat_crew() else "off"),
           "  report directory: %s" % (os.environ.get("SECURITY_ADVISOR_PRODUCT_DIR") or DEFAULT_DIR)]
    try:
        with open(ledger_path(), "rb") as f:
            n = sum(1 for _ in f)
        out.append("  confirmation ledger: %s (%d row%s)" % (ledger_path(), n, "" if n == 1 else "s"))
    except OSError:
        out.append("  confirmation ledger: %s (empty)" % ledger_path())
    files = sorted(glob.glob(os.path.join(home(), "state", "*.json")), key=os.path.getmtime)
    sid = inp.get("session_id") or (os.path.basename(files[-1])[:-5] if files else "")
    if not sid:
        print("\n".join(out + ["  no session state yet"]))
        return
    state = load_state(sid)
    pend = state.get("security_pending")
    out.append("  session: %s" % sid[:8])
    out.append("  security review pending: %s" % (
        "yes, since %s" % time.strftime("%H:%M:%S", time.localtime(pend)) if _num(pend) else "no"))
    left = unconfirmed(state, ("products",))
    out.append("  report files not cross-checked: %s" % (", ".join(_name(p) for p in left) if left else "none"))
    sub = [p for p in unconfirmed(state, ("agent_writes",)) if p not in left]
    out.append("  report files written by subagents, not cross-checked: %s"
               % (", ".join(_name(p) for p in sub) if sub else "none"))
    reviews = [v for v in _dict(state, "reviews").values() if isinstance(v, dict)]
    out.append("  reviewer runs: %d (%d confirmed)" % (len(reviews), sum(1 for v in reviews if v.get("ok"))))
    for v in reviews[-3:]:
        out.append("    %s" % str(v.get("line", ""))[:300])
    print("\n".join(out))


_USAGE = "NOT-CONFIRMED usage: security_hooks.py confirmed <path> [--since <epoch>]"


def confirmed_cli(args):
    """confirmed <path> [--since <epoch>] -> (one line, exit code): 0 CONFIRMED,
    1 NOT-CONFIRMED, 2 usage. Reads the ledger and the file only (never stdin,
    never a hook line), so text anywhere else cannot confirm anything."""
    path, since, rest = None, None, list(args)
    while rest:
        a = rest.pop(0)
        if a == "--since" or a.startswith("--since="):
            v = a[8:] if a.startswith("--since=") else (rest.pop(0) if rest else "")
            try:
                since = float(v)
            except ValueError:
                return _USAGE, 2
            if since != since or since in (float("inf"), float("-inf")):
                return _USAGE, 2
        elif a.startswith("--") or path is not None or not a:
            return _USAGE, 2
        else:
            path = a
    if path is None:
        return _USAGE, 2
    p = _resolve(path, None)
    if not os.path.exists(p):
        return "NOT-CONFIRMED file missing", 1
    if not os.path.isfile(p):
        return "NOT-CONFIRMED not a regular file", 1
    try:
        now = sha256_file(p)
    except OSError as e:
        return "NOT-CONFIRMED file unreadable (%s)" % type(e).__name__, 1
    try:
        row = latest_row(p)
    except OSError as e:
        return "NOT-CONFIRMED ledger unreadable (%s)" % type(e).__name__, 1
    if row is None:
        return "NOT-CONFIRMED no review on record", 1
    models, fam = row["models"], family()
    shown = _model_names(models, ",")
    if not all(of_family(m, fam) for m in models):
        return "NOT-CONFIRMED the review on record ran %s, not %s" % (shown, fam.capitalize()), 1
    if row.get("complete") is not True:
        return "NOT-CONFIRMED the review on record did not read the whole file", 1
    if row["sha256"] != now:
        return "NOT-CONFIRMED changed since review (sha256 differs)", 1
    when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(row["ts"]))
    if since is not None and row["ts"] < since:
        return "NOT-CONFIRMED review older than --since (confirmed %s)" % when, 1
    return "CONFIRMED %s %s %s" % (now, shown, when), 0


HOOKS = {
    "session-start": session_start,
    "prompt": prompt,
    "post-tool": post_tool,
    "subagent-stop": subagent_stop,
    "stop": stop,
    "status": status,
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
    if len(argv) >= 2 and argv[1] == "confirmed":
        try:
            line, code = confirmed_cli(argv[2:])
        except Exception as e:  # fail closed
            line, code = "NOT-CONFIRMED error (%s)" % type(e).__name__, 1
        sys.stdout.write(line + "\n")
        return code
    if len(argv) < 2 or argv[1] not in HOOKS:
        sys.stderr.write("usage: security_hooks.py <%s> | confirmed <path> [--since <epoch>]\n" % "|".join(HOOKS))
        return 0
    os.umask(0o077)  # state and log name report paths: keep them private to the user
    inp = read_input()
    try:
        HOOKS[argv[1]](inp)
    except Exception as e:  # fail open; subagent_stop and relay fail closed on their own
        log("hook-error", inp.get("session_id", ""), hook=argv[1], error="%s: %s" % (type(e).__name__, e))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
