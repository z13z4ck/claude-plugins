#!/usr/bin/env python3
"""Enforcement hooks for the fable-advisor plugin.

Claude Code decides on its own when to delegate to the advisor agent by reading
the agent's description. That is real but not guaranteed. These hooks make
consultation near-mandatory, and they survive context compaction because the
policy is re-injected on every SessionStart. As a fallback for sessions where
the hooks do not run, the first startup on a device also writes a short
advisor-policy block into the user-level CLAUDE.md (once; a block the user
deletes is never re-added; FABLE_ADVISOR_CLAUDE_MD=off opts out).

  session-start  SessionStart: inject the advisor policy (startup, resume,
                 clear, compact) plus a one-line usage tally on resume/compact;
                 on startup, write the CLAUDE.md block once per device
  prompt         UserPromptSubmit: recognise decision / planning / stalled-fix /
                 review prompts and state that the policy applies to this turn
  plan-gate      PreToolUse ExitPlanMode: deny until the plan was sent to the
                 advisor in this planning episode and, for an async dispatch,
                 its verdict is back (releases after two denials, never while
                 a verdict is pending; a cancelled or expired consult is none)
  pre-agent      PreToolUse Agent|Task: deny an enforced worker's background
                 dispatch (run_in_background), whose completion notice went to
                 the parent session on an earlier build and left the worker
                 waiting for good
  post-tool      PostToolUse Edit|Write|MultiEdit|NotebookEdit|Bash: nudge each
                 time another N distinct files were edited since the last
                 consultation; PostToolUse Agent|Task: record a consultation
                 (and, when it returned async_launched, a pending entry);
                 PostToolUse TaskStop: close a stopped advisor's pending entry
  stop-audit     Stop: hold the turn once when it edited >= N files with no
                 consultation, asking for a verification review of the change set
  subagent-start SubagentStart: inject a worker policy into enforced subagent
                 types (feature-crew:feature-builder,
                 feature-crew:feature-builder-sonnet,
                 feature-crew:feature-builder-deep and their -code
                 variants by default)
  subagent-stop  SubagentStop: mark an advisor run done (closes its pending
                 entry); hold an enforced worker while its consultation's verdict
                 is out (a final `WAITING-ADVISOR <agentId>` line passes), and
                 once per real prompt when it edited >= N files since its last
                 consultation, asking for a review first
  status         plain-text summary for /fable-advisor:status
  claude-md      claude-md [install|remove|status] for /fable-advisor:claude-md

Subagents. Claude Code reports a subagent's tool calls with the parent's
session_id and transcript_path plus agent_id/agent_type; the subagent's own
transcript is <transcript minus .jsonl>/subagents/agent-<id>.jsonl, every row
marked isSidechain. Four cases:
  - enforced worker types (FABLE_ADVISOR_SUBAGENTS): their own state file and
    transcript, their own edit tally (no nudge since 1.10.3) and end-of-run hold; never counted for the
    parent, whose own checks (e.g. feature-crew's orchestrator) stay separate
  - the advisor itself, silent agent types (FABLE_ADVISOR_SILENT_AGENTS, 1.20.0;
    a type in both lists is silent), and legacy builds that passed the
    subagent transcript as transcript_path: silent
  - every other subagent (general-purpose, Explore, ...): counted for the
    parent, as before, since it works in the parent's tree

Every hook reads the session transcript (JSONL) as ground truth, so counts
cannot drift from what actually happened. But the transcript is flushed lazily
and can lag the tool calls by several entries mid-turn, so the PostToolUse hook
also records what it sees (files edited, consultations dispatched) in a small
per-session state file, and every gate accepts either source. Every hook fails
open: an unexpected error exits 0 with no output and a line in events.log.

Configuration (environment variables, e.g. via settings.json "env"):
  FABLE_ADVISOR_ENFORCE         full (default) | nudge | off
                                nudge = context injection only: no denies, no holds
                                (except pre-agent, which prevents a hang rather
                                than a skipped consultation; only off disables it)
  FABLE_ADVISOR_FILE_THRESHOLD  distinct files that trigger edit-watch / stop-audit (4)
  FABLE_ADVISOR_PLAN_GATE       0 disables the ExitPlanMode gate; unset, it is skipped on a
                                Fable or Mythos session (1 keeps it on there)
  FABLE_ADVISOR_EDIT_WATCH      1 forces the main-session edit-count nudge on, 0 off; default
                                on unless mode is full with the stop audit and prompt
                                nudges on (the edit tally is kept either way)
  FABLE_ADVISOR_STOP_AUDIT      0 disables the end-of-turn hold; unset, it is skipped on a
                                Fable or Mythos session (1 keeps it on there)
  FABLE_ADVISOR_PROMPT_NUDGE    0 disables per-prompt nudges; unset, a Fable or Mythos session
                                in full mode gets no decision or plan nudge (1 keeps them)
  FABLE_ADVISOR_SUBAGENTS       comma list of enforced subagent types
                                (feature-crew:feature-builder,
                                feature-crew:feature-builder-sonnet,
                                feature-crew:feature-builder-deep and the
                                same three with -code); none disables
  FABLE_ADVISOR_SILENT_AGENTS   comma list of subagent types left alone, matched exactly
                                (threat-crew:analyst,threat-crew:analyst-deep); none disables
  FABLE_ADVISOR_SUBAGENT_STOP   0 disables the worker end-of-run hold
  FABLE_ADVISOR_CLAUDE_MD       0 stops the automatic user CLAUDE.md block
  FABLE_ADVISOR_HOME            state + events.log dir (~/.claude/fable-advisor)
"""
import calendar
import glob
import json
import os
import posixpath
import re
import shlex
import subprocess
import sys
import tempfile
import time

ADVISOR = "fable-advisor:advisor"
# security-advisor's reviewer (pinned to Mythos) takes security code review and
# vulnerability analysis; a dispatch to it counts as a consultation here, so a
# security task is not asked for a second review on Fable.
SECURITY_REVIEWER = "security-advisor:reviewer"
CONSULT_AGENTS = (ADVISOR, SECURITY_REVIEWER)
DISPATCH_TOOLS = {"Agent", "Task"}
EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
STATE_MAX_AGE = 7 * 86400
DEFAULT_WORKERS = ("feature-crew:feature-builder,feature-crew:feature-builder-sonnet,"
                   "feature-crew:feature-builder-deep,feature-crew:feature-builder-code,"
                   "feature-crew:feature-builder-sonnet-code,feature-crew:feature-builder-deep-code")
# Subagent types fable-advisor leaves alone entirely (1.20.0): no worker policy, no
# holds, no nudges, and their edits and dispatches count for nobody. threat-crew's
# analysts are reviewed by security-advisor's Mythos reviewer at the orchestrator.
DEFAULT_SILENT = "threat-crew:analyst,threat-crew:analyst-deep"
# An async (launched) consultation whose verdict is not back after this long
# no longer holds a gate: the advisor died without a SubagentStop, or its
# stop was missed.
PENDING_MAX_AGE = 30 * 60
# Holds per pending consult before a worker's stop goes through anyway: a worker
# that keeps reporting instead of ending with WAITING-ADVISOR spends a turn on
# each, and the orchestrator reviews a report that has no verdict itself.
WAIT_HOLD_CAP = 3

DISPATCH = (
    'dispatch the fable-advisor:advisor agent (Agent tool, subagent_type '
    '"fable-advisor:advisor", model "fable")'
)

# The one wait mechanism, word for word as feature-crew's -code workers carry
# it. Live on 2.1.341 a subagent's result only ever arrived as a
# task-notification that woke the session or worker, never through Poll.
ASYNC_WAIT = (
    "Agent dispatches return async_launched: the advisor's verdict arrives later as a task-notification "
    "that wakes you. Do not poll or sleep for it. If you need the verdict before going on, end your turn "
    "with the single line `WAITING-ADVISOR <agentId>` and continue when the notification arrives."
)
ASYNC_RULE = ASYNC_WAIT + (" Never report DONE or NEEDS-ANSWER, or act on a consultation, before its "
                           "verdict arrives.")
WAIT_DENIAL = "The advisor's verdict has not arrived"  # opens the plan gate's wait denial

# Short form of session policy rule 2, reused wherever a hook asks for the advisor's reply to be relayed.
RELAY = "quote the advisor's MODEL, VERDICT and RISKS lines to the user word for word in a block quote (policy rule 2)"

# --- configuration ----------------------------------------------------------


def _msys_to_win(p, nt=None):
    """Git Bash hands native Windows Python MSYS paths (/c/Users/x) that it
    cannot open: map /<drive>/... to <drive>:/... on Windows (nt=None means
    "this OS"; tests force it). Anything else is returned unchanged."""
    if not p or not (os.name == "nt" if nt is None else nt):
        return p
    m = re.match(r"^/([A-Za-z])(/|$)", p)
    if m:
        return m.group(1).upper() + ":/" + p[m.end():]
    return p


def _config_dir():
    return _msys_to_win(os.environ.get("CLAUDE_CONFIG_DIR")) or os.path.expanduser("~/.claude")


def _flag(name, default=True):
    v = os.environ.get(name)
    if v is None or v.strip() == "":
        return default
    return v.strip().lower() not in ("0", "false", "no", "off")


def _type_list(raw):
    """Comma-separated agent types; none, off or 0 (or an empty value) means none."""
    return [w.strip() for w in raw.split(",")
            if w.strip() and w.strip().lower() not in ("none", "off", "0")]


class Config:
    def __init__(self):
        mode = (os.environ.get("FABLE_ADVISOR_ENFORCE") or "full").strip().lower()
        self.mode = mode if mode in ("full", "nudge", "off") else "full"
        try:
            self.threshold = max(1, int(os.environ.get("FABLE_ADVISOR_FILE_THRESHOLD") or 4))
        except ValueError:
            self.threshold = 4
        self.plan_gate = _flag("FABLE_ADVISOR_PLAN_GATE")
        self.stop_audit = _flag("FABLE_ADVISOR_STOP_AUDIT")
        self.prompt_nudge = _flag("FABLE_ADVISOR_PROMPT_NUDGE")
        # The main-session edit nudge: off by default where the stop audit holds the turn (1.15.0).
        # shortcut: the audit counts one turn and edits spread over turns surface only in the next
        # prompt's pending-edits line, so without prompt nudges the edit nudge stays on; count across
        # turns in the audit if that line proves too late.
        self.edit_watch = _flag("FABLE_ADVISOR_EDIT_WATCH",
                                not (self.mode == "full" and self.stop_audit and self.prompt_nudge))
        self.subagent_stop = _flag("FABLE_ADVISOR_SUBAGENT_STOP")
        self.claude_md = _flag("FABLE_ADVISOR_CLAUDE_MD")
        raw = os.environ.get("FABLE_ADVISOR_SUBAGENTS")
        if raw is None:
            raw = DEFAULT_WORKERS
        self.workers = _type_list(raw)
        raw = os.environ.get("FABLE_ADVISOR_SILENT_AGENTS")
        self.silent = _type_list(DEFAULT_SILENT if raw is None else raw)
        self.home = _msys_to_win(os.environ.get("FABLE_ADVISOR_HOME")) or os.path.join(
            _config_dir(), "fable-advisor")

    def describe(self, tp=None, generic=True):
        """tp: the session transcript when known; None (SessionStart startup) keeps a generic note."""
        if self.mode == "off":
            return "off"
        def gate(on, text, env):
            if not on:
                return "off"
            if tp is None:
                explicit = _flag(env, False)
                return text if explicit or not generic else text + " (skipped on Fable/Mythos sessions)"
            return "skipped for this session (Fable/Mythos)" if _same_tier_session(tp, env) else text
        nudges = "on" if self.prompt_nudge else "off"
        if self.prompt_nudge and self.mode == "full" and not _flag("FABLE_ADVISOR_PROMPT_NUDGE", False):
            if tp is None:
                nudges += " (no decision or plan nudge on Fable/Mythos sessions)" if generic else ""
            elif _same_tier_session(tp, "FABLE_ADVISOR_PROMPT_NUDGE"):
                nudges += " for stalled fixes and reviews only (Fable/Mythos)"
        layers = [
            "plan gate " + gate(self.plan_gate and self.mode == "full", "on", "FABLE_ADVISOR_PLAN_GATE"),
            "edit watch " + ("on at %d files" % self.threshold if self.edit_watch else "off"),
            "stop audit " + gate(self.stop_audit and self.mode == "full", "on at %d files" % self.threshold, "FABLE_ADVISOR_STOP_AUDIT"),
            "prompt nudges " + nudges,
            "workers " + (", ".join(self.workers) if self.workers else "off"),
            # On in nudge mode too: it prevents a stalled worker, not a skipped consultation.
            "background gate " + ("on" if self.workers else "off"),
        ]
        return "%s (%s)" % (self.mode, ", ".join(layers))


CFG = Config()

# --- state + log ------------------------------------------------------------


def _ensure_home():
    try:
        os.makedirs(os.path.join(CFG.home, "state"), exist_ok=True)
    except OSError:
        pass


def log(event, sid="", **kv):
    _ensure_home()
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    detail = " ".join("%s=%s" % (k, str(v).replace("\n", " ")) for k, v in kv.items())
    try:
        with open(os.path.join(CFG.home, "events.log"), "a") as f:
            f.write("%s sid=%s event=%s %s\n" % (ts, (sid or "-")[:8], event, detail))
    except OSError:
        pass


def _state_path(sid):
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", sid or "unknown")
    return os.path.join(CFG.home, "state", safe + ".json")


def load_state(sid):
    try:
        with open(_state_path(sid)) as f:
            return json.load(f) or {}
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


def record_consult(sid, tool_use_id=None, note="", agent=""):
    """Remember that the advisor was dispatched, for gates that run before the
    transcript has caught up. Also resets the edit-watch tally."""
    state = load_state(sid)
    state["last_consult_ts"] = time.time()
    state["last_consult_id"] = tool_use_id
    state["consults"] = int(state.get("consults") or 0) + 1
    state["edit_watch"] = {"boundary": "consult", "consult_id": tool_use_id, "bucket": 0, "seen": []}
    save_state(sid, state)
    if agent:
        log("consult-recorded", sid, note=note, agent=agent)
    else:
        log("consult-recorded", sid, note=note)


def remember_turn_edit(state, prompt_id, files):
    """Per-turn memory of edited files, keyed by the prompt that started the turn."""
    te = state.get("turn_edits") or {}
    if te.get("prompt_id") != prompt_id or not isinstance(te.get("files"), list):
        te = {"prompt_id": prompt_id, "files": []}
    for fp in files:
        if fp not in te["files"]:
            te["files"].append(fp)
    te["files"] = te["files"][-500:]
    state["turn_edits"] = te
    return te["files"]


def state_consult_after(state, epoch):
    """True when state remembers a consultation newer than `epoch` (or any
    consultation, when the reference moment is unknown)."""
    lc = state.get("last_consult_ts")
    if not isinstance(lc, (int, float)):
        return False
    return epoch is None or lc > epoch


def _aid(agent_id):
    aid = str(agent_id)
    return aid[6:] if aid.startswith("agent-") else aid  # as Scope._derive


# Pending entries and done markers are files of their own, one per agent id,
# keyed by session (not by scope, so a TaskStop from any scope finds them):
# state writes are unlocked load-then-save, and parallel hooks (a Code Mode
# Promise.all of dispatches, the advisor's SubagentStop) must never share one.
def _done_key(sid, agent_id):
    return "%s.done.%s" % (sid, _aid(agent_id))


def _pending_key(sid, agent_id):
    return "%s.pending.%s" % (sid, _aid(agent_id))


def _waits_key(sid, agent_id):
    # Only the dispatching worker's own SubagentStop writes it, one stop at a time.
    return "%s.waits.%s" % (sid, _aid(agent_id))


def mark_done(sid, agent_id, how):
    save_state(_done_key(sid, agent_id), {"ts": time.time(), "how": how})


def consult_status(sid, key, since=None):
    """Async consultations dispatched from scope `key` (the session id, or a
    worker's sid--agent_id). Returns (waiting, void, finished): waiting =
    agentIds with no done marker, younger than PENDING_MAX_AGE and, when
    `since` is given, launched after it; void = {"cancelled"|"expired":
    [tool_use_id, ...]} for ones stopped by TaskStop or past PENDING_MAX_AGE
    with no verdict, which count as no consultation at all ("-" when the id is
    unknown); finished = agentIds whose verdict came back."""
    now = time.time()
    waiting, void, finished = [], {}, []
    prefix = _state_path(_pending_key(sid, ""))[:-len(".json")]
    for path in sorted(glob.glob(glob.escape(prefix) + "*.json")):
        try:
            with open(path) as f:
                p = json.load(f)
        except (OSError, ValueError):
            continue
        aid, ts = (p.get("agentId"), p.get("ts")) if isinstance(p, dict) else (None, None)
        if not aid or p.get("key") != key or not isinstance(ts, (int, float)):
            continue
        done = load_state(_done_key(sid, aid))
        why = "cancelled" if done.get("how") == "cancelled" else \
            "expired" if not done and now - ts > PENDING_MAX_AGE else None
        if why:
            void.setdefault(why, []).append(str(p.get("tool_use_id") or "-"))
        elif done:
            finished.append(str(aid))
        elif since is None or ts > since:
            waiting.append(str(aid))
    return waiting, void, finished


def drop_void(scan, void, sid, gate):
    """Forget cancelled or expired dispatches in `scan`, and log them."""
    for ids in void.values():
        for tid in ids:
            scan.drop(tid)
    if void:
        log("consult-void", sid, gate=gate, **{k: ",".join(v) for k, v in sorted(void.items())})


def ends_waiting(text):
    """True when a message's last non-empty line is `WAITING-ADVISOR <agentId>`."""
    lines = [ln.strip().strip("`").strip() for ln in str(text or "").splitlines()]
    lines = [ln for ln in lines if ln]
    return bool(lines) and lines[-1].startswith("WAITING-ADVISOR")


def reap_state():
    now = time.time()
    for p in glob.glob(os.path.join(CFG.home, "state", "*.json")):
        try:
            if now - os.path.getmtime(p) > STATE_MAX_AGE:
                os.remove(p)
        except OSError:
            pass


# --- transcript -------------------------------------------------------------


def is_subagent(path):
    return bool(path) and ("/subagents/" in path or os.sep + "subagents" + os.sep in path)


def _listed(agent_type, names):
    """Plugin agents arrive plugin-scoped (feature-crew:feature-builder); the
    bare name matches too, in case a build reports only the frontmatter name."""
    t = str(agent_type or "")
    if not t or t == ADVISOR:
        return False
    for w in names:
        if t == w or t.split(":")[-1] == w.split(":")[-1]:
            return True
    return False


def enforced(agent_type):
    """True for subagent types listed in FABLE_ADVISOR_SUBAGENTS."""
    return _listed(agent_type, CFG.workers)


def silenced(agent_type):
    """True for subagent types listed in FABLE_ADVISOR_SILENT_AGENTS, matched
    exactly: unlike the workers list a match removes scrutiny, so a bare
    'analyst' (another plugin's, or the user's own) is not silenced by
    threat-crew:analyst. List a bare name bare to silence it."""
    t = str(agent_type or "")
    return bool(t) and t != ADVISOR and t in CFG.silent


class Scope:
    """Who a hook call belongs to: the main session, an in-tree subagent whose
    work counts for the parent ("inherit"), an enforced worker with its own
    tally ("worker"), or nobody ("silent")."""

    def __init__(self, inp):
        self.sid = inp.get("session_id", "")
        self.agent_id = str(inp.get("agent_id") or "")
        self.agent_type = str(inp.get("agent_type") or "")
        tp = inp.get("transcript_path")
        self.transcript = tp
        self.key = self.sid
        self.sidechain = False
        if is_subagent(tp):
            self.kind = "silent"  # legacy builds: transcript_path was the subagent's own
        elif not self.agent_id:
            self.kind = "main"
        elif self.agent_type == ADVISOR or silenced(self.agent_type):
            self.kind = "silent"  # a silent type wins over the workers list
        elif enforced(self.agent_type):
            self.kind = "worker"
            self.key = "%s--%s" % (self.sid, self.agent_id)
            self.sidechain = True
            self.transcript = inp.get("agent_transcript_path") or self._derive(tp)
        else:
            self.kind = "inherit"

    def _derive(self, tp):
        if not tp:
            return None
        aid = self.agent_id[6:] if self.agent_id.startswith("agent-") else self.agent_id
        root = tp[:-6] if tp.endswith(".jsonl") else tp
        return os.path.join(root, "subagents", "agent-%s.jsonl" % aid)


# Sessions in bypass-permissions mode are steered to edit through Bash (heredocs,
# sed -i, tee) rather than the Edit/Write tools, so those writes must count too.
# Tokenised with shlex in non-POSIX mode so quoted strings keep their quotes and
# a ">" inside "..." can never be mistaken for a redirect. Conservative: only
# unambiguous write targets, never temp or device paths, never option-looking
# or numeric tokens. Anything unparseable yields nothing (a missed edit is the
# cheap failure; a phantom file is the expensive one).
_RE_HEREDOC = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?([^\n]*)\n.*?\n\1(?=\n|$)", re.S)
_RE_REDIRECT_TOKEN = re.compile(r"^(>>|>\||&>>|&>|>)(.+)$")
_SKIP_WRITE_PREFIXES = ("/dev/", "/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", "$", "&", "=")
_REDIRECT_OPS = (">", ">>", "&>", "&>>", ">|")
_PUNCT_CHARS = set("();<>|&")
_UNKNOWN_DIR = object()
_CMD_PREFIX_WORDS = {"then", "do", "else", "elif", "{", "!", "time"}


def _is_punct(tok):
    return bool(tok) and all(c in _PUNCT_CHARS for c in tok)


def _unquote(tok):
    if len(tok) >= 2 and tok[0] == tok[-1] and tok[0] in "\"'":
        return tok[1:-1]
    return tok


def _norm_path(p, nt=None):
    """Comparable form of a path. On Windows the same file arrives as
    C:\\Users\\x, C:/Users/x or (from Git Bash) /c/Users/x, in any case."""
    if not (os.name == "nt" if nt is None else nt):
        return p
    return _msys_to_win(p.replace("\\", "/"), nt=True).lower()


def _in_git_dir(p):
    """True when a path has a `.git` directory segment (repo/.git/..., a
    worktree's .git/worktrees/<id>/crew-verify.log). Only the exact segment
    counts: `.gitignore`, `.github/` and `foo.git/` are ordinary files."""
    parts = posixpath.normpath(p.replace("\\", "/")).split("/")
    return ".git" in parts[:-1]


# The directory the hook's session runs in (hook input "cwd"); main() sets it.
# Used only to ask git where this repository's git dir lives.
_SESSION_CWD = None
_GIT_DIRS = None  # per-process cache: tuple of normalised git dirs, or ()
_IN_GIT_DIR_MEMO = {}  # per-process: path -> bool (Scan re-checks every row)


def _session_git_dirs():
    """The session repository's git dir and common git dir, absolute and
    normalised, so a git dir without a `.git` segment (`repo.git/worktrees/
    <id>`, a bare repo, `--separate-git-dir`) is recognised too. Asked of git
    once per hook process; any failure (no git, not a repo, a bare-repo root
    with no work tree, timeout) yields () and leaves only the `.git`-segment
    rule, i.e. the old behaviour. A git dir that equals or contains the work
    tree (a bare clone with `git worktree add` inside it) is dropped, so it can
    never hide the project's own files."""
    global _GIT_DIRS
    if _GIT_DIRS is not None:
        return _GIT_DIRS
    _GIT_DIRS = ()
    cwd = _SESSION_CWD or os.getcwd()
    try:
        out = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel", "--absolute-git-dir",
             "--git-common-dir"],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=3)
        lines = [ln.strip() for ln in out.stdout.splitlines()]
        if out.returncode != 0 or len(lines) < 3 or not all(lines[:3]):
            return _GIT_DIRS

        def norm(x):
            if not os.path.isabs(x):
                x = os.path.join(cwd, x)  # --git-common-dir may be relative
            return _norm_path(os.path.realpath(x)).replace("\\", "/").rstrip("/")

        top = norm(lines[0])
        dirs = []
        for line in lines[1:3]:
            d = norm(line)
            if not d or d in dirs or top == d or top.startswith(d + "/"):
                continue  # a git dir holding the work tree must not hide it
            dirs.append(d)
        _GIT_DIRS = tuple(dirs)
    except Exception:
        _GIT_DIRS = ()
    return _GIT_DIRS


def _in_session_git_dir(p):
    """True when a path lies inside the session repository's git dir or
    common git dir (see _session_git_dirs). Relative paths are resolved
    against the session directory first."""
    dirs = _session_git_dirs()
    if not dirs:
        return False
    hit = _IN_GIT_DIR_MEMO.get(p)
    if hit is not None:
        return hit
    q = _msys_to_win(p)
    if not os.path.isabs(q) and not re.match(r"^[A-Za-z]:[/\\]", q):
        q = os.path.join(_SESSION_CWD or os.getcwd(), q)
    q = _norm_path(os.path.realpath(q)).replace("\\", "/")  # git reports resolved paths
    hit = any(q == d or q.startswith(d + "/") for d in dirs)
    _IN_GIT_DIR_MEMO[p] = hit
    return hit


def counts_as_edit(fp):
    """Project edits only: not temp/device paths, not anything inside a .git
    directory or the session repository's own git dir (git internals, and the
    verify logs and review diffs workers write there to keep them out of the
    tree), not Claude's own plan files or memory notes (which live under the
    config dir and are written as a matter of course during ordinary work)."""
    if not fp or fp.startswith(_SKIP_WRITE_PREFIXES):
        return False
    p = _norm_path(fp)
    if _in_git_dir(p):
        return False
    cfg = _norm_path(_config_dir()).rstrip("/") + "/"
    if p.startswith(cfg + "plans/") or p.startswith(cfg + "projects/"):
        return False
    if os.name == "nt":
        tmp = _norm_path(tempfile.gettempdir()).rstrip("/") + "/"
        if p.startswith(tmp):
            return False
    if _in_session_git_dir(fp):  # last: the only check that may touch the disk
        return False
    return True


def _drop_gitignored(files, key):
    """Files git ignores (scratch notes, .env, build output) are not project
    edits. Asked per parent directory, so a nested worktree answers for itself
    (never from the session cwd: the repo may ignore .claude/worktrees/).
    Without --no-index a tracked file that matches a pattern still counts. Any
    failure (no git, not a repo, missing dir, timeout) keeps the files.
    The gates call it only once a raw count reaches a threshold (the resume
    tally and status at any count), since it asks git; the
    whole call starts no new git call after 6 s, so it ends within about 9 s
    (hook time limits are 15-30 s). Answers are kept per scope in a state
    file of their own (not the main state, which parallel hooks load and save
    unlocked: a lost race here only costs a re-ask), so git is asked only
    about files not yet classified in this session."""
    ckey = (key or "unknown") + ".gitignored"  # as _state_path names a missing sid
    # shortcut: answers last the session, so a .gitignore change (or a new repo) mid-session
    # counts from the next session; re-ask on a .gitignore edit if that ever matters.
    known = load_state(ckey)  # path -> ignored
    by_dir = {}
    for f in files:
        q = _msys_to_win(f)
        if f not in known and os.path.isabs(q):  # shortcut: relative paths always count; resolve them if they ever matter
            by_dir.setdefault(os.path.dirname(q), []).append((f, os.path.basename(q)))
    n = len(known)
    deadline = time.time() + 6
    for d, items in by_dir.items():
        if time.time() > deadline:
            break  # the rest count, as on any other failure, and are asked again next time
        try:
            out = subprocess.run(
                ["git", "-C", d, "check-ignore", "--stdin", "-z"],
                input="".join(b + "\0" for _, b in items), capture_output=True, text=True,
                encoding="utf-8", errors="replace", timeout=3)
        except Exception:
            continue  # no git, or a timeout: not remembered, so asked again next time
        # 0: some ignored; 1: none ignored; 128: not a repo or no such dir, so they count
        hit = set(out.stdout.split("\0")) if out.returncode == 0 else set()
        known.update((f, b in hit) for f, b in items)
    if len(known) > n:
        save_state(ckey, known)
    return [f for f in files if not known.get(f)]


def _plausible_write_target(t):
    if not t or t.startswith(_SKIP_WRITE_PREFIXES) or t.endswith("/"):
        return False
    if t.startswith("-") or t in (".", "..", "~"):
        return False
    if any(ch in t for ch in "\"'`$<>|&;(){}"):
        return False
    if re.fullmatch(r"[0-9]+", t):
        return False
    return True


def _shell_tokens(command):
    lex = shlex.shlex(command, posix=False, punctuation_chars=True)
    lex.whitespace_split = True
    toks = []
    for tok in lex:
        # Older Pythons do not split ">file" at the punctuation boundary.
        m = _RE_REDIRECT_TOKEN.match(tok)
        if m and not _is_punct(tok):
            toks.append(m.group(1))
            toks.append(m.group(2))
        else:
            toks.append(tok)
    return toks


def _sed_inplace_files(toks, i):
    """Forward-parse one sed invocation starting after the 'sed' token.
    Returns (index after the invocation, files) with files empty unless -i."""
    n = len(toks)
    inplace = False
    script_seen = False
    files = []
    while i < n:
        t = toks[i]
        if _is_punct(t):
            break
        if t.startswith("--"):
            if t.startswith("--in-place"):
                inplace = True
            elif t in ("--expression", "--file"):
                script_seen = True
                i += 1
            elif t.startswith("--expression=") or t.startswith("--file="):
                script_seen = True
            i += 1
            continue
        if t.startswith("-") and len(t) > 1:
            flags = t[1:]
            if "i" in flags:
                inplace = True
            if "e" in flags or "f" in flags:
                script_seen = True
                if flags.endswith("e") or flags.endswith("f"):
                    i += 2  # the script / script file is the next token
                    continue
            if flags.endswith("i") and i + 1 < n and _unquote(toks[i + 1]) == "":
                i += 2  # BSD sed: -i '' (empty backup suffix)
                continue
            i += 1
            continue
        if not script_seen:
            script_seen = True  # first bare token is the script
            i += 1
            continue
        files.append(t)
        i += 1
    return i, (files if inplace else [])


def bash_write_targets(command, cwd=None):
    """Files a shell command overwrites or appends to. Best effort. With `cwd`
    (the directory the command ran in), relative targets come back absolute,
    so a file written by Bash and by the Edit tool counts once."""
    if not command or not isinstance(command, str):
        return []
    # Blank heredoc bodies but keep the rest of the "<<" line: "cat <<'EOF' > f" redirects.
    cmd = _RE_HEREDOC.sub(lambda m: "<<HEREDOC" + m.group(2), command)
    # A newline ends a command just like ";" (shlex would treat it as plain
    # whitespace and miss a `cd` on its own line); a quoted newline stays
    # inside its quoted token either way.
    cmd = cmd.replace("\\\n", " ").replace("\n", " ; ")
    try:
        toks = _shell_tokens(cmd)
    except ValueError:
        return []
    found = []
    # Effective directory after `cd`/`pushd`: None = the session's own (relative
    # targets stay relative, as before), a path = known, UNKNOWN = a cd we cannot
    # resolve ($VAR, -, ...), whose relative targets are skipped rather than
    # guessed into the project.
    state = {"dir": os.path.normpath(cwd) if cwd and os.path.isabs(cwd) else None}

    def add(tok):
        t = _unquote(tok)
        if not _plausible_write_target(t):
            return
        if not os.path.isabs(t) and not t.startswith("~"):
            d = state["dir"]
            if d is _UNKNOWN_DIR:
                return
            if d is not None:
                t = os.path.normpath(os.path.join(d, t))
                if not _plausible_write_target(t):
                    return
        if counts_as_edit(t) and t not in found:
            found.append(t)

    def cd(arg):
        a = _unquote(arg) if arg is not None else ""
        if not a or a == "-" or any(ch in a for ch in "$`*?"):
            state["dir"] = _UNKNOWN_DIR
            return
        a = os.path.expanduser(a)
        d = state["dir"]
        if os.path.isabs(a):
            state["dir"] = os.path.normpath(a)
        elif d is _UNKNOWN_DIR:
            return
        else:
            state["dir"] = os.path.normpath(os.path.join(d, a)) if d else os.path.normpath(a)

    stack = []  # a `cd` inside ( ... ) ends with the subshell
    i, n = 0, len(toks)
    while i < n:
        t = toks[i]
        if _is_punct(t):
            stack.extend([state["dir"]] * t.count("("))
            for _ in range(t.count(")")):
                if stack:
                    state["dir"] = stack.pop()
        at_cmd = i == 0 or _is_punct(toks[i - 1]) or toks[i - 1] in _CMD_PREFIX_WORDS
        if at_cmd and t == "popd":
            state["dir"] = _UNKNOWN_DIR
            i += 1
            continue
        if at_cmd and t in ("cd", "pushd"):
            arg = toks[i + 1] if i + 1 < n and not _is_punct(toks[i + 1]) else None
            if arg is not None and arg.startswith("-") and arg != "-":
                arg = toks[i + 2] if i + 2 < n and not _is_punct(toks[i + 2]) else None  # cd -P dir
            cd(arg)
            i += 1
            continue
        if t in _REDIRECT_OPS:
            if i + 1 < n and not _is_punct(toks[i + 1]):
                add(toks[i + 1])
            i += 2
            continue
        if t == "tee":
            j = i + 1
            while j < n and not _is_punct(toks[j]):
                if not toks[j].startswith("-"):
                    add(toks[j])
                j += 1
            i = j
            continue
        if t == "sed":
            i, files = _sed_inplace_files(toks, i + 1)
            for f in files:
                add(f)
            continue
        i += 1
    return found


_RE_TS = re.compile(r"^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d+))?")


def parse_ts(value):
    """ISO-8601 transcript timestamp (UTC) -> epoch seconds, or None."""
    if not isinstance(value, str):
        return None
    m = _RE_TS.match(value)
    if not m:
        return None
    y, mo, d, h, mi, sec = (int(x) for x in m.groups()[:6])
    frac = m.group(7)
    try:
        t = calendar.timegm((y, mo, d, h, mi, sec, 0, 0, 0))
    except (ValueError, OverflowError):
        return None
    if frac:
        t += float("0." + frac)
    return float(t)


def _block_text(block):
    c = block.get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return " ".join(str(x.get("text") or "") for x in c if isinstance(x, dict))
    return ""


# A verification review hands the advisor the diff file the worker policy and
# hold name (crew-review.diff, crew-fix.diff); a design consultation does not.
# Kept narrow: a miss only costs a full review, a false match would excuse one.
_RE_DIFF_FILE = re.compile(r"crew-(?:review|fix)\.diff\b")
# A delivered task-notification names its agent; live (2.1.341) a mid-turn one
# is an attachment row (queued_command), so any row type is read for it.
_RE_TASK_ID = re.compile(r"<task-id>([A-Za-z0-9_-]+)</task-id>")


class Scan:
    """One pass over the session transcript, keeping only what the hooks need."""

    def __init__(self, path, sidechain=False):
        self.path = path
        self.sidechain = sidechain  # True when scanning a subagent's own transcript
        self.lines = 0
        self.consults = []       # line numbers of advisor dispatches (health checks excluded)
        self.consult_lines = {}  # tool_use_id -> line, to match state-recorded consults
        self.void = set()        # tool_use_ids dropped as no consultation (denied, cancelled, expired)
        self.reviews = []        # consult lines whose prompt hands the advisor a .diff file
        self.health_checks = []  # line numbers of /fable-advisor:health dispatches
        self.edits = []          # (line, file_path)
        self.prompts = []        # (line, text) real user prompts, newest last
        self.plan_marks = []     # line numbers where a planning episode began
        self.exit_attempts = []  # (line, tool_use_id) ExitPlanMode calls
        self._exit_ids = set()
        self.exit_done = []      # line numbers of completed ExitPlanMode results
        self.exit_results = {}   # ExitPlanMode tool_use_id -> its result text (hook denials included)
        self._last_mode = None   # permission-mode rows are written per prompt, not per change
        self.ts_of = {}          # line -> epoch, for rows that carry a timestamp
        self.last_text = ""      # newest assistant text (sidechain scans only)
        self.handback = (-1, "")  # (line, message) of the newest SubagentHandback call
        self.notified = set()    # agent ids whose task-notification is in the transcript
        self._last_ts = None
        if path and os.path.isfile(path):
            self._parse()

    def _parse(self):
        with open(self.path, "r", errors="replace") as f:
            for n, line in enumerate(f):
                self.lines = n + 1
                if "<task-id>" in line:
                    self.notified.update(_aid(a) for a in _RE_TASK_ID.findall(line))
                if '"type":"assistant"' in line or '"type": "assistant"' in line:
                    if self.sidechain:
                        self._assistant_text(line)
                    self._assistant(n, line)
                elif '"type":"user"' in line or '"type": "user"' in line:
                    self._user(n, line)
                elif "permission-mode" in line:
                    self._mode(n, line)

    def _load(self, line, n=None):
        try:
            d = json.loads(line)
        except ValueError:
            return None
        if not isinstance(d, dict):
            return None
        ts = parse_ts(d.get("timestamp"))
        if ts is not None:
            self._last_ts = ts
        if n is not None and self._last_ts is not None:
            # Rows without a timestamp (permission-mode) inherit the previous one.
            self.ts_of[n] = self._last_ts
        return d

    def _assistant_text(self, line):
        try:
            d = json.loads(line)
        except ValueError:
            return
        content = ((d or {}).get("message") or {}).get("content") if isinstance(d, dict) else None
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        texts = [str(b.get("text") or "") for b in content or []
                 if isinstance(b, dict) and b.get("type") == "text"]
        if any(t.strip() for t in texts):
            self.last_text = "\n".join(texts)

    def _assistant(self, n, line):
        if '"tool_use"' not in line:
            return
        d = self._load(line, n)
        if not d or d.get("type") != "assistant" or (d.get("isSidechain") and not self.sidechain):
            return
        msg = d.get("message") or {}
        for b in msg.get("content") or []:
            if not isinstance(b, dict) or b.get("type") != "tool_use":
                continue
            name = b.get("name")
            inp = b.get("input") or {}
            if not isinstance(inp, dict):
                inp = {}
            if name in DISPATCH_TOOLS and inp.get("subagent_type") in CONSULT_AGENTS:
                prompt = str(inp.get("prompt") or "")
                if re.match(r"\s*health check\b", prompt, re.I):
                    self.health_checks.append(n)
                else:
                    self.consults.append(n)
                    if _RE_DIFF_FILE.search(prompt):
                        self.reviews.append(n)
                    if b.get("id"):
                        self.consult_lines[b["id"]] = n
            elif name in EDIT_TOOLS:
                fp = inp.get("file_path") or inp.get("notebook_path")
                if fp and counts_as_edit(str(fp)):
                    self.edits.append((n, str(fp)))
            elif name == "Bash":
                for fp in bash_write_targets(inp.get("command"), d.get("cwd")):
                    self.edits.append((n, fp))
            elif name == "SubagentHandback":
                self.handback = (n, str(inp.get("message") or ""))
            elif name == "EnterPlanMode":
                self.plan_marks.append(n)
            elif name == "ExitPlanMode":
                tid = b.get("id")
                self.exit_attempts.append((n, tid))
                if tid:
                    self._exit_ids.add(tid)

    def _user(self, n, line):
        d = self._load(line, n)
        if not d or d.get("type") != "user" or (d.get("isSidechain") and not self.sidechain):
            return
        msg = d.get("message") or {}
        content = msg.get("content")
        if isinstance(content, list):
            texts = []
            has_result = False
            for b in content:
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "tool_result":
                    has_result = True
                    tid = b.get("tool_use_id")
                    if tid in self.consult_lines and b.get("is_error") \
                            and "[fable-advisor]" in _block_text(b):
                        # pre-agent denied this dispatch (it asked for the
                        # background): the advisor never ran, so it is no consultation.
                        self.drop(tid)
                    if tid in self._exit_ids:
                        self.exit_results[tid] = _block_text(b)
                    if tid in self._exit_ids and not b.get("is_error") \
                            and "[fable-advisor]" not in _block_text(b):
                        # A hook denial also yields a tool_result for the call; only a
                        # real completion ends the planning episode.
                        self.exit_done.append(n)
                elif b.get("type") == "text":
                    texts.append(str(b.get("text") or ""))
            if has_result:
                return
            text = "\n".join(texts)
        elif isinstance(content, str):
            text = content
        else:
            return
        meta = d.get("isMeta") or d.get("isCompactSummary")
        coordinator = ((d.get("origin") or {}).get("kind") == "coordinator"
                       or text.lstrip().startswith("The coordinator sent a message"))
        if text.strip() and (coordinator or not meta):
            # A new message to the worker (a SendMessage resume is an isMeta
            # coordinator row): an earlier hand-back is not the next stop's report.
            self.handback = (-1, "")
            self.last_text = ""
        if meta:
            return
        text = text.strip()
        if text:
            self.prompts.append((n, text[:2000]))

    def _mode(self, n, line):
        d = self._load(line, n)
        if not d or d.get("type") != "permission-mode":
            return
        mode = d.get("permissionMode")
        # Claude Code writes one of these rows after every prompt. Only a change
        # into or out of plan mode bounds a planning episode.
        if (mode == "plan") != (self._last_mode == "plan") and self._last_mode is not None or \
                (mode == "plan" and self._last_mode is None):
            self.plan_marks.append(n)
        self._last_mode = mode

    def drop(self, tid):
        """Forget the dispatch `tid`: it counts as no consultation."""
        self.void.add(tid)
        line_no = self.consult_lines.pop(tid, None)
        if line_no in self.consults:
            self.consults.remove(line_no)
        if line_no in self.reviews:
            self.reviews.remove(line_no)

    # --- derived facts ---

    def last_consult(self):
        return self.consults[-1] if self.consults else -1

    def last_prompt(self):
        return self.prompts[-1][0] if self.prompts else -1

    def consulted_after(self, line):
        return any(c > line for c in self.consults)

    def edited_since(self, line):
        seen = []
        for n, fp in self.edits:
            if n > line and fp not in seen:
                seen.append(fp)
        return seen

    def plan_episode_start(self):
        marks = self.plan_marks + self.exit_done
        return max(marks) if marks else -1

    def exit_attempts_since(self, line, exclude_id=None):
        return [a for a in self.exit_attempts if a[0] > line and (exclude_id is None or a[1] != exclude_id)]

    def ts_at(self, line):
        """Epoch of a transcript line, or None when the line is unknown/untimed."""
        return self.ts_of.get(line) if line is not None and line >= 0 else None


# --- output helpers ---------------------------------------------------------


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def context(event, text, extra=None):
    out = {"hookEventName": event, "additionalContext": text}
    if extra:
        out.update(extra)
    emit({"hookSpecificOutput": out})


def _list_files(files, limit=8):
    shown = files[:limit]
    tail = "" if len(files) <= limit else " (+%d more)" % (len(files) - limit)
    return ", ".join(shown) + tail


# --- policy text ------------------------------------------------------------


def policy_text(tp=None):
    lines = [
        "[fable-advisor] Advisor policy for this session (enforced by plugin hooks, enforcement: %s)." % CFG.describe(tp),
        "",
        "1. Consult the advisor (%s) when a fresh, file-grounded read is worth its cost: a decision that is "
        "costly to reverse (architecture, data model, public interface, new dependency, deleting or rewriting a module), a plan "
        "of more than %d files you are unsure of, two failed attempts at the same bug or a test failure you cannot "
        "explain, and whenever the user asks for a review or a second opinion or says \"ask the advisor\". Routine changes your tests verify do not need it (rule 3's gates still apply)."
        % (DISPATCH, CFG.threshold - 1),
        "",
        "2. How: give it the question or plan, the constraints, what was already tried, and the exact "
        "file paths and symbols — it reads the files itself, so paths matter more than summaries. It is "
        "read-only and never implements. Relay its reply to the user by quoting its MODEL, VERDICT and RISKS lines word for word in a Markdown "
        "block quote (`> `), labels included, before your own view: never paraphrase, shorten, reorder or "
        "merge them into your prose. This overrides any brevity or output-style instruction. "
        "If MODEL is not the model dispatched (Fable, unless the user asked for another with --model), label the verdict \"ADVISOR RUNNING DEGRADED\" above the quote. If the dispatch fails, "
        "retry once with model \"opus\" and label it degraded. Never skip a consultation because the "
        "built-in advisor tool is unavailable — this agent is the replacement path. " + ASYNC_RULE,
        "",
        "3. Hooks in force: ExitPlanMode is denied until the plan was sent to the advisor and its verdict "
        "is back; %sa turn that edited %d+ files "
        "with no consultation is held once at its end for a verification review. Both gates skip a Fable or Mythos session unless FABLE_ADVISOR_PLAN_GATE / FABLE_ADVISOR_STOP_AUDIT is set to 1. Consulting early is "
        "cheaper than being held later. /fable-advisor:status shows the tally; "
        "FABLE_ADVISOR_ENFORCE=nudge|off relaxes the gates." % (
            ("a nudge fires once %d distinct files were edited since the last consultation; " % CFG.threshold)
            if CFG.edit_watch else "", CFG.threshold),
        "",
        "4. Security work: if `%s` is among your agent types, send code review about security or "
        "defence mechanisms, and system or vulnerability analysis, to that agent instead of this advisor "
        "(dispatch it with no model parameter: its model is pinned). Its review counts as the consultation "
        "for these hooks. If the advisor's reply has a ROUTE line naming it, do the same. No hand-over when a "
        "`[security-advisor]` line says it is standing down or that the reviewer's model is not available "
        "to this account (it needs CVP access): then this advisor handles the security work too. "
        "Everything else stays with this advisor." % SECURITY_REVIEWER,
    ]
    return "\n".join(lines)


# --- user CLAUDE.md block ---------------------------------------------------
#
# Plugins have no install hook, so the first SessionStart(startup) on a device
# writes a short advisor-policy block into the user-level CLAUDE.md. It is a
# fallback for sessions where these hooks did not run; when they did, the
# injected "[fable-advisor]" policy is authoritative and the block says so.
# A stamp in CFG.home remembers, per target path, that the block was written:
# a block the user deletes is never re-added automatically.

CLAUDE_MD_VERSION = 2  # bump whenever claude_md_block() changes
CLAUDE_MD_END = "<!-- fable-advisor:end -->"
_RE_MD_BEGIN = re.compile(r"<!-- fable-advisor:begin v(\d+) -->")
_RE_MD_BLOCK = re.compile(r"<!-- fable-advisor:begin v(\d+) -->.*?" + re.escape(CLAUDE_MD_END), re.S)


def claude_md_block(eol="\n"):
    return eol.join([
        "<!-- fable-advisor:begin v%d -->" % CLAUDE_MD_VERSION,
        "## Advisor policy (fable-advisor)",
        "",
        "- When the fable-advisor plugin is enabled, consult the `fable-advisor:advisor` agent when a "
        "fresh, file-grounded read is worth its cost: a decision that is costly to reverse, a multi-file "
        "plan you are unsure of, repeated failed fixes, or a second opinion the user asks for; present its "
        "verdict to the user. Routine changes your tests verify do not need it. Do not skip a consultation "
        "because the built-in advisor tool is unavailable.",
        "- If a `[fable-advisor]` policy is already in your context (injected by the plugin's hooks, or a "
        "worker policy for a background worker), that policy is authoritative and this section adds nothing.",
        "- This section is only a fallback for sessions where those hooks did not run. The "
        "`fable-advisor:advisor` agent itself ignores it.",
        CLAUDE_MD_END,
    ])


def claude_md_path():
    return os.path.abspath(os.path.join(_config_dir(), "CLAUDE.md"))


def _stamp_path():
    return os.path.join(CFG.home, "claude-md.json")


def load_stamp():
    """The stamp, {} when there is none. A stamp that exists but cannot be read
    or parsed comes back as {"corrupt": True}: it may have recorded that the
    user removed the block, so it must not read as "never written"."""
    try:
        with open(_stamp_path(), encoding="utf-8") as f:
            d = json.load(f)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        return {"corrupt": True}
    return d if isinstance(d, dict) else {"corrupt": True}


def stamp_entry(target, stamp=None):
    """The stamp's record for `target`, matching paths the way Windows does
    (case- and slash-insensitive, /c/ == C:/), never by raw string."""
    stamp = stamp if stamp is not None else load_stamp()
    if stamp.get("corrupt"):
        return {"version": None, "action": "unknown (unreadable stamp)", "ts": None}
    targets = stamp.get("targets")
    if not isinstance(targets, dict):
        return None
    want = _norm_path(target)
    for k, v in targets.items():
        if _norm_path(k) == want and isinstance(v, dict):
            return v
    return None


def save_stamp(target, version, action):
    """Remember, per target path, which block version was written (0: the user
    asked for none). Raises OSError; callers decide how to fail."""
    d = load_stamp()
    if d.get("corrupt"):
        d = {}  # rewritten from scratch by an explicit decision
    targets = d.get("targets") if isinstance(d.get("targets"), dict) else {}
    want = _norm_path(target)
    targets = {k: v for k, v in targets.items() if _norm_path(k) != want}
    targets[target] = {
        "version": version,
        "action": action,
        "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    d["targets"] = targets
    os.makedirs(CFG.home, exist_ok=True)
    path = _stamp_path()
    tmp = "%s.tmp.%d" % (path, os.getpid())
    try:
        with open(tmp, "w", encoding="utf-8", newline="") as f:
            json.dump(d, f, indent=2, sort_keys=True)
        _replace(tmp, path)
    except OSError:
        _discard(tmp)
        raise


def _read_text(path):
    """File content as text that round-trips byte for byte: newline="" (no
    translation), plain utf-8 so a BOM stays as U+FEFF, and undecodable bytes
    survive as surrogates. None if missing."""
    try:
        with open(path, encoding="utf-8", errors="surrogateescape", newline="") as f:
            return f.read()
    except FileNotFoundError:
        return None


def _discard(path):
    try:
        os.remove(path)
    except OSError:
        pass


REPLACE_ATTEMPTS = 3
REPLACE_DELAY = 0.1


def _replace(src, dst):
    """os.replace, retried briefly: on Windows it raises PermissionError while
    an editor, antivirus or another process holds the target open."""
    for attempt in range(REPLACE_ATTEMPTS):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if attempt == REPLACE_ATTEMPTS - 1:
                raise
            time.sleep(REPLACE_DELAY)


def _update_file(target, transform):
    """Rewrite `target` atomically as transform(current text or None); a None
    or unchanged result writes nothing. The tmp file goes next to the REAL file
    and replaces it, so a symlinked CLAUDE.md (dotfiles) keeps its link. The
    file is re-read just before the replace; if another session changed it
    meanwhile, the transform runs again on the fresh content. Returns True when
    written; raises OSError on failure (tmp removed)."""
    real = os.path.realpath(target)
    for _ in range(3):
        text = _read_text(real)
        new = transform(text)
        if new is None or new == text:
            return False
        try:
            mode = os.stat(real).st_mode & 0o7777
        except OSError:
            mask = os.umask(0)
            os.umask(mask)
            mode = 0o666 & ~mask
        fd, tmp = tempfile.mkstemp(prefix=".CLAUDE.md.", suffix=".tmp", dir=os.path.dirname(real))
        try:
            with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
                f.write(new)
            try:
                os.chmod(tmp, mode)
            except OSError:
                pass
            if _read_text(real) != text:
                _discard(tmp)
                continue  # changed under us: recompute from the fresh content
            _replace(tmp, real)
            return True
        except BaseException:
            _discard(tmp)
            raise
    raise OSError("%s kept changing while it was being updated" % target)


def _eol_of(text):
    """The file's dominant line ending, so the block matches it."""
    if not text:
        return "\n"
    crlf = text.count("\r\n")
    return "\r\n" if crlf and crlf >= text.count("\n") - crlf else "\n"


def _find_block(text):
    """(first match, state): state is "absent", "present" or "malformed" (a
    begin marker with no end marker, which is never rewritten)."""
    if not text:
        return None, "absent"
    m = _RE_MD_BLOCK.search(text)
    if m:
        return m, "present"
    if _RE_MD_BEGIN.search(text):
        return None, "malformed"
    return None, "absent"


def _cut_block(text, m):
    """`text` minus one block, its own line ending and the blank separator
    line that _with_block() put before it."""
    before, after = text[:m.start()], text[m.end():]
    for nl in ("\r\n", "\n"):
        if after.startswith(nl):
            after = after[len(nl):]
            break
    if not after or after.startswith(("\n", "\r\n")):
        for nl in ("\r\n", "\n"):
            if before.endswith(nl + nl):
                before = before[:-len(nl)]
                break
    return before + after


def _without_block(text):
    """`text` with every block removed (duplicates included)."""
    while True:
        m, state = _find_block(text)
        if state != "present":
            return text
        text = _cut_block(text, m)


def _with_block(text):
    """`text` with exactly one current block: the first existing block is
    replaced in place (any duplicates after it are removed), otherwise the
    block is appended after a blank line. A BOM at the top stays, and none is
    ever added."""
    text = text or ""
    eol = _eol_of(text)
    block = claude_md_block(eol)
    m, _ = _find_block(text)
    if m:
        return text[:m.start()] + block + _without_block(text[m.end():])
    body = text[1:] if text.startswith("\ufeff") else text
    if not body:
        return text + block + eol
    sep = eol if text.endswith(("\n", "\r")) else eol + eol
    return text + sep + block + eol


def claude_md_auto(sid):
    """SessionStart(startup): write or refresh the block once per device.
    Returns a one-line notice for the session context, or None. Raises on I/O
    failure without touching the stamp, so the next startup tries again."""
    if CFG.mode == "off" or not CFG.claude_md:
        return None
    target = claude_md_path()
    if not os.path.isdir(os.path.dirname(target)):
        return None  # never create the config dir
    entry = stamp_entry(target)
    m, state = _find_block(_read_text(os.path.realpath(target)))
    if state == "malformed":
        log("claude-md-malformed", sid, path=target)
        return None
    if state == "absent" and entry is not None:
        if entry.get("version") is None:
            log("claude-md-stamp-unreadable", sid, path=_stamp_path())
        return None  # written before and removed since (or unknown): the user's call
    old = int(m.group(1)) if m else None
    if old is not None and old >= CLAUDE_MD_VERSION:
        if entry is None:
            save_stamp(target, old, "adopted")
        return None

    def transform(text):
        # Decided again on the fresh content: another session starting at the
        # same moment may have written the block already.
        fm, fstate = _find_block(text)
        if fstate == "malformed" or (fm and int(fm.group(1)) >= CLAUDE_MD_VERSION):
            return None
        return _with_block(text)

    if not _update_file(target, transform):
        if stamp_entry(target) is None:
            fm, _ = _find_block(_read_text(os.path.realpath(target)))
            if fm:
                save_stamp(target, int(fm.group(1)), "adopted")
        return None
    save_stamp(target, CLAUDE_MD_VERSION, "auto-update" if old is not None else "auto")
    if old is not None:
        log("claude-md-updated", sid, path=target, version=CLAUDE_MD_VERSION, was=old)
        verb = "Updated the advisor-policy block (v%d -> v%d) in" % (old, CLAUDE_MD_VERSION)
    else:
        log("claude-md-written", sid, path=target, version=CLAUDE_MD_VERSION)
        verb = "Added an advisor-policy block to"
    return (
        "[fable-advisor] %s your user-level CLAUDE.md (%s). It takes effect from the next session, since "
        "CLAUDE.md was read before this hook ran. Tell the user this once. To remove it: "
        "/fable-advisor:claude-md remove (it will not be re-added); to stop automatic writes: set "
        "FABLE_ADVISOR_CLAUDE_MD=off." % (verb, target)
    )


def claude_md_cmd(inp, args):
    action = (args[0] if args and args[0].strip() else "status").strip().lower()
    if action not in ("install", "remove", "status"):
        print("usage: hook.sh claude-md [install|remove|status]")
        return
    target = claude_md_path()
    cfg_dir = os.path.dirname(target)
    if action == "status":
        print(claude_md_status(target))
        return
    if not os.path.isdir(cfg_dir):
        print("Config dir %s does not exist; nothing written (it is never created here)." % cfg_dir)
        return
    sid = inp.get("session_id", "")
    try:
        _, state = _find_block(_read_text(os.path.realpath(target)))
        if state == "malformed":
            print("%s has a fable-advisor begin marker with no end marker; fix or delete it by hand, "
                  "then run this again. Nothing changed." % target)
            return
        if action == "install":
            wrote = _update_file(target, _with_block)
            save_stamp(target, CLAUDE_MD_VERSION, "install")
            log("claude-md-install", sid, path=target, wrote=int(wrote))
            if wrote:
                print("Wrote advisor-policy block v%d to %s. It takes effect from the next session."
                      % (CLAUDE_MD_VERSION, target))
            else:
                print("Block v%d already current in %s." % (CLAUDE_MD_VERSION, target))
            return
        # remove: drop the block, keep a stamp so startup never re-adds it
        wrote = _update_file(target, lambda t: None if t is None else _without_block(t))
        save_stamp(target, 0, "remove")
        log("claude-md-remove", sid, path=target, wrote=int(wrote))
        msg = ("Removed the advisor-policy block from %s." if wrote else "No advisor-policy block in %s.") % target
        print(msg + " It will not be re-added automatically; /fable-advisor:claude-md install adds it back.")
    except OSError as e:
        log("claude-md-error", sid, action=action, error="%s: %s" % (type(e).__name__, e))
        print("Could not update %s: %s" % (target, e))


def claude_md_status(target):
    out = ["fable-advisor user CLAUDE.md block"]
    out.append("  target: %s" % target)
    if not os.path.isdir(os.path.dirname(target)):
        out.append("  config dir: missing (nothing is ever created there)")
    try:
        text = _read_text(os.path.realpath(target))
    except OSError as e:
        text = None
        out.append("  file: unreadable (%s)" % e)
    else:
        out.append("  file: %s" % ("missing" if text is None else "present"))
    m, state = _find_block(text)
    if state == "present":
        v = int(m.group(1))
        out.append("  block: present (v%d, %s)" % (
            v, "current" if v == CLAUDE_MD_VERSION else
            "older than v%d; refreshed at next startup" % CLAUDE_MD_VERSION if v < CLAUDE_MD_VERSION else "newer"))
    elif state == "malformed":
        out.append("  block: malformed (begin marker with no end marker; left alone)")
    else:
        out.append("  block: absent")
    entry = stamp_entry(target)
    if entry is not None:
        out.append("  stamp: %s (version %s, %s, %s)" % (
            _stamp_path(), entry.get("version"), entry.get("action"), entry.get("ts")))
        if state == "absent":
            out.append("  -> stamped but absent: startup will not re-add it; "
                       "/fable-advisor:claude-md install adds it back")
    else:
        out.append("  stamp: none for this target (%s)" % _stamp_path())
    if CFG.mode == "off":
        auto = "off (FABLE_ADVISOR_ENFORCE=off)"
    elif not CFG.claude_md:
        auto = "off (FABLE_ADVISOR_CLAUDE_MD=%s)" % os.environ.get("FABLE_ADVISOR_CLAUDE_MD", "")
    else:
        auto = "on (written once per device at session startup)"
    out.append("  auto-install: %s" % auto)
    return "\n".join(out)


# --- prompt classification --------------------------------------------------

_RE_REVIEW = re.compile(
    r"\b(second opinion|sanity[- ]?check|double[- ]?check|review|critique|audit (this|the|my|our|it|that)|"
    r"(ask|consult) (the )?(fable )?advisor|ask fable|what do you think|your thoughts)\b", re.I)
_RE_DECISION = re.compile(
    r"\b(should (i|we)|which (one|approach|option|way|is better|would you)|better (to|approach|option|way)|"
    r"trade-?offs?|pros and cons|recommend\w*|vs\.?|versus|or should|"
    r"is it (worth|better|ok|okay|safe|wise)|worth it|alternatives?|decide|decision)\b", re.I)
# "end to end" is gone: it mostly describes testing ("Verify X end to end").
# "schema" and "extract" are narrowed to change/design and code-refactor phrasing,
# so "does the schema have a deleted_at column?" and "extract the zip" stay quiet.
_RE_PLAN = re.compile(
    r"\b(plan|design|architect\w*|refactor\w*|migrat\w*|restructur\w*|rewrite|redesign|reimplement|"
    r"roadmap|strategy|data model|new (module|service|feature|api|endpoint|package|plugin|component)|"
    r"(chang\w*|alter\w*|modif\w*|updat\w*|new)\b.{0,40}\bschemas?|schema changes?|"
    r"extract\w*\b.{0,60}\b(into|to) (a|an|its own|their own|a new|a separate|separate) "
    r"(\w+ )?(module|function|class|component|service|helper|package|method|hook)|"
    r"overhaul|consolidat\w*|split (up|out|into)|from scratch|"
    r"implement (a|an|the|this)|build (a|an|the|out))\b", re.I)
_RE_STALLED = re.compile(
    r"\b(still (fail\w*|broken|not work\w*|doesn'?t work|isn'?t work\w*|crash\w*|error\w*|wrong|happening)|"
    r"not working|doesn'?t work|isn'?t working|keeps? (failing|crashing|breaking|happening)|"
    r"same (error|issue|problem|bug|failure)|no luck|still stuck|stuck (on|with) (the|this|that) (bugs?|errors?|issues?|problems?|fix|tests?)|didn'?t (work|help|fix)|"
    r"(failed|failing|broke|broken|crash\w*|error\w*) again|nothing (changed|works)|why (does|is) (it|this) still)\b", re.I)


_HARNESS_PREFIXES = ("<task-notification", "<side-sessions-event", "[SYSTEM NOTIFICATION",
                     "Another Claude session sent a message", "<cross-session-message")
_RE_REMINDER_OPEN = re.compile(r"<system-reminder>\s*")


def is_harness_message(text):
    text = text.lstrip()
    m = _RE_REMINDER_OPEN.match(text)
    if m:
        # Claude Code wraps worker notices in a leading reminder tag; a reminder
        # of ordinary context (a worktree notice) is not a harness message.
        text = text[m.end():]
        if text.startswith('The session "'):
            return True
    return text.startswith(_HARNESS_PREFIXES)


def classify(text):
    cats = []
    if _RE_STALLED.search(text):
        cats.append("stalled")
    if _RE_REVIEW.search(text):
        cats.append("review")
    if _RE_DECISION.search(text):
        cats.append("decision")
    if _RE_PLAN.search(text):
        cats.append("plan")
    return cats


# --- hooks ------------------------------------------------------------------


def session_start(inp):
    if CFG.mode == "off":
        return
    reap_state()
    sid = inp.get("session_id", "")
    source = inp.get("source") or "startup"
    tp = inp.get("transcript_path")
    text = policy_text(tp if source in ("resume", "compact") else None)
    if source in ("resume", "compact") and tp and os.path.isfile(tp):
        scan = Scan(tp)
        pending = _drop_gitignored(scan.edited_since(scan.last_consult()), sid)  # as status counts them
        text += (
            "\n\nSession so far: %d advisor consultation(s); %d distinct file(s) edited since the last one."
            % (len(scan.consults), len(pending))
        )
        if len(pending) >= CFG.threshold and not _same_tier_session(tp, "FABLE_ADVISOR_STOP_AUDIT"):
            text += " That is over the threshold — consult before the next substantive edit."
    if source == "startup":
        try:
            notice = claude_md_auto(sid)
        except Exception as e:  # e.g. an editor holding CLAUDE.md locked on Windows
            notice = None
            log("claude-md-error", sid, error="%s: %s" % (type(e).__name__, e))
        if notice:
            text += "\n\n" + notice
    context("SessionStart", text)
    log("policy-injected", sid, source=source)


def prompt(inp):
    if CFG.mode == "off" or not CFG.prompt_nudge:
        return
    tp = inp.get("transcript_path")
    if Scope(inp).kind != "main":
        return
    text = (inp.get("prompt") or "").strip()
    if not text or text.startswith("/"):
        return
    sid = inp.get("session_id", "")
    # A background agent's completion notice (or another harness message) is
    # not a request from the user. No nudge at all: the stop audit already
    # covers pending edits, and a feature-crew run gets one per worker.
    if is_harness_message(text):
        return
    cats = classify(text)
    # Same tier: the gates skip here, so the decision and plan nudges do too. A stalled
    # fix and a review the user asked for still count; nudge mode keeps every nudge.
    if ("decision" in cats or "plan" in cats) and CFG.mode == "full" \
            and _same_tier_session(tp, "FABLE_ADVISOR_PROMPT_NUDGE"):
        cats = [c for c in cats if c in ("stalled", "review")]
    scan = Scan(tp)
    parts = []
    primary = None
    if "stalled" in cats:
        primary = "stalled"
        # The newest earlier prompt from the user: the current one may already
        # be in the transcript, and harness notices in between do not count.
        human = [t for _, t in scan.prompts if not is_harness_message(t)]
        prev = human[-1] if human else ""
        if prev.strip() == text and len(human) > 1:
            prev = human[-2]
        if prev and _RE_STALLED.search(prev):
            parts.append(
                "[fable-advisor] Second consecutive report of the same problem. Policy: consult now, "
                "before any further edits — %s with the symptom, every fix already tried, and the exact "
                "error text; %s before attempting another fix." % (DISPATCH, RELAY)
            )
        else:
            parts.append(
                "[fable-advisor] This reads as a stalled fix. Policy: after two failed attempts at the same "
                "bug, %s with what was tried and the exact errors before trying a third fix. If this is "
                "already the second attempt, consult now." % DISPATCH
            )
    elif "review" in cats:
        primary = "review"
        parts.append(
            "[fable-advisor] The user is asking for a review or second opinion. Policy: %s with the change "
            "set or question and the exact file paths, and %s, before giving your own view." % (DISPATCH, RELAY)
        )
    elif "decision" in cats:
        primary = "decision"
        parts.append(
            "[fable-advisor] This prompt asks for a decision between options. If it is costly to reverse, "
            "rule 1 applies: %s with the options and file paths before committing to a direction; %s." % (DISPATCH, RELAY)
        )
    elif "plan" in cats:
        primary = "plan"
        parts.append(
            "[fable-advisor] This prompt starts design or planning work. If the plan is costly to reverse or you are "
            "unsure of it, rule 1 applies: %s to critique it before you build (in plan mode rule 3's plan gate still applies); %s." % (DISPATCH, RELAY)
        )
    pending = scan.edited_since(scan.last_consult())
    if len(pending) >= CFG.threshold:
        pending = _drop_gitignored(pending, sid)  # only near the threshold: it asks git
    if len(pending) >= CFG.threshold and not _same_tier_session(tp, "FABLE_ADVISOR_STOP_AUDIT"):
        parts.append(
            "[fable-advisor] %d distinct files have been edited since the last advisor consultation (%s). "
            "Get that change set reviewed before extending or committing it." % (len(pending), _list_files(pending))
        )
    if not parts:
        return
    context("UserPromptSubmit", "\n".join(parts))
    log("prompt-nudge", sid, category=primary or "pending-edits", pending=len(pending))


def plan_gate(inp):
    if CFG.mode == "off" or not CFG.plan_gate:
        return
    tp = inp.get("transcript_path")
    if Scope(inp).kind != "main":
        return
    sid = inp.get("session_id", "")
    scan = Scan(tp)
    start = scan.plan_episode_start()
    state = load_state(sid)
    # A consultation launched in this episode counts only once its verdict is
    # back, and never when it was cancelled or expired.
    waiting, void, _ = consult_status(sid, sid, scan.ts_at(start))
    drop_void(scan, void, sid, "plan-gate")
    if not waiting and scan.consulted_after(start):
        log("plan-gate-pass", sid)
        return
    if not waiting and state_consult_after(state, scan.ts_at(start)) \
            and state.get("last_consult_id") not in scan.void:
        log("plan-gate-pass", sid, source="state")
        return
    prior = scan.exit_attempts_since(start, exclude_id=inp.get("tool_use_id"))
    # A wait denial is not one of the two that release the gate: waiting costs none of them.
    prior = [a for a in prior if WAIT_DENIAL not in scan.exit_results.get(a[1], "")]
    if waiting:
        reason = (
            "[fable-advisor] " + WAIT_DENIAL + " yet (pending agentId: %s). %s Do not "
            "call ExitPlanMode again before its verdict arrives. When it has, fold accepted findings into "
            "the plan, %s, then call ExitPlanMode again." % (", ".join(waiting), ASYNC_WAIT, RELAY)
        )
    else:
        reason = (
            "[fable-advisor] This plan has not been reviewed by the advisor. Before exiting plan mode, %s "
            "with the full plan, the files it touches and its assumptions; ask for wrong assumptions, "
            "missing steps, ordering risks and cheaper alternatives. Fold accepted findings into the plan, "
            "%s, then call ExitPlanMode again. If the "
            "dispatch fails, retry once with model \"opus\" and label the verdict degraded." % (DISPATCH, RELAY)
        )
    if CFG.mode == "nudge":
        context("PreToolUse", reason)
        log("plan-gate-nudge", sid)
        return
    if _same_tier_session(tp, "FABLE_ADVISOR_PLAN_GATE"):  # skips only the deny/wait path
        log("plan-gate-skip", sid, reason="same-tier")
        return
    if len(prior) >= 2 and not waiting:
        # Context only: the normal ExitPlanMode approval prompt still runs, so the
        # user keeps their veto over an unreviewed plan. Never while a verdict is
        # pending: retrying must not outrun it (TaskStop or expiry end the wait).
        context(
            "PreToolUse",
            "[fable-advisor] Plan gate released after %d denials without an advisor consultation. "
            "Tell the user the plan is proceeding unreviewed and why." % len(prior),
        )
        log("plan-gate-release", sid, denials=len(prior))
        return
    emit({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            # The wait denial does not advertise the release: it would invite two quick retries.
            "permissionDecisionReason": reason if waiting else reason + " (This gate releases by itself after two denials.)",
        }
    })
    if waiting:
        log("plan-gate-wait", sid, prior=len(prior), pending=",".join(waiting))
    else:
        log("plan-gate-deny", sid, prior=len(prior))


BACKGROUND_DENIAL = (
    "[fable-advisor] A worker must dispatch subagents in the foreground: on an earlier Claude Code build "
    "a run_in_background subagent's result went to the parent session, never to the worker, which then "
    "waited for good. Re-send this %s call without run_in_background; if it returns async_launched, its "
    "verdict arrives as a task-notification that wakes you."
)


def _truthy(v):
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return v != 0
    if isinstance(v, str):
        return v.strip().lower() in ("true", "1", "yes", "on")
    return False


EFFORTS = ("low", "medium", "high", "xhigh", "max")
_RE_ROW_MODEL = re.compile(r'"model"\s*:\s*"(claude-[^"]+)"')
_RE_ROW_EFFORT = re.compile(r'"output_config"\s*:\s*\{[^{}]*"effort"\s*:\s*"([a-z]+)"')


def session_model_effort(path):
    """Newest model and effort the main session actually ran with, read from its
    transcript (assistant rows carry the model, api-request-blob rows the
    effort). Either is None when unknown; the row format is undocumented."""
    model = effort = None
    try:
        with open(path, "r", errors="replace") as f:
            for line in f:
                if '"isSidechain":true' in line.replace(" ", ""):
                    continue  # subagent rows must not decide the main session's model
                if '"model"' in line:
                    m = _RE_ROW_MODEL.search(line)
                    if m:
                        model = m.group(1)
                if '"output_config"' in line:
                    m = _RE_ROW_EFFORT.search(line)
                    if m and m.group(1) in EFFORTS:
                        effort = m.group(1)
    except (OSError, TypeError):
        pass
    return model, effort


def _same_tier_session(tp, env_name):
    """The advisor is Fable: on a Fable or Mythos session a gate review is same-tier.
    An explicit FABLE_ADVISOR_<GATE>=1 keeps the gate on; =0 turns the gate off but the
    session is still same-tier, so its review nags stay quiet."""
    if _flag(env_name, False):
        return False
    model, _ = session_model_effort(tp)
    return bool(model) and ("fable" in model or "mythos" in model)


def advisor_effort(inp, sc):
    """A Fable session consulting the Fable advisor gets it one effort level
    above its own, never below the agent's frontmatter `high`. Fails open."""
    tool_input = inp.get("tool_input")
    if not isinstance(tool_input, dict) or tool_input.get("subagent_type") != ADVISOR:
        return
    if re.match(r"\s*health check\b", str(tool_input.get("prompt") or ""), re.I):
        return
    if str(tool_input.get("model") or "fable").lower() != "fable":
        return  # e.g. the opus retry
    model, effort = session_model_effort(sc.transcript)
    if not model or "fable" not in model or effort not in EFFORTS:
        return
    target = EFFORTS[max(EFFORTS.index("high"), min(EFFORTS.index(effort) + 1, len(EFFORTS) - 1))]
    asked = tool_input.get("effort")
    if target == "high" or (asked in EFFORTS and EFFORTS.index(asked) >= EFFORTS.index(target)):
        return
    updated = dict(tool_input, effort=target)
    # No permissionDecision: "allow" would skip any ask rule the user set for Agent.
    emit({"hookSpecificOutput": {"hookEventName": "PreToolUse", "updatedInput": updated}})
    log("advisor-effort", sc.sid, model=model, session=effort, to=target)


def pre_agent(inp):
    """PreToolUse Agent|Task. On an earlier build a background subagent's
    completion notice was routed to the top-level session, never to the worker
    that started it, so a worker that backgrounded the advisor (or any
    subagent) and ended its turn waiting stalled until someone stopped it
    (not re-checked on 2.1.341, where a plain dispatch's notice does reach it). Deny that call for enforced workers.
    This guards against a hang rather than a skipped consultation, so it applies
    in nudge mode too; only FABLE_ADVISOR_ENFORCE=off disables it."""
    if CFG.mode == "off":
        return
    if inp.get("tool_name") not in DISPATCH_TOOLS:
        return
    sc = Scope(inp)
    if sc.kind == "main":
        advisor_effort(inp, sc)
        return
    if sc.kind != "worker":
        return
    tool_input = inp.get("tool_input") or {}
    if not isinstance(tool_input, dict) or not _truthy(tool_input.get("run_in_background")):
        return
    emit({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": BACKGROUND_DENIAL % inp.get("tool_name"),
        }
    })
    log("pre-agent-deny", sc.sid, agent=sc.agent_id,
        subagent_type=str(tool_input.get("subagent_type") or "-"))


def post_tool(inp):
    if CFG.mode == "off":
        return
    sc = Scope(inp)
    if sc.kind == "silent":
        return
    tool = inp.get("tool_name")
    tool_input = inp.get("tool_input") or {}
    if not isinstance(tool_input, dict):
        tool_input = {}
    if tool in DISPATCH_TOOLS:
        if sc.kind == "worker" and _truthy(tool_input.get("run_in_background")):
            # pre-agent denies this call; should a build still report it here,
            # the advisor never ran for the worker, so it is no consultation.
            return
        if tool_input.get("subagent_type") in CONSULT_AGENTS and \
                not re.match(r"\s*health check\b", str(tool_input.get("prompt") or ""), re.I):
            record_consult(sc.key, tool_use_id=inp.get("tool_use_id"),
                           note=str(tool_input.get("description") or "")[:60],
                           agent=sc.agent_id if sc.kind == "worker" else "")
            resp = inp.get("tool_response")
            if isinstance(resp, dict) and resp.get("agentId") and \
                    (_truthy(resp.get("isAsync")) or resp.get("status") == "async_launched"):
                # Launched, not finished: the gates of scope sc.key wait for its done marker.
                save_state(_pending_key(sc.sid, resp["agentId"]),
                           {"agentId": _aid(resp["agentId"]), "key": sc.key, "ts": time.time(),
                            "tool_use_id": inp.get("tool_use_id")})
        return
    if tool == "TaskStop":
        # A stopped advisor fires no SubagentStop: close its pending entry here,
        # whichever scope (main session or worker) dispatched it.
        task = tool_input.get("task_id")
        # Not once its verdict is back: stopping a finished advisor cancels nothing.
        if task and os.path.exists(_state_path(_pending_key(sc.sid, task))) \
                and not os.path.exists(_state_path(_done_key(sc.sid, task))):
            mark_done(sc.sid, task, "cancelled")
            log("consult-cancelled", sc.sid, agent=task)
        return
    edit_watch(inp)


def edit_watch(inp):
    if CFG.mode == "off":
        return
    sc = Scope(inp)
    if sc.kind == "silent":
        return
    sid = sc.key
    tool_input = inp.get("tool_input") or {}
    if not isinstance(tool_input, dict):
        tool_input = {}
    if inp.get("tool_name") == "Bash":
        current = bash_write_targets(tool_input.get("command"), inp.get("cwd"))
        if not current:
            return  # a Bash call that wrote nothing is not an edit
    else:
        fp = tool_input.get("file_path") or tool_input.get("notebook_path")
        current = [str(fp)] if fp and counts_as_edit(str(fp)) else []
        if not current:
            return  # plan files, memory notes and temp paths are not project edits
    scan = Scan(sc.transcript, sidechain=sc.sidechain)
    state = load_state(sid)
    if sc.kind != "worker":
        # Inside a worker prompt_id is the parent's, so a per-turn tally is meaningless.
        remember_turn_edit(state, inp.get("prompt_id"), current)
    files, ew, boundary, from_transcript = pending_edits(scan, state, current)
    n = len(files)
    bucket = n // CFG.threshold
    if n >= CFG.threshold and bucket > int(ew.get("bucket") or 0):
        # Runs while the raw count is past the stored bucket, which can be every edit
        # once ignored files alone reach the threshold; git hears only of new files.
        # shortcut: state was loaded before this git call and is saved after it, so a parallel hook's
        # write (a consult recorded mid-call) can be lost on a first-time answer; reload here if that shows up.
        files = _drop_gitignored(files, sid)
        n = len(files)
        bucket = n // CFG.threshold
    if os.environ.get("FABLE_ADVISOR_DEBUG"):
        log("edit-watch", sid, files=n, transcript=len(from_transcript), current=",".join(current))
    if n < CFG.threshold or bucket <= int(ew.get("bucket") or 0):
        state["edit_watch"] = ew
        save_state(sid, state)
        return
    ew["bucket"] = bucket
    state["edit_watch"] = ew
    save_state(sid, state)
    if sc.kind == "worker":
        # 1.10.3: workers keep the tally (the SubagentStop hold reads it) but get
        # no mid-build nudge. events.log showed workers ignore it, and the nudge
        # right after a final review set off a second full review. Their budget
        # is a design consultation and one review of the final diff.
        log("edit-tally", sid, files=n, boundary=boundary, agent=sc.agent_id)
        return
    if not CFG.edit_watch:
        return  # only the nudge is off: the tally above still feeds the stop audit
    if (CFG.mode == "full" and not _flag("FABLE_ADVISOR_EDIT_WATCH", False)
            and _same_tier_session(sc.transcript, "FABLE_ADVISOR_STOP_AUDIT")):
        return  # 1.18.2: a same-tier review nag, like the pending-edits line; nudge mode keeps it
    text = (
        "[fable-advisor] %d distinct files have now been edited since the last advisor consultation "
        "(threshold %d): %s. Policy: pause before further edits and %s with the goal, the files changed "
        "so far and what remains; %s, and adjust course if it says so."
        % (n, CFG.threshold, _list_files(files), DISPATCH, RELAY)
    )
    context("PostToolUse", text)
    log("edit-nudge", sid, files=n, boundary=boundary)


def pending_edits(scan, state, current=()):
    """Distinct files edited since the last consultation, from the transcript
    and from what this hook already saw (the transcript can lag the tool calls
    by a few entries at PostToolUse time, so the scan alone can undercount a
    burst of edits). Returns (files, edit_watch_state, boundary, from_transcript)."""
    boundary = scan.last_consult()
    from_transcript = scan.edited_since(boundary)
    ew = state.get("edit_watch") or {}
    if ew.get("boundary") == "consult" and ew.get("consult_id") in scan.void:
        ew = {}  # that consultation was denied, cancelled or expired: count from the last real one
    if ew.get("boundary") == "consult":
        # A consultation was recorded by post_tool before the transcript showed
        # it. Once the transcript has that dispatch, switch to its line; until
        # then only count transcript edits newer than the recorded consult.
        line = scan.consult_lines.get(ew.get("consult_id"))
        if line is not None:
            boundary = max(line, boundary)
            ew = {"boundary": boundary, "bucket": int(ew.get("bucket") or 0), "seen": ew.get("seen") or []}
            from_transcript = scan.edited_since(boundary)
        else:
            lc = state.get("last_consult_ts")
            from_transcript = list(dict.fromkeys(
                f for l, f in scan.edits
                if not isinstance(lc, (int, float)) or (scan.ts_at(l) or 0) > lc))
    elif ew.get("boundary") != boundary:
        ew = {"boundary": boundary, "bucket": 0, "seen": []}
    files = [f for f in (ew.get("seen") or []) if isinstance(f, str)]
    for fp in list(from_transcript) + list(current):
        if fp not in files:
            files.append(fp)
    ew["seen"] = files[-500:]
    return files, ew, boundary, from_transcript


def stop_audit(inp):
    if CFG.mode != "full" or not CFG.stop_audit:
        return
    if inp.get("stop_hook_active"):
        return
    tp = inp.get("transcript_path")
    if Scope(inp).kind != "main":
        return
    sid = inp.get("session_id", "")
    scan = Scan(tp)
    turn = scan.last_prompt()
    files = scan.edited_since(turn)
    state = load_state(sid)
    te = state.get("turn_edits") or {}
    if inp.get("prompt_id") and te.get("prompt_id") == inp.get("prompt_id"):
        for fp in te.get("files") or []:
            if fp not in files:
                files.append(fp)
    if len(files) >= CFG.threshold:
        files = _drop_gitignored(files, sid)  # only near a hold: it asks git
    if len(files) < CFG.threshold:
        return
    # A launched (async) consultation counts here even before its verdict is
    # back, unlike the plan gate and the worker hold: the verdict arrives as a
    # notification turn after the turn being audited has ended.
    if scan.consulted_after(turn):
        log("stop-audit-pass", sid, files=len(files))
        return
    if state_consult_after(state, scan.ts_at(turn)):
        log("stop-audit-pass", sid, files=len(files), source="state")
        return
    if state.get("stop_held_turn") == turn:
        return
    if _same_tier_session(tp, "FABLE_ADVISOR_STOP_AUDIT"):
        log("stop-audit-skip", sid, reason="same-tier", files=len(files))
        return
    state["stop_held_turn"] = turn
    save_state(sid, state)
    emit({
        "decision": "block",
        "reason": (
            "[fable-advisor] This turn edited %d files with no advisor consultation: %s. Before finishing, "
            "%s for a verification review: give it the goal, the exact files changed, and ask it to check "
            "the change set for defects, missed cases and anything the user should know; %s, label it DEGRADED if MODEL is not the model dispatched (here Fable), "
            "fix anything it finds that is clearly right, then finish. This hold fires once per turn."
            % (len(files), _list_files(files), DISPATCH, RELAY)
        ),
    })
    log("stop-hold", sid, files=len(files), turn=turn)


# How a worker acts on a verdict (policy and hold): it judges, and a rejection is visible.
JUDGE_RULE = (
    "On the advisor's verdict, check each point against the code: fix the ones that "
    "hold, inside your scope, and commit; leave the ones that do not hold unfixed and list each in your final report as "
    "`rejected: <point> — <evidence>` (a file:line or a check's output). A point you cannot disprove "
    "counts as one that holds."
)


def worker_policy_text():
    return "\n".join([
        "[fable-advisor] Advisor policy for this worker (enforced by fable-advisor hooks: %s)." % CFG.describe(generic=False),
        "",
        "You work in your own tree; the session that started you cannot see your files. Consult the "
        "advisor yourself: %s. Budget: at most two planned consultations — one on the design, only when "
        "your brief leaves an architectural, data-model, interface or dependency decision open, and one "
        "verification review of your final diff. Outside that budget: mid-way consultations, only after "
        "two failed attempts at the same bug or a test failure you cannot explain, and one fix-diff "
        "re-review after a behaviour-changing fix. Before you finish a change of %d+ files, get that "
        "verification review of the committed diff: write it to a file in the directory your worker "
        "prompt names for it (<that dir>; if it names none, any directory outside the repository; `git -C <worktree> diff -U25 <base>...HEAD > <that dir>/crew-review.diff` "
        "with literal paths; <base> is the base your brief "
        "names for the review, which for an escalation or revision worker is the original feature's base, "
        "not the crew/<slug> branch it started from, else the base you branched from; a worktree-isolated "
        "agent's git commands are refused when they nest $(git ...) or name paths through shell "
        "variables) and give the advisor that file's "
        "absolute path, the absolute path of your check output log (<that dir>/crew-verify.log) if you "
        "wrote one, and your worktree path (it reads files only, by path, and cannot run git); ask it to "
        "start from the diff, read only the log's run headers and tail (or grep it for failures), and open "
        "other files only where the diff lacks context. Note the commit it reviewed. A re-review after a "
        "behaviour-changing fix, or when resumed after a review, gets only the fix diff (`git -C <worktree> diff -U25 "
        "<reviewed-commit>..HEAD > <that dir>/crew-fix.diff`); if you cannot name that commit, send the "
        "full diff. Files inside a "
        ".git directory do not count as edits. Dispatch the advisor in the foreground (no "
        "run_in_background; the background gate denies it)." % (DISPATCH, CFG.threshold),
        "",
        JUDGE_RULE,
        "",
        ASYNC_RULE,
        "",
        _worker_hooks_line(),
    ])


def _worker_hooks_line():
    if CFG.mode == "full" and CFG.subagent_stop:
        held = ("if you try to finish with %d+ files edited since your last consultation, you are held "
                "once and asked for that review (a fix-diff review, if you already had one of the full "
                "diff)." % CFG.threshold)
    else:
        held = "no hold at the end in this mode, so the review is yours to get."
    return ("Hooks in force: you get no mid-build nudge; %s A decision only the user can make is still a "
            "question for the user, not for the advisor." % held)


def subagent_start(inp):
    if CFG.mode == "off":
        return
    sc = Scope(inp)
    extra = {"silent": 1} if sc.agent_type != ADVISOR and silenced(sc.agent_type) else {}
    log("subagent-start", sc.sid, agent_type=sc.agent_type or "-", enforced=int(sc.kind == "worker"), **extra)
    if sc.kind != "worker":
        return
    context("SubagentStart", worker_policy_text())


_RE_NEEDS_ANSWER = re.compile(r"^\s*`*\s*NEEDS-ANSWER\b", re.M)
_RE_DONE = re.compile(r"^\s*`*\s*DONE\b", re.M)


_RE_VERDICT = re.compile(r"^[ \t>*#-]*VERDICT\**\s*:[ \t*]*(.*)$", re.M | re.I)
_RE_MODEL = re.compile(r"^[ \t>*#-]*MODEL\**\s*:[ \t*]*(.*)$", re.M | re.I)
# The advisor prompt makes the VERDICT sentence start with Proceed, Change or Stop; the
# security reviewer's prescribed phrases (security-advisor agents/reviewer.md) are prefixes.
_VERDICT_WORDS = {"proceed": "proceed", "change": "change", "changes": "change", "stop": "stop"}
_VERDICT_PHRASES = (("no blocking weakness", "proceed"), ("fix before shipping", "change"),
                    ("unsafe as it stands", "stop"), ("cannot judge", "other"))


def _ascii_token(text, cap=40):
    return re.sub(r"[^a-z0-9.:+_-]", "", "-".join(str(text).split()).lower())[:cap]


def _classify_verdict(line):
    low = re.sub(r"^[^a-z0-9]+", "", line.lower())
    for phrase, verdict in _VERDICT_PHRASES:
        if low.startswith(phrase):
            return verdict
    m = re.match(r"[a-z]+", low)
    return _VERDICT_WORDS.get(m.group(0), "other") if m else "other"


def advisor_outcome(inp):
    """(verdict, model, type) as short ASCII log tokens; never raises, never logs free text."""
    try:
        text = inp.get("last_assistant_message")
        if text is None and inp.get("agent_transcript_path"):
            text = Scan(inp["agent_transcript_path"], sidechain=True).last_text
        text = str(text or "")
        v = _RE_VERDICT.search(text)
        verdict = _classify_verdict(v.group(1)) if v else "none"
        m = _RE_MODEL.search(text)
        line = m.group(1) if m else ""
        cid = re.search(r"claude-[\w.-]+", line)
        model = _ascii_token(cid.group(0) if cid else line.split("(")[0]) or "none"
        return verdict, model, _ascii_token(inp.get("agent_type")) or "none"
    except Exception:
        return "none", "none", "none"


def subagent_stop(inp):
    if CFG.mode != "off" and inp.get("agent_type") in CONSULT_AGENTS and inp.get("agent_id"):
        # The advisor's run ended (its agent_id is the agentId its async dispatch
        # returned). Before the other early returns: the plan gate reads this
        # marker in nudge mode and with the worker hold off too.
        sid = inp.get("session_id", "")
        if load_state(_done_key(sid, inp["agent_id"])).get("how") != "cancelled":  # TaskStop said so first
            mark_done(sid, str(inp["agent_id"]), "stopped")
        verdict, model, atype = advisor_outcome(inp)
        log("consult-done", sid, agent=inp["agent_id"], type=atype, verdict=verdict, model=model)
    if CFG.mode != "full" or not CFG.subagent_stop:
        return
    active = inp.get("stop_hook_active")
    sc = Scope(inp)
    if sc.kind != "worker":
        return
    scan = Scan(sc.transcript, sidechain=True)
    last = inp.get("last_assistant_message")
    if last is None:
        last = scan.last_text  # builds that leave the field out
    waiting, void, finished = consult_status(sc.sid, sc.key)
    finished = [a for a in finished if _aid(a) not in scan.notified]  # delivered ones wake nobody
    report = _RE_DONE.search(str(last or "")) or _RE_NEEDS_ANSWER.search(str(last or ""))
    if ends_waiting(last) and not report:
        # Ending the turn to wait for a verdict is no report; the next stop is
        # checked. Unless nothing can wake the worker: nothing pending, and no
        # verdict back whose notification may still be queued.
        if waiting or finished or active:
            log("subagent-stop-pass", sc.key, reason="waiting-advisor", agent=sc.agent_id)
            return
        emit({
            "decision": "block",
            "reason": (
                "[fable-advisor] No advisor consultation of yours is pending (none was launched, or it was "
                "stopped or expired), so no notification will wake you. Do not wait: dispatch the advisor "
                "again if you still need it, or go on and report."
            ),
        })
        log("subagent-stop-nowait", sc.key, agent=sc.agent_id)
        return
    if waiting:
        holds = {a: int(load_state(_waits_key(sc.sid, a)).get("n") or 0) for a in waiting}
        if min(holds.values()) >= WAIT_HOLD_CAP:
            log("subagent-stop-wait-cap", sc.key, agent=sc.agent_id, pending=",".join(waiting),
                holds=min(holds.values()))
            return
        for a, n in holds.items():
            save_state(_waits_key(sc.sid, a), {"n": n + 1})
        # Also right after another hold (stop_hook_active): a report must not
        # outrun its verdict, and a bare WAITING-ADVISOR gets through.
        emit({
            "decision": "block",
            "reason": (
                "[fable-advisor] Your advisor consultation was launched but its verdict has not arrived yet "
                "(pending agentId: %s). %s When it has, act on it and quote it in your report's advisor: "
                "line." % (", ".join(waiting), ASYNC_RULE)
            ),
        })
        log("subagent-stop-wait", sc.key, agent=sc.agent_id, pending=",".join(waiting))
        return
    if active:
        return
    drop_void(scan, void, sc.key, "subagent-stop")
    hb_msg = scan.handback[1]
    if _RE_DONE.search(str(last or "")):
        hb_msg = ""  # a plain-text DONE after the hand-back is the newer report
    if _RE_NEEDS_ANSWER.search(str(last or "")) or _RE_NEEDS_ANSWER.search(hb_msg):
        # Stopping to ask the user. The count is cumulative, so the DONE stop
        # that follows the answer still catches an unreviewed change.
        log("subagent-stop-pass", sc.key, reason="needs-answer", agent=sc.agent_id)
        return
    state = load_state(sc.key)
    files, _, _, _ = pending_edits(scan, state)
    if len(files) >= CFG.threshold:
        files = _drop_gitignored(files, sc.key)  # only near a hold: it asks git
    if len(files) < CFG.threshold:
        return
    # Once per real prompt: a task-notification turn (a verdict arriving) does not re-arm it.
    held_at = max([n for n, t in scan.prompts if not is_harness_message(t)] or [-1])
    if state.get("subagent_stop_held") == held_at:
        return
    state["subagent_stop_held"] = held_at
    save_state(sc.key, state)
    if scan.reviews:
        # It already had a verification review; these are post-review fixes.
        # A review of the fix diff is enough, not a second full review.
        what = (
            "You already had a verification review; get one of the fixes since then: commit, write the fix "
            "diff to a file in the directory your worker prompt names for it (<that dir>; if it names none, any directory outside the repository; one plain command with "
            "literal paths: `git -C <worktree> diff -U25 "
            "<reviewed-commit>..HEAD > <that dir>/crew-fix.diff`, where <reviewed-commit> is the commit "
            "that review covered; if you cannot name it, send the full `<base>...HEAD` diff as "
            "crew-review.diff instead, with <base> the base your brief names for the review (the original "
            "feature's base for an escalation or revision worker, else the base you branched from); nesting $(git ...) is refused in an isolated worktree), and %s with "
            "that file's absolute path" % DISPATCH
        )
    else:
        what = (
            "Get a verification review: commit, write the committed diff against the base your brief names "
            "for the review (the original feature's base for an escalation or revision worker, not the "
            "crew/<slug> branch you started from; else the base you branched from) to a file outside the "
            "repository, in the directory your worker prompt names for it (<that dir>; if it names none, any directory outside the repository; one plain "
            "command with literal paths: "
            "`git -C <worktree> diff -U25 <base>...HEAD > <that dir>/crew-review.diff`; nesting $(git ...) is refused in an isolated worktree), and %s "
            "with that file's absolute path" % DISPATCH
        )
    emit({
        "decision": "block",
        "reason": (
            "[fable-advisor] You edited %d files since your last advisor consultation: %s. Before "
            "finishing: %s, the absolute path of <that dir>/crew-verify.log if you wrote check output "
            "there, your worktree path, the goal and acceptance criteria, and what you ran; ask it to start "
            "from the diff and read only the log's run headers and tail (or grep it for failures). %s Then end with your "
            "final report again (for feature-builder: the DONE block, rejected points under `open:`, its "
            "advisor: line now reading \"reviewed\" and ending `— rejected: <count>, see open` if any). "
            "This hold fires once. %s"
            % (len(files), _list_files(files), what, JUDGE_RULE, ASYNC_RULE)
        ),
    })
    log("subagent-stop-hold", sc.key, files=len(files), agent_type=sc.agent_type, agent=sc.agent_id,
        kind="fix" if scan.reviews else "full")


def _newest_transcript(cwd):
    base = _config_dir()
    slug = re.sub(r"[^a-zA-Z0-9]", "-", cwd or os.getcwd())
    candidates = glob.glob(os.path.join(base, "projects", slug, "*.jsonl"))
    if not candidates:
        return None
    return max(candidates, key=os.path.getmtime)


def status(inp):
    tp = inp.get("transcript_path") or _newest_transcript(inp.get("cwd"))
    sid = inp.get("session_id") or (os.path.basename(tp)[:-6] if tp else "")
    out = ["fable-advisor status"]
    out.append("  enforcement: %s" % CFG.describe(tp if tp and os.path.isfile(tp) else None))
    out.append("  silent agents: %s" % (", ".join(CFG.silent) if CFG.silent else "off"))
    out.append("  python3: %s" % (sys.executable or "python3"))
    if not tp or not os.path.isfile(tp):
        out.append("  transcript: not found (no session transcript for this directory yet)")
        print("\n".join(out))
        return
    scan = Scan(tp)
    edited = scan.edited_since(scan.last_consult())
    pending = _drop_gitignored(edited, sid)  # as the hooks count them
    turns_with = 0
    for i, (line, _) in enumerate(scan.prompts):
        end = scan.prompts[i + 1][0] if i + 1 < len(scan.prompts) else scan.lines + 1
        if any(line < c < end for c in scan.consults):
            turns_with += 1
    out.append("  session: %s" % (sid[:8] if sid else "?"))
    out.append("  transcript: %s (%d lines)" % (tp, scan.lines))
    out.append("  advisor consultations: %d%s" % (
        len(scan.consults),
        "" if not scan.consults else " (last at line %d)" % scan.consults[-1],
    ))
    if scan.health_checks:
        out.append("  health checks (not counted as consultations): %d" % len(scan.health_checks))
    out.append("  user turns: %d, turns with a consultation: %d" % (len(scan.prompts), turns_with))
    out.append("  distinct files edited this session: %d" % len(scan.edited_since(-1)))
    out.append("  distinct files edited since last consultation: %d%s%s" % (
        len(pending), "" if not pending else " (" + _list_files(pending) + ")",
        "" if len(edited) == len(pending) else "; %d git-ignored, not counted" % (len(edited) - len(pending))))
    if len(pending) >= CFG.threshold:
        same = _same_tier_session(tp, "FABLE_ADVISOR_STOP_AUDIT")
        then = ["the next prompt will be flagged"] if CFG.prompt_nudge and not same else []
        if CFG.stop_audit and CFG.mode == "full" and not same:
            then.append("a turn that edits %d+ unadvised files is held once at its end" % CFG.threshold)
        out.append("  -> over the %d-file threshold%s" % (CFG.threshold, ": " + "; ".join(then) if then else ""))
    events = []
    try:
        with open(os.path.join(CFG.home, "events.log")) as f:
            key = "sid=%s " % (sid or "-")[:8]
            events = [l.rstrip("\n") for l in f if key in l]
    except OSError:
        pass
    if events:
        counts = {}
        for e in events:
            m = re.search(r"event=(\S+)", e)
            if m:
                counts[m.group(1)] = counts.get(m.group(1), 0) + 1
        out.append("  hook events this session: " + ", ".join("%s x%d" % kv for kv in sorted(counts.items())))
        out.append("  last events:")
        out.extend("    " + e for e in events[-5:])
    out.append("  events log: %s" % os.path.join(CFG.home, "events.log"))
    print("\n".join(out))


HOOKS = {
    "session-start": session_start,
    "prompt": prompt,
    "plan-gate": plan_gate,
    "pre-agent": pre_agent,
    "post-tool": post_tool,
    "edit-watch": edit_watch,  # alias kept for the tests and older hooks.json files
    "stop-audit": stop_audit,
    "subagent-start": subagent_start,
    "subagent-stop": subagent_stop,
    "status": status,
    "claude-md": claude_md_cmd,  # takes argv[2:]: install | remove | status
}
ARGV_HOOKS = {"claude-md"}


def read_input():
    try:
        if sys.stdin.isatty():
            return {}
        raw = sys.stdin.read()
    except (OSError, ValueError):
        return {}
    if not raw.strip():
        return {}
    try:
        d = json.loads(raw)
    except ValueError:
        return {}
    return d if isinstance(d, dict) else {}


def main(argv):
    if len(argv) < 2 or argv[1] not in HOOKS:
        sys.stderr.write("usage: advisor_hooks.py <%s>\n" % "|".join(HOOKS))
        return 0
    name = argv[1]
    inp = read_input()
    global _SESSION_CWD
    if isinstance(inp, dict) and isinstance(inp.get("cwd"), str) and inp.get("cwd"):
        _SESSION_CWD = _msys_to_win(inp["cwd"])
    try:
        if name in ARGV_HOOKS:
            HOOKS[name](inp, argv[2:])
        else:
            HOOKS[name](inp)
    except Exception as e:  # fail open, never break the session
        log("hook-error", inp.get("session_id", ""), hook=name, error="%s: %s" % (type(e).__name__, e))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
