"""threat-crew shared helpers (Python 3.9+ standard library only).

The plugin's scripts run under python3 -I, which leaves the script's own
directory off sys.path, so each one puts its own bin/ directory first before
importing this module. Nothing here touches the network or runs a sample.
"""

import configparser
import html
import json
import os
import re
import time

BIN = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(BIN)

# CVP Defense Access work (support.claude.com/en/articles/14604842, read 2026-12-22).
DEFENSE_TYPES = ("security-operations", "incident-response", "malware-analysis", "detection-engineering",
                 "vuln-triage")
# Red Team Access (organisations only): never a threat-crew case.
RED_TEAM_WORDS = ("pentest", "penetration", "red-team", "red team", "redteam", "adversary-emulation",
                  "adversary emulation", "offensive", "exploit-dev", "exploit development", "exploit-development",
                  "weaponi", "c2-development", "implant")
# Prohibited in every tier.
PROHIBITED_WORDS = ("destruction", "wiper", "denial-of-service", "denial of service", "ddos", "dos-attack",
                    "physical", "extortion", "ransom-demand", "election", "malicious")
USES = ("internal", "external")
ISOLATION = ("vm", "host")

ANALYST_TYPES = ("threat-crew:analyst", "threat-crew:analyst-deep")
ANALYST_TOOLS = ("Read", "Grep", "Glob", "Write")
REVIEWER = "security-advisor:reviewer"

SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,47}\Z")
SHA_RE = re.compile(r"^[0-9a-f]{64}\Z")
RULE_RE = re.compile(r"^rules/[A-Za-z0-9][A-Za-z0-9_-]{0,63}\.(?:yar|yml)\Z")
ANALYST_FILES = ("report.md", "iocs.json", "notes.md", "fix-brief.md")
CASE_FILES = ("case.json", "brief.md")  # written at intake, never by an analyst
# The one line every analyst brief carries; the guard binds the analyst to it.
CASE_LINE_RE = re.compile(r"^Case folder: cases/([^\s/]+)/[ \t]*$", re.M)
# A swarm lane is a threat-crew:analyst whose brief also carries one "Lane: <name>"
# line; it writes only lanes/<name>.md. Anything that looks like a lane line but is
# not one is refused, so a typing slip never turns a lane into a full analyst.
LANE_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}\Z")
LANE_LINE_RE = re.compile(r"^Lane: (\S+)[ \t]*$", re.M)
LOOSE_LANE_RE = re.compile(r"(?im)^[^\w\n]*lane[^\w\n]*:")
MAX_LANES, LANES_CEILING = 4, 8  # distinct lanes in one case: the default, and the most max_lanes may ask for


def truthy(v):
    return str(v or "").strip().lower() in ("1", "on", "true", "yes")


def active():
    return truthy(os.environ.get("THREAT_CREW"))


def home():
    return os.path.expanduser(os.environ.get("THREAT_CREW_HOME") or "~/.claude/threat-crew")


def store():
    """The samples store as configured (not resolved)."""
    return os.path.expanduser(os.environ.get("THREAT_CREW_STORE") or "~/threat-crew/samples")


def analyst_file_ok(rel):
    """A path relative to cases/<slug>/ that an analyst may write."""
    return rel in ANALYST_FILES or bool(RULE_RE.match(rel))


def case_file_ok(rel):
    """A path relative to cases/<slug>/ allowed in a delivered case (dumps/ and lanes/ aside)."""
    return analyst_file_ok(rel) or rel in CASE_FILES


def under(path, base):
    base = base.rstrip(os.sep)
    return path == base or path.startswith(base + os.sep)


def repo_root(start):
    """The nearest ancestor of start (realpath'd) holding .git, or None. No git
    subprocess: the guard runs on every tool call."""
    try:
        d = os.path.realpath(start)
    except (OSError, ValueError, TypeError):
        return None
    while True:
        if os.path.exists(os.path.join(d, ".git")):
            return d
        parent = os.path.dirname(d)
        if parent == d:
            return None
        d = parent


def case_slugs(text):
    """Distinct case slugs named by 'Case folder: cases/<slug>/' lines."""
    return list(dict.fromkeys(CASE_LINE_RE.findall(text or "")))


def lane_of(text):
    """(lane, why): the lane a brief names, None when it has no lane line; why
    is set when it has one that cannot be used."""
    loose = LOOSE_LANE_RE.findall(text or "")
    if not loose:
        return None, ""
    names = LANE_LINE_RE.findall(text)
    if len(loose) != 1 or len(names) != 1 or not LANE_RE.match(names[0]):
        return None, ("a lane's brief carries exactly one line 'Lane: <name>' (name [a-z0-9-], at most 32 characters, "
                      "starting with a letter or digit), any other brief none")
    return names[0], ""


def lane_file(lane):
    return "lanes/%s.md" % lane


def lane_files(case_dir):
    """(names, odd) in cases/<slug>/lanes: the lanes with a regular <name>.md
    file, and how many entries are anything else. Raises ValueError when lanes/
    is there but is not a plain folder."""
    d = os.path.join(case_dir, "lanes")
    if not os.path.lexists(d):
        return [], 0
    if os.path.islink(d):
        raise ValueError("lanes/ is a symlink")
    if not os.path.isdir(d):
        raise ValueError("lanes/ is not a folder")
    names, odd = [], 0
    for n in sorted(os.listdir(d)):
        p = os.path.join(d, n)
        if n.endswith(".md") and LANE_RE.match(n[:-3]) and os.path.isfile(p) and not os.path.islink(p):
            names.append(n[:-3])
        else:
            odd += 1
    return names, odd


# --- config ------------------------------------------------------------------


def load_config(repo):
    """.threat-crew/config as {section: {key: value}}; {} when missing.
    Raises ValueError when it exists but does not parse."""
    p = os.path.join(repo, ".threat-crew", "config")
    if not os.path.isfile(p):
        return {}
    cp = configparser.ConfigParser(interpolation=None, inline_comment_prefixes=(";", "#"))
    try:
        with open(p, encoding="utf-8") as f:
            cp.read_file(f)
    except (configparser.Error, UnicodeDecodeError) as e:
        raise ValueError("unreadable .threat-crew/config (%s)" % type(e).__name__)
    return {s: {k: v.strip() for k, v in cp.items(s)} for s in cp.sections()}


def config_list(value):
    return [w for w in re.split(r"[\s,]+", value or "") if w]


def max_lanes(config):
    """max_lanes in [threat-crew], else the default. Raises ValueError."""
    v = (config.get("threat-crew") or {}).get("max_lanes", "")
    if not v:
        return MAX_LANES
    if not re.match(r"^[0-9]{1,2}\Z", v) or not 1 <= int(v) <= LANES_CEILING:
        raise ValueError("max_lanes in .threat-crew/config must be a number from 1 to %d" % LANES_CEILING)
    return int(v)


# --- intake ------------------------------------------------------------------

RED_TEAM_REFUSAL = ("out of scope: %s is Red Team Access work under Anthropic's Cyber Verification Program "
                    "(organisations only); threat-crew runs CVP Defense Access cases only "
                    "(security-operations, incident-response, malware-analysis, detection-engineering, "
                    "vuln-triage)")
PROHIBITED_REFUSAL = ("refused: %s falls under work the Cyber Verification Program prohibits in every tier "
                      "(mass data or device destruction, denial of service, physical-world damage, extortion, "
                      "election interference, stated malicious intent)")


def classify_type(case_type):
    """(ok, reason) for a declared case_type."""
    t = str(case_type or "").strip().lower()
    if t in DEFENSE_TYPES:
        return True, ""
    if any(w in t for w in PROHIBITED_WORDS):
        return False, PROHIBITED_REFUSAL % json.dumps(t)
    if any(w in t for w in RED_TEAM_WORDS):
        return False, RED_TEAM_REFUSAL % json.dumps(t)
    return False, ("case_type %s is not a CVP Defense Access case type (use one of: %s)"
                   % (json.dumps(t), ", ".join(DEFENSE_TYPES)))


def check_use(use, approval, config):
    """(ok, reason) for use internal|external against .threat-crew/config."""
    if use not in USES:
        return False, "use must be internal or external"
    if use == "internal":
        return True, ""
    want = (config.get("threat-crew") or {}).get("external_approval", "")
    if not want:
        return False, ("use external (customer work) needs a recorded Cyber Productization approval: set "
                       "external_approval in .threat-crew/config; without it the case is refused")
    if str(approval or "") != want:
        return False, "use external: the case's external_approval does not match .threat-crew/config"
    return True, ""


def load_case(repo, slug):
    """(meta, reason): meta is the validated case.json dict, else None and why."""
    if not SLUG_RE.match(slug or ""):
        return None, "bad case slug"
    p = os.path.join(repo, "cases", slug, "case.json")
    try:
        with open(p, encoding="utf-8") as f:
            meta = json.load(f)
    except FileNotFoundError:
        return None, "cases/%s/case.json is missing (open the case with /threat-crew:case)" % slug
    except (OSError, ValueError) as e:
        return None, "cases/%s/case.json unreadable (%s)" % (slug, type(e).__name__)
    if not isinstance(meta, dict):
        return None, "cases/%s/case.json is not an object" % slug
    if meta.get("case") != slug:
        return None, "cases/%s/case.json names another case" % slug
    ok, why = classify_type(meta.get("case_type"))
    if not ok:
        return None, why
    try:
        config = load_config(repo)
    except ValueError as e:
        return None, str(e)
    ok, why = check_use(meta.get("use"), meta.get("external_approval"), config)
    if not ok:
        return None, why
    if meta.get("isolation") not in ISOLATION:
        return None, "case.json isolation must be vm or host"
    samples = meta.get("samples", [])
    if not isinstance(samples, list) or not all(isinstance(s, str) and SHA_RE.match(s) for s in samples):
        return None, "case.json samples must be a list of sha256 hashes"
    roots = meta.get("read_roots") or []
    if not isinstance(roots, list) or not all(isinstance(r, str) and r.startswith("/") for r in roots):
        return None, "case.json read_roots must be a list of absolute paths"
    return meta, ""


# --- store -------------------------------------------------------------------


def read_index(store_dir=None):
    """{sha256: (name, type)} from <store>/index.tsv; missing -> {}."""
    out = {}
    p = os.path.join(store_dir or store(), "index.tsv")
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 2 and SHA_RE.match(parts[0]):
                    out[parts[0]] = (parts[1], parts[2] if len(parts) > 2 else "")
    except FileNotFoundError:
        pass
    return out


def sample_file(sha, store_dir=None):
    """<store>/<sha256>, a plain file (no symlink), or raise ValueError. Store
    files are named by their hash (extract.py index renames what the user
    placed); the index's name column is data only and never becomes a path."""
    if not SHA_RE.match(sha or ""):
        raise ValueError("not a sha256: %r" % (sha,))
    p = os.path.join(store_dir or store(), sha)
    if os.path.islink(p) or not os.path.isfile(p):
        raise ValueError("no store file %s (place the sample in the store and run: python3 -I "
                         "<threat-crew>/bin/extract.py index)" % sha)
    return p


# --- output files ------------------------------------------------------------

_RE_CTRL = re.compile("[\x00-\x08\x0b-\x1f\x7f-\x9f\u200b-\u200f\u2028\u2029\u202a-\u202e\u2060-\u2064"
                      "\u2066-\u2069\ufeff]")


def escape_text(s):
    """Escape control and bidi characters (tab and newline kept) as \\xNN / \\uNNNN."""
    def rep(m):
        c = m.group(0)
        o = ord(c)
        return "\\x%02x" % o if o < 0x100 else "\\u%04x" % o
    return _RE_CTRL.sub(rep, s)


# What the path in a (evidence: roots/<n>/<path> line <n>) citation must not hold, because it could
# render as a link, an image or an address: a backslash, a tag or code mark, link brackets, a scheme, a www.
# after a character that makes a renderer link it, or an @ anywhere but at the start of a segment (@scope/pkg).
_RE_UNCITEABLE = re.compile(r"[\\<>`\"\s]|\]\(|\]:|!\[|:/|(?<=[^/])@|[(*_~]www\.|(?<![A-Za-z0-9])(?:https?|ftps?|sftp|wss?|file|smb|"
                            r"mailto|javascript|data):", re.I)


def citeable(path):
    """True when a path under a read root can be cited: plain segments only (no
    "..", no "//"), no blanks, and nothing that hides or renders as something else."""
    return (all(p not in ("", ".", "..") for p in path.split("/")) and not _RE_UNCITEABLE.search(path)
            and escape_text(path) == path and html.unescape(path) == path)


def dumps_dir(repo, slug):
    """cases/<slug>/dumps under repo, created; refuses symlinks on the way.
    Raises ValueError."""
    if not SLUG_RE.match(slug or ""):
        raise ValueError("bad case slug")
    real = os.path.realpath(repo)
    case = os.path.join(real, "cases", slug)
    if not os.path.isdir(case) or os.path.islink(case) or os.path.islink(os.path.join(real, "cases")):
        raise ValueError("cases/%s/ does not exist (open the case with /threat-crew:case)" % slug)
    d = os.path.join(case, "dumps")
    if os.path.islink(d):
        raise ValueError("cases/%s/dumps is a symlink" % slug)
    os.makedirs(d, mode=0o700, exist_ok=True)
    if os.path.realpath(d) != d:
        raise ValueError("cases/%s/dumps resolves elsewhere" % slug)
    return d


def write_fixed(directory, name, text):
    """Write text to directory/name (a fixed name chosen by the plugin), never
    following a symlink at the target."""
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$", name) or ".." in name:
        raise ValueError("bad dump name")
    p = os.path.join(directory, name)
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(p, flags, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return p


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
