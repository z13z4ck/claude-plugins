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

  guard.py core     Bash, Monitor, Read, Grep, Glob, Write, Edit, MultiEdit,
                    NotebookEdit, in every session (hooks.json matcher)
  guard.py rest     every other tool; guard.sh calls it only when THREAT_CREW=on
                    or the payload names a threat-crew agent
  guard.py prompt   UserPromptSubmit (THREAT_CREW=on): new denials for this
                    session as one fixed-vocabulary context line, and the scope
                    scan line when an analyst's completion arrives
  guard.py clear-case <slug>   (a terminal only) clear a case's dispatch block

Rules (README: an accident guard on text and paths, not containment):
  every session   Bash and Monitor text naming the samples store is denied (except the
                  strict "python3 -I <this plugin>/bin/extract.py ..." form); Read, Grep,
                  Glob, Write, Edit, MultiEdit and NotebookEdit under the store
                  are denied for every agent, main session included, and so are Grep
                  and Glob rooted at a directory that contains the store.
  THREAT_CREW=on  WebFetch/WebSearch denied unless THREAT_CREW_WEB=on; a command
                  (Bash, Monitor, any tool with a "command" string) that names
                  the samples store, security-advisor's ledger or overrides,
                  threat-crew's own state, or .threat-crew/ or
                  .claude/settings*.json (other than a plain git diff, status,
                  show or log) denied; one that runs a network client denied
                  unless THREAT_CREW_WEB=on (netrule.py: command words only), and
                  so is a Monitor WebSocket; mcp__ tools and the MCP resource
                  tools denied unless mcp_allow lists their server;
                  main-session writes to .threat-crew/, .claude/settings*.json
                  or either plugin's state denied; subagents only of the two
                  analyst types, the Mythos reviewer (dispatched without a
                  model) and the types in agent_types, never the Workflow tool;
                  analyst dispatch checked (case line, lane line, case.json, no
                  worktree, model opus or none, case and lane not blocked, at
                  most max_lanes lanes).
  analysts        (threat-crew:analyst, threat-crew:analyst-deep; any subagent
                  without a type when THREAT_CREW=on) only Read, Grep, Glob,
                  Write; reads under their own cases/<slug>/ and the case's
                  read_roots; writes only report.md, iocs.json, notes.md,
                  fix-brief.md, rules/*.yar, rules/*.yml in cases/<slug>/, or,
                  for a lane (a "Lane: <name>" line in its brief), only
                  lanes/<name>.md. A lane reads no other lane file and searches no
                  folder that holds lanes/ (denied, not counted). Three counted
                  denials lock the analyst out; infrastructure denials (state,
                  transcript, case.json) are logged but not counted. Every analyst
                  call gets a receipt that scope-scan reconciles.

State (<home>/state/): one file per analyst (its case, lane and denials) and one
per case (denials of analysts without a lane, denials per lane, the lanes
dispatched). Each has its own lock. Whoever needs both takes the analyst's
first, so two calls never wait for each other. A denial for the case is first
written to a file of its own (<case state>.late-*), and whoever holds the lock on
the case next adds it and removes the file: a busy lock loses no count.
"""

import glob
import hashlib
import json
import os
import re
import signal
import sys
import time

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import netrule  # noqa: E402
import tc_common as tc  # noqa: E402

START = time.time()
CORE_TOOLS = ("Bash", "Monitor", "Read", "Grep", "Glob", "Write", "Edit", "MultiEdit", "NotebookEdit")
FILE_TOOLS = ("Read", "Grep", "Glob", "Write", "Edit", "MultiEdit", "NotebookEdit")
DISPATCH_TOOLS = ("Agent", "Task")
WEB_TOOLS = ("WebFetch", "WebSearch")
MCP_RESOURCE_TOOLS = ("ListMcpResourcesTool", "ReadMcpResourceTool")
STRIKES = 3            # counted denials that lock an analyst out, a lane out, or (without a lane) block the case
LANE_LOCKOUTS = 2      # locked-out lanes that block the case
CASE_DENIALS = 6       # denials over all its lanes, or over lanes and other analysts together, that block it
ALARM = 6
RULES = ("store", "web", "network", "mcp", "agent-type", "tamper", "dispatch", "reviewer-model", "tool", "read-scope",
         "write-scope", "lane-read", "lockout", "case-blocked", "infra", "canary", "settings")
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


def time_left():
    """Seconds a call may still wait for a lock and answer before the alarm."""
    return max(0.2, ALARM - 1 - (time.time() - START))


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


def peek(name):
    """The state file as load() reads it, for a reader outside the guard: None when
    there is none, and nothing is created. Raises OSError or ValueError."""
    try:
        with open(os.path.join(tc.home(), "state", name + ".json"), encoding="utf-8") as f:
            d = json.load(f)
    except (FileNotFoundError, NotADirectoryError):
        return None
    if not isinstance(d, dict):
        raise ValueError("not an object")
    return d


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


# The case repo's settings as a command may name them: .threat-crew as a path segment, .claude/settings*
# (or a wildcard right under .claude/), and .claude as the folder with a settings*.json beside it.
_SETTINGS_RE = re.compile(r"(?<![\w.-])(?:\.threat-crew(?![\w.-])|\.claude/(?:\S{0,400}settings|[^\s/]*[*?\[{]))")
_CLAUDE_DIR_RE = re.compile(r"(?<![\w.-])\.claude/?(?![\w./*?\[{-])")
_SETTINGS_FILE_RE = re.compile(r"(?<![\w-])settings[^\s/]{0,100}\.json")
_GIT_LOOK_RE = re.compile(r"^git(?: --no-pager)?(?: -C [A-Za-z0-9_./~@+-]+)?(?: --no-pager)? (?:diff|status|show|log)"
                          r"((?: +[A-Za-z0-9_./~@+:^=-]+)*)\Z")
_GIT_LOOK_OPTION_RE = re.compile(r"^(?:--|-[0-9]+|-[npsbUw][0-9]*|--(?:cached|staged|stat|numstat|shortstat|summary|name-only|"
                                 r"name-status|oneline|short|branch|porcelain|patch|all|follow|graph|no-color|no-ext-diff|"
                                 r"no-textconv|(?:unified|max-count)=[0-9]+))\Z")


def git_look(cmd):
    """True for one plain git diff, status, show or log: no quotes, no second command, no
    redirection and no option that writes a file or starts a program (--output, --ext-diff)."""
    m = _GIT_LOOK_RE.match(cmd.strip())
    return bool(m) and all(_GIT_LOOK_OPTION_RE.match(a) for a in m.group(1).split() if a.startswith("-"))


def text_names_settings(cmd):
    t = flat(cmd)
    return bool(_SETTINGS_RE.search(t) or (_CLAUDE_DIR_RE.search(t) and _SETTINGS_FILE_RE.search(t)))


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


def brief_binding(text, agent_type):
    """(slug, lane) of an analyst's brief, lane "" without one, else Deny."""
    slug = one_case(text)
    lane, why = tc.lane_of(text)
    if why:
        raise Deny("dispatch", why)
    if lane and agent_type != tc.ANALYST_TYPES[0]:
        raise Deny("dispatch", "a lane runs on %s only; the lead (%s) gets no lane line" % tc.ANALYST_TYPES)
    return slug, lane or ""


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


def count_on_case(root, slug, lane):
    """One counted denial on the case, or on its lane. It is written down before
    the case state is locked: when that stays busy, or this call is cut off, the
    next one that gets the lock counts it."""
    key = case_key(root, slug)
    late = os.path.join(_dir("state"), "%s.late-%d-%d" % (key, os.getpid(), time.time_ns()))
    with open(late + ".tmp", "w", encoding="utf-8") as f:
        json.dump({"lane": lane or ""}, f)
    os.replace(late + ".tmp", late)
    try:
        with Locked(key, time_left()):
            load_case_state(key)
    except OSError:
        pass  # busy


def late_files(key):
    return [p for p in glob.glob(glob.escape(os.path.join(_dir("state"), key)) + ".late-*") if not p.endswith(".tmp")]


def load_case_state(key):
    """The case's state, with the denials written down for it added and saved. Call
    it with the case locked. Cut off between the two steps, it counts a denial twice
    rather than not at all."""
    cs = load(key)
    late = late_files(key)
    for p in late:
        try:
            with open(p, encoding="utf-8") as f:
                lane = json.load(f)["lane"]
        except (ValueError, KeyError, TypeError):
            lane = ""  # a denial all the same
        if lane:
            strikes = lane_strikes(cs)
            strikes[lane] = strikes.get(lane, 0) + 1
            cs["lane_strikes"] = strikes
        else:
            cs["strikes"] = int(cs.get("strikes") or 0) + 1
    if late:
        save(key, cs)
        for p in late:
            os.unlink(p)
    return cs


def lane_strikes(cs):
    return {str(k): int(v) for k, v in (cs.get("lane_strikes") or {}).items()}


def case_block(cs):
    """Why a case dispatches nothing more, "" when it may."""
    strikes, lanes = int(cs.get("strikes") or 0), lane_strikes(cs)
    out = sorted(n for n, v in lanes.items() if v >= STRIKES)
    if strikes >= STRIKES:
        return "%d counted guard denials" % strikes
    if len(out) >= LANE_LOCKOUTS:
        return "%d lanes locked out (%s)" % (len(out), ", ".join(out))
    if sum(lanes.values()) >= CASE_DENIALS:
        return "%d counted guard denials over its lanes" % sum(lanes.values())
    if strikes + sum(lanes.values()) >= CASE_DENIALS:
        return "%d counted guard denials over its lanes and other analysts" % (strikes + sum(lanes.values()))
    return ""


def register_lane(root, slug, lane, cs):
    """Adds a lane to the case state cs (True when it is new). Deny when it is
    locked out, one too many, or would write through a symlink."""
    if lane_strikes(cs).get(lane, 0) >= STRIKES:
        raise Deny("case-blocked", "lane %s of case %s is locked out after %d counted guard denials: tell the user, and "
                                   "have the lead record it as unresolved" % (lane, slug, STRIKES))
    try:
        top = tc.max_lanes(tc.load_config(root))
        on_disk, _ = tc.lane_files(os.path.join(root, "cases", slug))
    except ValueError as e:
        raise Deny("dispatch", "case %s: %s" % (slug, e))
    if os.path.islink(os.path.join(root, "cases", slug, tc.lane_file(lane))):
        raise Deny("dispatch", "case %s: %s is a symlink" % (slug, tc.lane_file(lane)))
    known = [str(n) for n in cs.get("lanes") or []]
    used = sorted(set(known) | set(on_disk))
    if lane not in used and len(used) >= top:
        raise Deny("dispatch", "case %s has its lanes already (%s): at most %d lanes in a case; dispatch one of these again. "
                               "Only the user makes room: clear-case in a terminal frees the names without a lane file "
                               "(python3 %s/bin/guard.py clear-case %s), and max_lanes in .threat-crew/config goes up to %d"
                   % (slug, ", ".join(used), top, tc.ROOT, slug, tc.LANES_CEILING))
    if lane in known:
        return False
    cs["lanes"] = sorted(set(known) | {lane})
    return True


def analyst_case(inp, state):
    """(root, slug, lane, case dir, read roots), binding the analyst once."""
    root = case_root(inp)
    if not root:
        raise Deny("infra", "no case repo here (.threat-crew/config missing in the project directory)")
    slug, lane = state.get("case"), state.get("lane")
    if not slug or lane is None:
        slug, lane = brief_binding(first_prompt(inp), str(inp.get("agent_type") or tc.ANALYST_TYPES[0]))
    meta, why = tc.load_case(root, slug)
    if meta is None:
        raise Deny("infra", "case %s: %s" % (slug, why))
    state["case"], state["lane"] = slug, lane
    case_dir = os.path.join(root, "cases", slug)
    roots = [case_dir]
    for r in meta.get("read_roots") or []:
        real = os.path.realpath(r) if isinstance(r, str) and r.startswith("/") else None
        if real and not in_store(real) and not contains_store(real):
            roots.append(real)
    return root, slug, lane, case_dir, roots


def check_lane_read(tool, real, case_dir, lane):
    """A lane keeps out of the other lanes' notes. An easy slip, so not counted."""
    p, lanes = norm(real), norm(os.path.join(os.path.realpath(case_dir), "lanes"))
    if p == norm(os.path.join(os.path.realpath(case_dir), tc.lane_file(lane))):
        return
    if tc.under(p, lanes) or (tool != "Read" and tc.under(lanes, p)):
        raise Deny("lane-read", "a lane reads no lane file but its own (%s) and searches no folder that holds lanes/: use "
                                "cases/<slug>/dumps/ or the part of the read root in your slice (this denial does not count)"
                   % tc.lane_file(lane), real)


def check_analyst_read(tool, ti, cwd, roots, case_dir, lane):
    def ok(real):
        return (any(tc.under(real, r) for r in roots) and not in_store(real)
                and not (tool in ("Grep", "Glob") and contains_store(real)))

    targets = []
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
        targets.append(os.path.realpath(v))
    if tool in ("Grep", "Glob") and not ti.get("path"):
        targets.append(os.path.realpath(cwd or os.getcwd()))
        if not ok(targets[-1]):
            raise Deny("read-scope", "%s needs path: your case folder (the default directory is outside it)" % tool,
                       "(no path)")
    for key in ("pattern", "glob") if tool == "Glob" else ("glob",):
        v = ti.get(key)
        if not isinstance(v, str):
            continue
        alts = glob_alternatives(v)
        if "\\" in v or alts is None or any(p.startswith(("/", "~")) or ".." in p for p in alts + [v]):
            raise Deny("read-scope", "%s %s must be relative, without '..' or backslashes" % (tool, key), v)
    for real in targets if lane else ():
        check_lane_read(tool, real, case_dir, lane)


def check_analyst_write(ti, case_dir, lane):
    v = ti.get("file_path")
    if not isinstance(v, str) or not v.startswith("/"):
        raise Deny("write-scope", "Write needs an absolute file_path in your case folder", v)
    own = " (your lane writes only %s)" % tc.lane_file(lane) if lane else ""
    if ".." in v.split("/"):
        raise Deny("write-scope", "Write outside your case folder: the path must not contain '..'" + own, v)
    if os.path.islink(v) or (lane and os.path.islink(os.path.join(case_dir, "lanes"))):
        raise Deny("write-scope", "Write target is a symlink" + own, v)
    real = os.path.realpath(v)
    if not tc.under(real, case_dir):
        raise Deny("write-scope", "Write outside your case folder" + own, v)
    rel = os.path.relpath(real, case_dir)
    if lane:
        if rel != tc.lane_file(lane):
            raise Deny("write-scope", "a lane writes only its own file, %s; the lead writes the deliverables"
                       % tc.lane_file(lane), v)
        return
    if not tc.analyst_file_ok(rel):
        raise Deny("write-scope", "you may write only report.md, iocs.json, notes.md, fix-brief.md, rules/<name>.yar and "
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
                    try:
                        analyst_case(inp, state)  # bound first, so that the denial counts on the case or the lane
                    except Deny:
                        pass
                    raise Deny("tool", "analysts use only Read, Grep, Glob and Write", tool)
                root, slug, lane, case_dir, roots = analyst_case(inp, state)
                if tool == "Write":
                    check_analyst_write(ti, case_dir, lane)
                else:
                    check_analyst_read(tool, ti, inp.get("cwd"), roots, case_dir, lane)
            except Deny as d:
                if d.rule in COUNTED:
                    state["strikes"] = int(state.get("strikes") or 0) + 1
                    if state.get("case") and case_root(inp):
                        count_on_case(case_root(inp), state["case"], state.get("lane"))
                    left = STRIKES - state["strikes"]
                    d.reason += (" (%d more denied call%s locks you out)" % (left, "" if left == 1 else "s")
                                 if left > 0 else " (you are now locked out: stop and report NEEDS-ANSWER)")
                raise
            finally:
                save(key, state)
    except OSError as e:
        raise Deny("infra", "guard state unavailable (%s); retry once, then report NEEDS-ANSWER" % type(e).__name__)


def user_list(inp, key):
    """The names a [threat-crew] key of the case repo's config lists."""
    root = case_root(inp)
    try:
        return tc.config_list((tc.load_config(root).get("threat-crew") or {}).get(key, "")) if root else []
    except ValueError:
        return []  # nothing is allowed by a config that cannot be read


def check_agent_type(inp, st):
    if st and st in user_list(inp, "agent_types"):
        return
    raise Deny("agent-type", "a threat-crew session dispatches only %s, %s and %s, always by name%s. Only the user allows "
                             "another type, by editing agent_types in .threat-crew/config"
               % (tc.ANALYST_TYPES + (tc.REVIEWER, " (%s is none of them)" % _clean(st, 60) if st else
                                      " (this call names no subagent_type)")), st)


def check_mcp(inp, tool, ti):
    listed = user_list(inp, "mcp_allow")
    if tool in MCP_RESOURCE_TOOLS:
        server = ti.get("server") if isinstance(ti.get("server"), str) else ""  # without one they ask every server
        listed_whole = False
    else:
        server = tool[len("mcp__"):].split("__", 1)[0]
        # a listed name that has "__" in it cannot be read off the tool name, so it is matched whole
        listed_whole = any("__" in s and tool.startswith("mcp__%s__" % s) for s in listed)
    if server and (server in listed or listed_whole):
        return
    raise Deny("mcp", "MCP server %s is not allowed in a threat-crew session (its tools may reach the network); only the "
                      "user allows one, by editing mcp_allow in .threat-crew/config" % (_clean(server, 60) or "(no name)"),
               tool)


def dispatch(inp, ti):
    st = ti.get("subagent_type")
    st = st if isinstance(st, str) else ""
    if st == tc.REVIEWER:
        if tc.active() and ti.get("model"):
            raise Deny("reviewer-model", "dispatch security-advisor:reviewer with no model parameter: its Mythos "
                                         "model is pinned, and a passed model overrides the pin")
        return
    if st not in tc.ANALYST_TYPES:
        if tc.active():
            check_agent_type(inp, st)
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
    slug, lane = brief_binding(str(ti.get("prompt") or ""), st)
    meta, why = tc.load_case(root, slug)
    if meta is None:
        raise Deny("dispatch", "case %s: %s" % (slug, why))
    key = case_key(root, slug)
    try:
        with Locked(key, time_left()):  # lanes sent in one message are checked at the same time: count one by one
            cs = load_case_state(key)
            why = case_block(cs)
            if why:
                raise Deny("case-blocked", "case %s has %s: report them to the user; only the user clears the block "
                                           "(python3 %s/bin/guard.py clear-case %s, in a terminal)"
                           % (slug, why, tc.ROOT, slug))
            # the last check: a dispatch denied above uses up no lane name
            new = (register_lane(root, slug, lane, cs) if lane else False) or "lanes" not in cs
            cs.setdefault("lanes", [])  # for the gate: a case dispatched here has a record, with or without lanes
            if new:
                save(key, cs)
    except OSError as e:
        raise Deny("infra", "guard state unavailable (%s); dispatch again" % type(e).__name__)


def check_command(cmd, act):
    """The text rules for a shell command, whichever tool runs it."""
    if text_names_store(cmd) and not strict_extract(cmd):
        if CANARY in cmd:
            raise Deny("canary", "canary denied: the store guard is live")
        raise Deny("store", "this command names the samples store: samples are read only by "
                            "python3 -I <threat-crew>/bin/extract.py and broker.py, by sha256", cmd)
    if not act:
        return
    t = flat(cmd)
    low = t.lower()
    if any(k in low for k in ("security_advisor_root=", "security_advisor_home=", "confirmations.jsonl",
                              "security_advisor_model=")):
        raise Deny("tamper", "this command touches security-advisor's review ledger or overrides", cmd)
    th = norm(os.path.realpath(tc.home()))
    if th in t or "/.claude/threat-crew" in t or "clear-case" in t:
        raise Deny("tamper", "this command touches threat-crew's audit log, state or case blocks (only the "
                             "user clears a block, in their own terminal)", cmd)
    if text_names_settings(cmd) and not git_look(cmd):
        raise Deny("settings", "this command names .threat-crew/ or .claude/settings*.json, which are for the user to edit. "
                               "To look, use Read, or git diff, status, show or log as one plain command", cmd)
    if not tc.truthy(os.environ.get("THREAT_CREW_WEB")):
        client = netrule.network_client(cmd)
        if client:
            deny_network("this command runs a network client (%s)" % client, cmd, client in netrule.HUBS)


def deny_network(what, detail, hub=False):
    raise Deny("network", "%s: a threat-crew session works without the network (CVP containment)%s; never send samples, "
                          "hashes or private IOCs to third-party services. Only the user lifts this, with "
                          "THREAT_CREW_WEB=on"
               % (what, "; gh and glab run only as repo view and as auth status with no option but --hostname" if hub
                  else ""), detail)


def main_session(inp, tool, ti):
    cwd = inp.get("cwd")
    act = tc.active()
    if tool == "Bash" or isinstance(ti.get("command"), str):
        check_command(str(ti.get("command") or ""), act)
    if tool == "Bash":
        return
    if tool == "Monitor":
        if act and ti.get("ws") is not None and not tc.truthy(os.environ.get("THREAT_CREW_WEB")):
            deny_network("a Monitor WebSocket is a network client", "ws")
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
    if act and (tool.startswith("mcp__") or tool in MCP_RESOURCE_TOOLS):
        check_mcp(inp, tool, ti)
    if act and tool == "Workflow":
        raise Deny("agent-type", "the Workflow tool starts agents this guard cannot check: dispatch threat-crew analysts "
                                 "with the Agent tool instead")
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

KNOWN_TOOLS = CORE_TOOLS + DISPATCH_TOOLS + WEB_TOOLS + MCP_RESOURCE_TOOLS + (
    "PowerShell", "REPL", "TaskStop", "SendMessage", "Skill", "Workflow")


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
    key = case_key(root, argv[0])
    try:
        on_disk, _ = tc.lane_files(os.path.join(root, "cases", argv[0]))
    except ValueError as e:
        sys.stderr.write("cases/%s: %s\n" % (argv[0], e))
        return 2
    with Locked(key):
        try:
            named = [str(n) for n in load(key).get("lanes") or []]
        except (OSError, ValueError, TypeError):
            named = []  # unreadable: the lane files in the case still count
        freed = [n for n in named if n not in on_disk]
        late = late_files(key)
        save(key, {"strikes": 0, "lane_strikes": {}, "lanes": [n for n in named if n in on_disk], "cleared": tc.now_iso()})
        for p in late:
            os.unlink(p)
    print("case %s: dispatch block cleared%s" % (argv[0], "; lane names freed, as they have no lane file: %s"
                                                 % ", ".join(freed) if freed else ""))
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
