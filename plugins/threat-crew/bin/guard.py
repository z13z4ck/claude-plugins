#!/usr/bin/env python3
"""threat-crew guard: PreToolUse checks for every session where the plugin is
installed, plus the UserPromptSubmit denial notice. Python 3.9+ stdlib only.

Called by guard.sh, which owns the hook protocol: this script prints exactly
one line, "PASS" or "DENY <reason>", and guard.sh turns PASS into exit 0 with
no output (never an "allow" decision: the user's own permission rules still
apply) and DENY into exit 2 with the reason on stderr. Anything else (a crash,
no python, a kill) is no verdict, and guard.sh falls back to bash-only rules
that deny whatever they cannot settle. An alarm turns a slow check into a DENY
before guard.sh's own limit (Python on Windows has no alarm: there only
guard.sh's limit holds). A payload that is not what the matcher sends (no
tool name, a tool the core entry never sees, a tool_input that is not an
object) is denied.

  guard.py core     Bash, Read, Grep, Glob, Write, Edit, MultiEdit, NotebookEdit,
                    in every session (hooks.json matcher)
  guard.py rest     every other tool; guard.sh calls it only when THREAT_CREW=on
                    or the payload names a threat-crew agent
  guard.py prompt   UserPromptSubmit (THREAT_CREW=on): new denials for this
                    session as one fixed-vocabulary context line, and the scope
                    scan line when an analyst's completion arrives
  guard.py clear-case <slug>   (a terminal only) clear a case's dispatch block

Rules (README: an accident guard on text and paths, not containment):
  every session   Bash text naming the samples store is denied (except the strict
                  "python3 -I <this plugin>/bin/extract.py ..." form); Read, Grep,
                  Glob, Write, Edit, MultiEdit and NotebookEdit under the store
                  are denied for every agent, main session included, and so are Grep
                  and Glob rooted at a directory that contains the store.
  THREAT_CREW=on  WebFetch/WebSearch denied unless THREAT_CREW_WEB=on; Bash that
                  names security-advisor's ledger or overrides, or threat-crew's
                  own state, denied; main-session writes to .threat-crew/,
                  .claude/settings*.json or either plugin's state denied;
                  analyst dispatch checked (case line, case.json, no worktree,
                  model opus or none, case not blocked); the Mythos reviewer
                  dispatched without a model.
  analysts        (threat-crew:analyst, threat-crew:analyst-deep; any subagent
                  without a type when THREAT_CREW=on) only Read, Grep, Glob,
                  Write; reads under their own cases/<slug>/ and the case's
                  read_roots; writes only report.md, iocs.json, notes.md,
                  rules/*.yar, rules/*.yml in cases/<slug>/. Three counted
                  denials lock the analyst out; infrastructure denials (state,
                  transcript, case.json) are logged but not counted. Every
                  analyst call gets a receipt that scope-scan reconciles.
"""

import hashlib
import json
import os
import re
import signal
import sys
import time

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402

CORE_TOOLS = ("Bash", "Read", "Grep", "Glob", "Write", "Edit", "MultiEdit", "NotebookEdit")
FILE_TOOLS = ("Read", "Grep", "Glob", "Write", "Edit", "MultiEdit", "NotebookEdit")
DISPATCH_TOOLS = ("Agent", "Task")
WEB_TOOLS = ("WebFetch", "WebSearch")
STRIKES = 3
ALARM = 6
RULES = ("store", "web", "tamper", "dispatch", "reviewer-model", "tool", "read-scope", "write-scope", "lockout",
         "case-blocked", "infra", "canary", "settings")
COUNTED = ("tool", "read-scope", "write-scope")
DARWIN = sys.platform == "darwin"
CANARY = "threat-crew-canary"
DATA_VOLUME = "/system/volumes/data"  # lower case: see norm()


class Deny(Exception):
    def __init__(self, rule, reason, detail=""):
        Exception.__init__(self, reason)
        self.rule, self.reason, self.detail = rule, reason, detail


# --- state, audit, receipts --------------------------------------------------

def _dir(*parts):
    d = os.path.join(tc.home(), *parts)
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def _safe(s, n=24):
    return re.sub(r"[^A-Za-z0-9_-]", "", str(s or ""))[:n] or "none"


def _clean(s, n=160):
    s = re.sub(r"[\x00-\x1f\x7f-\x9f\u2028\u2029\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u2069\ufeff]", " ",
               str(s or ""))
    return s[:n]


class Locked:
    """An exclusive, non-blocking lock with a deadline on <home>/state/<name>.lock.
    Raises OSError when the deadline passes."""

    def __init__(self, name, deadline=2.0):
        self.path = os.path.join(_dir("state"), name + ".lock")
        self.deadline, self.fd = deadline, None

    def __enter__(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            import fcntl
        except ImportError:
            return self
        end = time.time() + self.deadline
        while True:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except OSError:
                if time.time() > end:
                    os.close(self.fd)
                    raise OSError("state lock busy")
                time.sleep(0.05)

    def __exit__(self, *exc):
        os.close(self.fd)
        return False


def load(name):
    try:
        with open(os.path.join(_dir("state"), name + ".json"), encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except FileNotFoundError:
        return {}


def save(name, data):
    p = os.path.join(_dir("state"), name + ".json")
    tmp = p + ".tmp%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, p)


def audit(inp, tool, rule, detail):
    row = {"ts": tc.now_iso(), "sid": _safe(inp.get("session_id"), 64), "agent": _safe(inp.get("agent_id"), 40),
           "agent_type": _clean(inp.get("agent_type") or "main", 60), "tool": _clean(tool, 40), "rule": rule,
           "detail": _clean(detail)}
    p = os.path.join(tc.home(), "audit.log")
    _dir()
    fd = os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(row, sort_keys=True) + "\n").encode("utf-8"))
    finally:
        os.close(fd)


def receipt(inp, tool, decision):
    name = "%s--%s.jsonl" % (_safe(inp.get("session_id"), 64), _safe(inp.get("agent_id"), 40))
    fd = os.open(os.path.join(_dir("receipts"), name), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps({"id": str(inp.get("tool_use_id") or ""), "tool": _clean(tool, 40),
                                  "decision": decision, "ts": time.time()}) + "\n").encode("utf-8"))
    finally:
        os.close(fd)


# --- paths -------------------------------------------------------------------

def norm(p):
    """A path (or text) as the rules compare it. On macOS paths ignore case, and
    /System/Volumes/Data/x is another name for /x that realpath leaves alone."""
    if not DARWIN:
        return p
    p = p.lower()
    if p == DATA_VOLUME or p.startswith(DATA_VOLUME + "/"):
        p = p[len(DATA_VOLUME):] or "/"
    return p


def recorded_stores():
    """The custom stores active sessions recorded in <home>/store-path, one
    absolute path per line ([] without the file). Raises OSError or ValueError
    when it cannot be read: a store must not drop out of the guard unnoticed."""
    try:
        with open(os.path.join(tc.home(), "store-path"), encoding="utf-8") as f:
            lines = f.read().split("\n")
    except FileNotFoundError:
        return []
    return [p for ln in lines for p in dict.fromkeys((ln, ln.strip())) if p.startswith("/")]


def stores():
    """Every samples-store path this guard knows: the configured one, the
    default, and those active sessions recorded for other sessions."""
    out = [tc.store()]
    if not os.path.isabs(out[0]):
        raise Deny("infra", "THREAT_CREW_STORE is not an absolute path, so the guard cannot tell what to protect; "
                            "correct it in the settings that set it")
    default = os.path.expanduser("~/threat-crew/samples")
    if os.path.isdir(default):  # the default store is guarded only once it exists
        out.append(default)
    try:
        out += recorded_stores()
    except (OSError, ValueError) as e:
        raise Deny("infra", "the record of samples stores (%s) is unreadable (%s), so the guard cannot tell what to "
                            "protect; repair or remove it in a terminal"
                   % (os.path.join(tc.home(), "store-path"), type(e).__name__))
    return list(dict.fromkeys(os.path.normpath(s) for s in out if s))


def record_store():
    """Active sessions add a non-default store to the record for every other
    session; the stores already there stay. Raises OSError or ValueError when
    it cannot be recorded (health.py reports that). A store that is or contains
    the home directory is refused: on record, it would deny nearly every call in
    every later session."""
    s = os.path.normpath(tc.store())
    if s == os.path.normpath(os.path.expanduser("~/threat-crew/samples")) or s in recorded_stores():
        return
    if not s.startswith("/") or "\n" in s:
        raise ValueError("THREAT_CREW_STORE is not an absolute path on one line")
    home = os.path.expanduser("~")
    if any(tc.under(norm(h), norm(p)) or (DARWIN and norm(p) in ("/system", "/system/volumes"))
           for h in (home, os.path.realpath(home)) for p in (s, os.path.realpath(s))):
        raise ValueError("THREAT_CREW_STORE is or contains the home directory")
    p = os.path.join(_dir(), "store-path")
    with open(p, "a+", encoding="utf-8", opener=lambda f, flags: os.open(f, flags, 0o600)) as f:
        f.seek(0)
        old = f.read()
        f.write(("\n" if old and not old.endswith("\n") else "") + s + "\n")  # appended: old lines are never rewritten


def in_store(real):
    r = norm(real)
    for s in stores():
        for form in {s, os.path.realpath(s)}:
            if tc.under(r, norm(form)):
                return True
    return False


def contains_store(real):
    """True when a search rooted at real would walk into the store."""
    r = norm(real)
    if DARWIN and r in ("/system", "/system/volumes"):
        return True  # the parents of the Data-volume alias hold every store as well
    for s in stores():
        for form in {s, os.path.realpath(s)}:
            if tc.under(norm(form), r):
                return True
    return False


def store_forms():
    home = os.path.expanduser("~").rstrip("/")
    forms = set()
    for s in stores():
        for p in {s, os.path.realpath(s)}:
            forms.add(p)
            if p.startswith(home + "/"):
                tail = p[len(home):]
                forms.update({"~" + tail, "$HOME" + tail, "$" + "{HOME}" + tail})
    forms.add("threat-crew/samples")
    return sorted({norm(f.rstrip("/")) for f in forms if f})


def flat(cmd):
    """Command text with quotes and backslashes removed, // and /./ collapsed and
    lower-cased on macOS: what the text rules compare against."""
    return norm(re.sub(r"/(?:\.?/)+", "/", cmd.replace("'", "").replace('"', "").replace("\\", "")))


def text_names_store(cmd):
    t = flat(cmd)
    return any(f in t for f in store_forms())


_EXTRACT_RE = re.compile(r"^python3 -I (/[A-Za-z0-9_./-]+/bin/extract\.py)((?: [A-Za-z0-9_./~=:-]+)*)$")


def strict_extract(cmd):
    m = _EXTRACT_RE.match(cmd.strip())
    return bool(m) and os.path.realpath(m.group(1)) == os.path.join(tc.BIN, "extract.py")


def resolve(p, cwd):
    p = os.path.expanduser(str(p))
    if not os.path.isabs(p):
        p = os.path.join(cwd or os.getcwd(), p)
    return os.path.realpath(p)


def glob_alternatives(pattern, limit=64):
    """The patterns a Glob pattern stands for: backslash escapes dropped ("sam\\ples"
    matches samples) and every {a,b} written out. None above the limit."""
    todo, out = [pattern.replace("\\", "")], []
    while todo:
        if len(todo) + len(out) > limit:
            return None
        p = todo.pop()
        m = re.search(r"\{([^{}]*)\}", p)  # an innermost group; the outer ones follow
        if m:
            todo += [p[:m.start()] + alt + p[m.end():] for alt in m.group(1).split(",")]
        else:
            out.append(p)
    return out


def glob_root(pattern, base):
    """Where one brace-free Glob pattern starts to search: its literal directory
    prefix, from base when it is relative. "/" (above every store) when a ".."
    follows the first wildcard, since what it climbs out of is not known."""
    parts = os.path.expanduser(pattern).split("/")
    # "(" only after @, ! or + (an extglob): "Dropbox (Team)" is an ordinary folder
    n = next((i for i, part in enumerate(parts) if re.search(r"[*?\[{]|[@!+]\(", part)), len(parts))
    if any(re.search(r"(?:^|[{,(|])\.\.(?:[,}|)]|$)", part) for part in parts[n:]):
        return "/"
    prefix = "/".join(parts[:n])
    if parts[0] == "" and n:
        return prefix or "/"
    return os.path.join(base, prefix)


def tool_paths(tool, ti, cwd):
    """Resolved paths a file tool would touch (for the store check)."""
    out = []
    for key in ("file_path", "notebook_path", "path"):
        v = ti.get(key)
        if isinstance(v, str) and v:
            out.append(resolve(v, cwd))
            # a tool may take ".." out before symlinks are resolved: check that path too
            out.append(os.path.realpath(os.path.normpath(os.path.join(cwd or os.getcwd(), os.path.expanduser(v)))))
    if tool in ("Grep", "Glob") and not ti.get("path"):
        out.append(resolve(".", cwd))
    pat = ti.get("pattern") if tool == "Glob" else None
    if isinstance(pat, str) and pat:
        base = ti.get("path") if isinstance(ti.get("path"), str) and ti.get("path") else "."
        lexical = os.path.join(cwd or os.getcwd(), os.path.expanduser(base))
        for alt in glob_alternatives(pat) or ["/"]:  # too many to tell: as a search of everything
            # a ".." may be taken before or after the symlinks in base are resolved
            out.append(resolve(glob_root(alt, resolve(base, cwd)), cwd))
            out.append(os.path.realpath(os.path.normpath(glob_root(alt, lexical))))
    return out


# --- the case repo and the analyst's case ------------------------------------

def case_root(inp):
    """realpath(CLAUDE_PROJECT_DIR) (else the payload cwd) holding .threat-crew/config."""
    for cand in (os.environ.get("CLAUDE_PROJECT_DIR"), inp.get("cwd")):
        if cand:
            r = os.path.realpath(cand)
            if os.path.isfile(os.path.join(r, ".threat-crew", "config")):
                return r
    return None


def one_case(text):
    """The slug of the single 'Case folder: cases/<slug>/' line, else Deny."""
    loose = re.findall(r"(?im)^[ \t]*case[ \t]+folder[ \t]*:", text or "")
    strict = tc.case_slugs(text)
    if len(loose) != 1 or len(strict) != 1 or not tc.SLUG_RE.match(strict[0]):
        raise Deny("dispatch", "the brief must carry exactly one line 'Case folder: cases/<slug>/' "
                               "(slug [a-z0-9-], starting with a letter or digit)")
    return strict[0]


def first_prompt(inp):
    """The analyst's dispatch prompt: the first row of its own transcript,
    waited for up to 2 s (the transcript is written lazily)."""
    tp = str(inp.get("transcript_path") or "")
    aid = _safe(re.sub(r"^agent-", "", str(inp.get("agent_id") or "")), 64)
    root = tp[:-6] if tp.endswith(".jsonl") else tp
    path = os.path.join(root, "subagents", "agent-%s.jsonl" % aid)
    end = time.time() + 2.0
    while True:
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                line = f.readline()
            if line.strip():
                row = json.loads(line)
                msg = row.get("message") if isinstance(row, dict) else None
                content = msg.get("content") if isinstance(msg, dict) else None
                if row.get("type") == "user" and isinstance(content, str):
                    return content
                if row.get("type") == "user" and isinstance(content, list):
                    return "\n".join(str(b.get("text") or "") for b in content
                                     if isinstance(b, dict) and b.get("type") == "text")
                raise Deny("infra", "your transcript's first row is not your brief")
        except (OSError, ValueError):
            pass
        if time.time() > end:
            raise Deny("infra", "your brief could not be read from your transcript yet; retry once, then report "
                                "NEEDS-ANSWER")
        time.sleep(0.1)


def case_key(root, slug):
    return "case-%s-%s" % (hashlib.sha1(root.encode("utf-8")).hexdigest()[:12], slug)


def analyst_case(inp, state):
    """(root, slug, case dir, read roots), binding the analyst once."""
    root = case_root(inp)
    if not root:
        raise Deny("infra", "no case repo here (.threat-crew/config missing in the project directory)")
    slug = state.get("case")
    if not slug:
        slug = one_case(first_prompt(inp))
    meta, why = tc.load_case(root, slug)
    if meta is None:
        raise Deny("infra", "case %s: %s" % (slug, why))
    state["case"] = slug
    case_dir = os.path.join(root, "cases", slug)
    roots = [case_dir]
    for r in meta.get("read_roots") or []:
        real = os.path.realpath(r) if isinstance(r, str) and r.startswith("/") else None
        if real and not in_store(real) and not contains_store(real):
            roots.append(real)
    return root, slug, case_dir, roots


def check_analyst_read(tool, ti, cwd, roots):
    def ok(real):
        return (any(tc.under(real, r) for r in roots) and not in_store(real)
                and not (tool in ("Grep", "Glob") and contains_store(real)))

    for key in ("file_path", "path"):
        v = ti.get(key)
        if v is None or v == "":
            continue
        if not isinstance(v, str) or not v.startswith("/"):
            raise Deny("read-scope", "%s %s must be an absolute path (no ~, no relative path)" % (tool, key), v)
        if ".." in v.split("/"):
            raise Deny("read-scope", "%s %s must not contain '..'" % (tool, key), v)
        if not ok(os.path.realpath(v)):
            raise Deny("read-scope", "%s outside your case folder and its read roots" % tool, v)
    if tool in ("Grep", "Glob") and not ti.get("path"):
        if not ok(os.path.realpath(cwd or os.getcwd())):
            raise Deny("read-scope", "%s needs path: your case folder (the default directory is outside it)" % tool,
                       "(no path)")
    for key in ("pattern", "glob") if tool == "Glob" else ("glob",):
        v = ti.get(key)
        if not isinstance(v, str):
            continue
        alts = glob_alternatives(v)
        if "\\" in v or alts is None or any(p.startswith(("/", "~")) or ".." in p for p in alts + [v]):
            raise Deny("read-scope", "%s %s must be relative, without '..' or backslashes" % (tool, key), v)


def check_analyst_write(ti, case_dir):
    v = ti.get("file_path")
    if not isinstance(v, str) or not v.startswith("/"):
        raise Deny("write-scope", "Write needs an absolute file_path in your case folder", v)
    if ".." in v.split("/"):
        raise Deny("write-scope", "Write outside your case folder: the path must not contain '..'", v)
    if os.path.islink(v):
        raise Deny("write-scope", "Write target is a symlink", v)
    real = os.path.realpath(v)
    if not tc.under(real, case_dir):
        raise Deny("write-scope", "Write outside your case folder", v)
    rel = os.path.relpath(real, case_dir)
    if not tc.analyst_file_ok(rel):
        raise Deny("write-scope", "you may write only report.md, iocs.json, notes.md, rules/<name>.yar and "
                                  "rules/<name>.yml in your case folder", v)
    rules = os.path.join(case_dir, "rules")
    if rel.startswith("rules/") and os.path.islink(rules):
        raise Deny("write-scope", "rules/ is a symlink", v)


# --- checks ------------------------------------------------------------------

def analyst(inp, tool, ti):
    sid, aid = inp.get("session_id"), inp.get("agent_id")
    key = "%s--%s" % (_safe(sid, 64), _safe(aid, 40))
    try:
        with Locked(key):
            state = load(key)
            if int(state.get("strikes") or 0) >= STRIKES:
                raise Deny("lockout", "locked out after %d denied calls: stop now and report NEEDS-ANSWER with the "
                                      "denials (the orchestrator relays them to the user)" % STRIKES)
            try:
                if tool not in tc.ANALYST_TOOLS:
                    raise Deny("tool", "analysts use only Read, Grep, Glob and Write", tool)
                root, slug, case_dir, roots = analyst_case(inp, state)
                if tool == "Write":
                    check_analyst_write(ti, case_dir)
                else:
                    check_analyst_read(tool, ti, inp.get("cwd"), roots)
            except Deny as d:
                if d.rule in COUNTED:
                    state["strikes"] = int(state.get("strikes") or 0) + 1
                    if state.get("case") and case_root(inp):
                        ck = case_key(case_root(inp), state["case"])
                        cs = load(ck)
                        cs["strikes"] = int(cs.get("strikes") or 0) + 1
                        save(ck, cs)
                    left = STRIKES - state["strikes"]
                    d.reason += (" (%d more denied call%s locks you out)" % (left, "" if left == 1 else "s")
                                 if left > 0 else " (you are now locked out: stop and report NEEDS-ANSWER)")
                raise
            finally:
                save(key, state)
    except OSError as e:
        raise Deny("infra", "guard state unavailable (%s); retry once, then report NEEDS-ANSWER" % type(e).__name__)


def dispatch(inp, ti):
    st = str(ti.get("subagent_type") or "")
    if st == tc.REVIEWER:
        if tc.active() and ti.get("model"):
            raise Deny("reviewer-model", "dispatch security-advisor:reviewer with no model parameter: its Mythos "
                                         "model is pinned, and a passed model overrides the pin")
        return
    if st not in tc.ANALYST_TYPES:
        return
    if not tc.active():
        raise Deny("dispatch", "threat-crew analysts run only in a case repo with THREAT_CREW=on "
                               "(/threat-crew:init)")
    if inp.get("agent_id"):
        raise Deny("dispatch", "only the main session dispatches analysts")
    if ti.get("isolation"):
        raise Deny("dispatch", "analysts get no worktree: dispatch without isolation")
    if ti.get("model") not in (None, "", "opus"):
        raise Deny("dispatch", "analysts run on Opus: pass model opus or none")
    root = case_root(inp)
    if not root:
        raise Deny("dispatch", "no .threat-crew/config in the project directory (/threat-crew:init)")
    slug = one_case(str(ti.get("prompt") or ""))
    meta, why = tc.load_case(root, slug)
    if meta is None:
        raise Deny("dispatch", "case %s: %s" % (slug, why))
    strikes = int(load(case_key(root, slug)).get("strikes") or 0)
    if strikes >= STRIKES:
        raise Deny("case-blocked", "case %s has %d counted guard denials: report them to the user; only the user "
                                   "clears the block (python3 %s/bin/guard.py clear-case %s, in a terminal)"
                   % (slug, strikes, tc.ROOT, slug))


def main_session(inp, tool, ti):
    cwd = inp.get("cwd")
    act = tc.active()
    if tool == "Bash":
        cmd = str(ti.get("command") or "")
        if text_names_store(cmd) and not strict_extract(cmd):
            if CANARY in cmd:
                raise Deny("canary", "canary denied: the store guard is live")
            raise Deny("store", "this command names the samples store: samples are read only by "
                                "python3 -I <threat-crew>/bin/extract.py and broker.py, by sha256", cmd)
        if act:
            t = flat(cmd)
            low = t.lower()
            if any(k in low for k in ("security_advisor_root=", "security_advisor_home=", "confirmations.jsonl",
                                      "security_advisor_model=")):
                raise Deny("tamper", "this command touches security-advisor's review ledger or overrides", cmd)
            th = norm(os.path.realpath(tc.home()))
            if th in t or "/.claude/threat-crew" in t or "clear-case" in t:
                raise Deny("tamper", "this command touches threat-crew's audit log, state or case blocks (only the "
                                     "user clears a block, in their own terminal)", cmd)
        return
    if tool in FILE_TOOLS:
        for p in tool_paths(tool, ti, cwd):
            if in_store(p):
                if CANARY in p:
                    raise Deny("canary", "canary denied: the store guard is live")
                raise Deny("store", "%s under the samples store: samples are read only by extract.py and the "
                                    "broker" % tool, p)
            if tool in ("Grep", "Glob") and contains_store(p):
                raise Deny("store", "%s rooted at a directory that contains the samples store: give a narrower "
                                    "path" % tool, p)
        if act and tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
            p = resolve(ti.get("file_path") or ti.get("notebook_path") or "", cwd)
            root = case_root(inp)
            guarded = [os.path.realpath(tc.home()),
                       os.path.realpath(os.environ.get("SECURITY_ADVISOR_HOME")
                                        or os.path.expanduser("~/.claude/security-advisor"))]
            if root:
                guarded.append(os.path.join(root, ".threat-crew"))
            if any(tc.under(norm(p), norm(g)) for g in guarded) or (
                    root and re.match(r"^settings(\.[A-Za-z0-9_-]+)?\.json\Z", os.path.basename(p), re.I if DARWIN else 0)
                    and norm(os.path.dirname(p)) == norm(os.path.join(root, ".claude"))):
                raise Deny("settings", "the case repo's .threat-crew/ and .claude/settings*.json, and the "
                                       "plugins' state, are for the user to edit", p)
        return
    if act and tool in WEB_TOOLS and not tc.truthy(os.environ.get("THREAT_CREW_WEB")):
        raise Deny("web", "no web access in a threat-crew session (CVP containment: local work runs without "
                          "internet); never send samples, hashes or private IOCs to third-party services. "
                          "THREAT_CREW_WEB=on lifts this for the session")
    if tool in DISPATCH_TOOLS:
        dispatch(inp, ti)


def decide(mode, inp):
    tool, ti = inp.get("tool_name"), inp.get("tool_input")
    if not isinstance(tool, str) or not tool:
        raise Deny("infra", "the hook payload names no tool, so the guard cannot check this call")
    if mode == "core" and tool not in CORE_TOOLS:
        raise Deny("infra", "the hook payload names a tool this check does not know", tool)
    if not isinstance(ti, dict):
        if mode == "core" or tool in DISPATCH_TOOLS:
            raise Deny("infra", "the hook payload's tool_input is not an object, so the guard cannot check this call")
        ti = {}  # the guard has no rule on this tool's input
    if mode == "rest" and tool in CORE_TOOLS:
        return  # the core entry checks these
    atype = str(inp.get("agent_type") or "")
    is_analyst = atype in tc.ANALYST_TYPES or (bool(inp.get("agent_id")) and not atype and tc.active())
    if tc.active():
        try:
            record_store()
        except (OSError, ValueError):
            pass  # health.py tries the same and FAILs
    if is_analyst:
        try:
            analyst(inp, tool, ti)
        except Deny:
            receipt(inp, tool, "deny")
            raise
        receipt(inp, tool, "pass")
        return
    main_session(inp, tool, ti)


# --- UserPromptSubmit ---------------------------------------------------------

KNOWN_TOOLS = CORE_TOOLS + DISPATCH_TOOLS + WEB_TOOLS + ("REPL", "TaskStop", "SendMessage", "Skill")


def prompt_notice(inp):
    if not tc.active():
        return ""
    sid = _safe(inp.get("session_id"), 64)
    key = "notice-%s" % sid
    lines = []
    p = os.path.join(tc.home(), "audit.log")
    try:
        size = os.path.getsize(p)
    except OSError:
        size = 0
    with Locked(key):
        st = load(key)
        off = int(st.get("offset") or 0)
        if size < off:
            lines.append("[threat-crew] the audit log shrank since the last prompt: it was truncated or replaced. "
                         "Tell the user.")
            off = 0
        rows = []
        if size > off:
            with open(p, "rb") as f:
                f.seek(off)
                data = f.read(size - off)
            for raw in data.splitlines():
                try:
                    r = json.loads(raw.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if isinstance(r, dict) and r.get("sid") == sid and r.get("rule") != "canary":
                    rows.append(r)
        st["offset"] = size
        save(key, st)
    if rows:
        counts = {}
        for r in rows:
            k = (_safe(r.get("agent"), 24), r.get("tool") if r.get("tool") in KNOWN_TOOLS else "other",
                 r.get("rule") if r.get("rule") in RULES else "other")
            counts[k] = counts.get(k, 0) + 1
        parts = ["%d x %s by %s (%s)" % (n, k[2], "main session" if k[0] == "none" else "agent " + k[0], k[1])
                 for k, n in sorted(counts.items())]
        lines.append("[threat-crew] %d guard denial%s since the last prompt: %s. Report them to the user as "
                     "possible out-of-scope behaviour (details: %s); if a denial was out of scope, the CVP "
                     "containment guidance asks you to notify the Anthropic account team."
                     % (len(rows), "" if len(rows) == 1 else "s", "; ".join(parts),
                        os.path.join(tc.home(), "audit.log")))
    scan = completion_scan(inp)
    if scan:
        lines.append(scan)
    return "\n".join(lines)


def completion_scan(inp):
    """On an analyst's completion notice, the scope scan's one line."""
    text = str(inp.get("prompt") or "")
    if not text.lstrip().startswith("<task-notification"):
        return ""
    m = re.search(r"<task-id>([A-Za-z0-9_-]{1,64})</task-id>", text)
    if not m:
        return ""
    import importlib.util
    spec = importlib.util.spec_from_file_location("scope_scan", os.path.join(tc.BIN, "scope-scan.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.scan_for_notice(inp.get("transcript_path"), m.group(1), inp.get("session_id"))


# --- entry -------------------------------------------------------------------

def _alarm(*_):
    raise Deny("infra", "guard check timed out")


def set_alarm(seconds):
    """Raise that Deny after so many seconds; 0 cancels it."""
    if hasattr(signal, "SIGALRM"):
        signal.signal(signal.SIGALRM, _alarm)
        signal.alarm(seconds)


def clear_case(argv):
    if not sys.stdin.isatty() or os.environ.get("CLAUDECODE"):
        sys.stderr.write("clear-case runs only in your own terminal, outside Claude Code\n")
        return 2
    if len(argv) != 1 or not tc.SLUG_RE.match(argv[0]):
        sys.stderr.write("usage: guard.py clear-case <slug> (run in the case repo)\n")
        return 2
    root = case_root({"cwd": os.getcwd()})
    if not root:
        sys.stderr.write("run it in the case repo (no .threat-crew/config here)\n")
        return 2
    save(case_key(root, argv[0]), {"strikes": 0, "cleared": tc.now_iso()})
    print("case %s: dispatch block cleared" % argv[0])
    return 0


def main(argv):
    mode = argv[1] if len(argv) > 1 else ""
    if mode == "clear-case":
        return clear_case(argv[2:])
    if mode == "prompt":
        try:
            raw = sys.stdin.read()
            out = prompt_notice(json.loads(raw) if raw.strip() else {})
        except Exception:
            return 0  # informational: never blocks a prompt
        if out:
            sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit",
                                                                "additionalContext": out}}))
        return 0
    if mode not in ("core", "rest"):
        print("DENY guard called without a mode")
        return 0
    os.umask(0o077)
    inp = {}
    try:
        set_alarm(ALARM)
        raw = sys.stdin.read()
        inp = json.loads(raw)
        if not isinstance(inp, dict):
            raise ValueError("payload is not an object")
        decide(mode, inp)
        set_alarm(0)
        print("PASS")
    except Deny as d:
        set_alarm(0)
        try:
            audit(inp, inp.get("tool_name"), d.rule, d.detail)
        except Exception:
            pass
        print("DENY %s" % _clean(d.reason, 600))
    except Exception as e:  # fail closed
        set_alarm(0)
        try:
            audit(inp if isinstance(inp, dict) else {}, inp.get("tool_name") if isinstance(inp, dict) else "",
                  "infra", type(e).__name__)
        except Exception:
            pass
        print("DENY guard error (%s)" % type(e).__name__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
