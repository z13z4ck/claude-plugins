#!/usr/bin/env python3
"""threat-crew case gate checks (called by case-gate.sh). Python 3.9+ stdlib.

  case_gate.py --case <slug> --repo <dir> --log <file>

Prints exactly one line, "GATE: PASS <case> ..." or "GATE: FAIL <case>: ...",
and appends the details to the log. Exit 0 on PASS, 1 on FAIL. Every check
runs; the line names the first failures. It never writes into the case.
"""

import glob
import hashlib
import html
import ipaddress
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402
import broker  # noqa: E402
import guard  # noqa: E402

SECTIONS = ("Summary", "Scope", "Findings", "IOCs", "Method", "Limitations")
PROSE = ("report.md", "notes.md", "fix-brief.md", "brief.md")
WHOLE_LINES, WHOLE_LINE_BYTES, WHOLE_BYTES = 2000, 2000, 100 * 1024  # security-advisor's whole-Read limits
DUMP_RE = r"dumps/[A-Za-z0-9][A-Za-z0-9._-]{0,120}"
# roots/<n>/<path>: <n> is the position in case.json read_roots. The path may hold anything but blanks
# here (app/[id]/(group)/page.tsx is a real one); tc.citeable() has the rest.
ROOT_RE = r"roots/[1-9][0-9]{0,2}/\S{1,1000}"
REF_RE = "(?:" + DUMP_RE + "|" + ROOT_RE + ")"
LINE_RE = r"\s+line\s+"
CITE_RE = re.compile(r"\(evidence:\s*(" + REF_RE + LINE_RE + r"[0-9]{1,9}(?:\s*[;,]\s*" + REF_RE + LINE_RE +
                     r"[0-9]{1,9})*)\)")
ONE_CITE_RE = re.compile("(" + REF_RE + ")" + LINE_RE + "([0-9]{1,9})")
SETTINGS = (".threat-crew/config", ".claude/settings.json")  # what switches the guard on and says what it allows
LANE_CITE_RE = re.compile(r"\(evidence:(?:[^()\n]*[;,])?\s*(?:\./)?lanes/")
# URLs, denied as constructs: any scheme followed by / or a backslash (defanged schemes aside); a
# web scheme followed by anything but a space (https:host/x, https:3221225985/x); two or more
# slashes or backslashes, not glued to a word, a drive letter or a defanged "[:]", followed by a host token
# that starts with a digit or "[", or holds a non-ASCII character, "@", "%" or an inner dot-like character;
DOT = "[.\u3002\uff0e\uff61\u2024\ufe52]"  # dot-like characters a browser may treat as a dot
URL_RE = re.compile(r"(?<![A-Za-z0-9])([A-Za-z][A-Za-z0-9+.-]{1,15}):[/\\]"
                    r"|(?i:(?<![A-Za-z0-9])(?:https?|ftps?|sftp|wss?|file|smb):[^\s/\\])"
                    r"|(?<![A-Za-z0-9_:/\\\]])[/\\]{2,}(?:\d|\[|[^\s/\\?#]*?(?:[^\x00-\x7f]|[@%]|" + DOT +
                    r"(?=[A-Za-z0-9_\-\u0080-\uffff])))"
                    r"|(?i:(?<![A-Za-z0-9_])www" + DOT + r"\S)")
DEFANGED_SCHEMES = ("hxxp", "hxxps", "fxp", "fxps")
IPV4_RE = re.compile(r"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?!\.?\d)")
TLDS = ("com|net|org|info|biz|io|ru|cn|su|top|xyz|online|site|club|pw|cc|tk|ml|ga|cf|gq|us|uk|de|fr|nl|br|in|me|ai|to|gg|vip|"
        "tv|ws|onion|co|live|shop|app|dev|cloud|link|click|icu|space|website|store|tech|lol|today|ir|kp|ua|by|kz|"
        "tr|vn|id|eu|jp|kr|hk|tw|sg|au|ca|ch|se|no|pl|it|es|cz|ro|bg|br|mx|ar|za|ng|pk|bd")
# labels in any case, the TLD all lower or all upper: .NET names such as System.Net.WebClient
# (TLD "Net") are not domains, nor are the few names in NOT_DOMAINS
DOMAIN_RE = re.compile(r"(?<![A-Za-z0-9_\-.@/])(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:" + TLDS +
                       "|" + TLDS.upper() + r")(?![A-Za-z0-9_\-])(?!\.[A-Za-z])")
NOT_DOMAINS = ("ASP.NET", "VB.NET", "ADO.NET")  # exact case only: asp.net is a real domain
# IPv6 candidates: maximal runs of hex digits, colons and dots (ipv6_hits validates them)
HEXRUN_RE = re.compile(r"[0-9A-Fa-f:.]+")
# raw HTML, denied as a construct: any "<" followed by a letter, "/", "!" or "?" (a tag, a comment,
# an autolink) unless the whole tag is one of a few bare formatting tags. Checked on the raw text:
# an entity-escaped &lt;tag&gt; renders as text, so it is the way to quote markup.
TAG_START_RE = re.compile(r"<[A-Za-z/!?]")
BARE_TAG_RE = re.compile(r"</?(?:b|i|em|strong|code|br|sub|sup|kbd|pre|p|hr|ul|ol|li|del|s|u|small|mark)[ \t]*/?>",
                         re.I)
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
# markdown links and images, denied as constructs (deliverables carry no hyperlinks): "![", "](",
# "][", and any [label]: definition, also inside blockquotes and lists
LINK_RE = re.compile(r"(?m)!\[|\]\(|\]\[|^[ \t]*(?:(?:>|[-*+]|\d{1,9}[.)])[ \t]*)*\[(?:[^\n]|\n(?![ \t]*\n)){0,999}?\][ \t]*:")


def is_ipv6(s):
    if re.match(r"^(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\Z", s):
        return False  # a MAC address
    try:
        return isinstance(ipaddress.ip_address(s), ipaddress.IPv6Address)
    except ValueError:
        return False


def ipv6_hits(text):
    """IPv6 addresses in text: each maximal run of hex digits, colons and dots
    with two or more colons, a sentence dot or a single colon trimmed at either
    end, and a run glued to a word kept only when it starts or ends at a colon
    (dst:2001:db8::1, but not std::vector). Linear: no backtracking."""
    hits = []
    for m in HEXRUN_RE.finditer(text):
        s = m.group(0)
        if s.count(":") < 2 or len(s) > 80:
            continue
        left = text[m.start() - 1] if m.start() else ""
        right = text[m.end()] if m.end() < len(text) else ""
        s = s.strip(".")
        if s.startswith(":") and not s.startswith("::"):
            s = s[1:]
        elif left and (left.isalnum() or left == "_"):
            continue
        if s.endswith(":") and not s.endswith("::"):
            s = s[:-1]
        elif right and (right.isalnum() or right == "_"):
            continue
        if is_ipv6(s):
            hits.append(s)
    return hits


def raw_html(text):
    """True when text has a tag start that is not one of the bare formatting tags."""
    return any(not BARE_TAG_RE.match(text, m.start()) for m in TAG_START_RE.finditer(text))


def normalised(text):
    """Entities decoded and markdown backslash escapes before punctuation removed,
    so an escaped or encoded link is seen as it renders."""
    return re.sub(r"\\([!-/:-@\[-`{-~])", r"\1", html.unescape(text))


def tld_ok(domain):
    """The TLD is all lower or all upper case (System.Net is a type, not a domain)."""
    tld = domain.rsplit(".", 1)[-1]
    return (tld.islower() or tld.isupper()) and domain not in NOT_DOMAINS


def section_body(text, name):
    """The text under "## <name>", None without that heading."""
    m = re.search(r"(?ims)^##[ \t]+" + re.escape(name) + r"[ \t]*#*[ \t]*$(.*?)(?=^##[ \t]+|\Z)", text)
    return m.group(1) if m else None


def cites_lanes(data):
    """True when an "evidence" text anywhere in parsed JSON names a lane file."""
    if isinstance(data, dict):
        return any((k == "evidence" and isinstance(v, str) and re.search(r"(?:^|[;,(\s])(?:\./)?lanes/", v))
                   or cites_lanes(v) for k, v in data.items())
    return isinstance(data, list) and any(cites_lanes(v) for v in data)


def safe(s, n=80):
    return re.sub(r"[^A-Za-z0-9._/:@\-]", "?", str(s))[:n]


class Gate:
    def __init__(self, repo, slug, log):
        self.repo, self.slug, self.logf = repo, slug, log
        self.case = os.path.join(repo, "cases", slug)
        self.fails, self.notes, self.facts = [], [], {}
        self.roots, self.cited = [], {}  # case.json read_roots; cited reference -> (lines, what is wrong with it)

    def fail(self, why):
        # one line, escaped and capped: the GATE line is quoted word for word
        why = tc.escape_text(str(why)).replace("\n", " ").replace("\t", " ")[:240]
        self.fails.append(why)
        self.log("FAIL " + why)

    def note(self, what):
        self.notes.append(what)
        self.log("note " + what)

    def log(self, line):
        try:
            with open(self.logf, "a", encoding="utf-8") as f:
                f.write(tc.escape_text(line) + "\n")
        except OSError:
            pass

    def read(self, rel):
        with open(os.path.join(self.case, rel), encoding="utf-8-sig", errors="replace") as f:
            return f.read()

    # --- checks ---------------------------------------------------------------

    def metadata(self):
        meta, why = tc.load_case(self.repo, self.slug)
        if meta is None:
            self.fail("case metadata: " + why[:200])
            return {}
        self.facts.update(case_type=meta["case_type"], use=meta["use"], isolation=meta["isolation"])
        self.roots = meta.get("read_roots") or []
        return meta

    def files(self):
        out = []
        for base, dirs, names in os.walk(self.case, followlinks=False):
            rel_base = os.path.relpath(base, self.case)
            for d in list(dirs):
                rel = os.path.normpath(os.path.join(rel_base, d))
                if rel in ("dumps", "lanes"):  # working files: dumps_ignored() and lanes() check them
                    dirs.remove(d)
                elif rel != "rules" or os.path.islink(os.path.join(base, d)):
                    self.fail("unexpected directory in the case: %s" % safe(rel))
                    dirs.remove(d)
            for n in names:
                rel = os.path.normpath(os.path.join(rel_base, n))
                p = os.path.join(base, n)
                if os.path.islink(p) or not os.path.isfile(p) or not tc.case_file_ok(rel):
                    self.fail("unexpected file in the case: %s (allowed: case.json, brief.md, report.md, iocs.json, "
                              "notes.md, fix-brief.md, rules/*.yar, rules/*.yml)" % safe(rel))
                    continue
                with open(p, "rb") as fh:
                    data = fh.read()
                try:
                    data.decode("utf-8")
                    plain = b"\0" not in data
                except UnicodeDecodeError:
                    plain = False
                if not plain:
                    self.fail("%s is not plain UTF-8 text (invalid UTF-8 or a NUL byte): the checks could not read "
                              "it as it renders" % rel)
                out.append(rel)
        return sorted(out)

    def git(self, *args):
        return subprocess.run(["git", "-C", self.repo] + list(args), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)

    def settings(self):
        """The repo's settings are the ones the user committed. Compared with HEAD by content,
        so neither the index nor a flag in it hides a change."""
        for rel in SETTINGS:
            p = os.path.join(self.repo, rel)
            blob = self.git("cat-file", "blob", "HEAD:./" + rel)
            here = os.path.lexists(p)
            if blob.returncode != 0:
                if here:
                    self.fail("%s is not in HEAD: review it and commit it yourself, then run the gate again" % rel)
                continue
            same = here and not os.path.islink(p) and os.path.isfile(p)
            if same:
                with open(p, "rb") as fh:
                    same = fh.read().replace(b"\r\n", b"\n") == blob.stdout.replace(b"\r\n", b"\n")
            if not same or self.git("diff", "--cached", "--quiet", "--no-ext-diff", "HEAD", "--", rel).returncode != 0:
                self.fail("%s differs from HEAD: review the change (git diff HEAD -- %s), then commit it yourself or take "
                          "it back" % (rel, rel))

    def dumps_ignored(self):
        probe = "cases/%s/dumps/probe.txt" % self.slug
        if self.git("check-ignore", "-q", probe).returncode != 0:
            self.fail("cases/%s/dumps/ is not git-ignored (/threat-crew:init adds cases/*/dumps/ to .gitignore)"
                      % self.slug)
        tracked = self.git("ls-files", "--", "cases/%s/dumps" % self.slug).stdout.decode("utf-8", "replace").strip()
        if tracked:
            self.fail("files under cases/%s/dumps/ are tracked by git" % self.slug)

    def dispatched(self):
        """The lanes the guard let through for this case, from its state (read only); None
        without a record: another machine, or a case from 0.1.x."""
        try:
            state = guard.peek(guard.case_key(self.repo, self.slug))
            if state is None or "lanes" not in state:
                return None
            lanes = state["lanes"]
            if not isinstance(lanes, list) or not all(isinstance(n, str) and tc.LANE_RE.match(n) for n in lanes):
                raise ValueError("lanes")
        except (OSError, ValueError) as e:
            self.fail("the guard's record of this case cannot be read (%s), so the gate cannot tell which lanes were "
                      "dispatched: clear-case in a terminal writes a new one" % type(e).__name__)
            return []
        return lanes

    def lanes(self):
        """lanes/ holds only regular <name>.md files, stays out of git, and report.md says
        what became of each lane that was dispatched or left a file."""
        where = "cases/%s/lanes" % self.slug
        if self.git("ls-files", "--", where).stdout.strip():
            self.fail("files under %s/ are tracked by git (git rm --cached them: lane files are working notes)" % where)
        names, odd = [], 0
        if os.path.lexists(os.path.join(self.case, "lanes")):
            try:
                names, odd = tc.lane_files(self.case)
            except (OSError, ValueError) as e:
                self.fail("%s/: %s" % (where, e if isinstance(e, ValueError) else type(e).__name__))
                return
            if odd:
                self.fail("lanes/ holds %d thing%s other than regular <name>.md files" % (odd, "" if odd == 1 else "s"))
            for f in ["%s/probe.md" % where] + ["%s/%s.md" % (where, n) for n in names]:
                if self.git("check-ignore", "-q", "--no-index", f).returncode != 0:
                    self.fail("%s/ is not git-ignored (run /threat-crew:init: it adds cases/*/lanes/ to .gitignore)" % where)
                    break
        sent = self.dispatched()
        if sent is None:
            self.note("lanes counted from the files on disk (no record of this case in the guard's state here)")
        names = sorted(set(names) | set(sent or []))
        if not names or not os.path.isfile(os.path.join(self.case, "report.md")):
            return
        body = section_body(self.read("report.md"), "Lanes")
        if body is None:
            self.fail("report.md lacks section Lanes, though the case has %d lane%s: %s"
                      % (len(names), "" if len(names) == 1 else "s", ", ".join(names)))
            return
        for n in names:
            # - lanes/<name>.md: <outcome> <anything but words> <reason>
            if not re.search(r"(?im)^[ ]{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+[`*_]*lanes/" + re.escape(n) +
                             r"\.md[`*_]*[ \t]*:[`*_ \t]*(?:confirmed|refuted|unresolved)\b[^\w\n]*\w[^\n]*\w", body):
                self.fail("report.md ## Lanes does not say what became of lanes/%s.md (one item per lane, also one that "
                          "left no file: - lanes/<name>.md: confirmed, refuted or unresolved - <reason>)" % n)
        self.facts["lanes"] = len(names)

    def report(self):
        if not os.path.isfile(os.path.join(self.case, "report.md")):
            self.fail("report.md is missing")
            return
        text = self.read("report.md")
        heads = [h.strip() for h in re.findall(r"(?m)^##[ \t]+(.+?)[ \t]*#*[ \t]*$", text)]
        missing = [s for s in SECTIONS if not any(h.lower() == s.lower() for h in heads)]
        if missing:
            self.fail("report.md lacks section%s %s" % ("" if len(missing) == 1 else "s", ", ".join(missing)))
        body = section_body(text, "Findings")
        if body is None:
            return
        items = re.split(r"(?m)^(?=[ ]{0,3}(?:[-*+]|\d+[.)])[ \t]+)", body)
        items = [i for i in items if re.match(r"[ ]{0,3}(?:[-*+]|\d+[.)])[ \t]+", i)]
        if not items:
            items = [i for i in re.split(r"(?m)^(?=###[ \t])", body) if i.startswith("###")]
        if not items:
            self.fail("report.md Findings lists no findings (list items or ### headings)")
            return
        bare = sum(1 for i in items if not CITE_RE.search(i))
        if bare:
            self.fail("%d of %d findings cite no evidence as (evidence: dumps/<file> line <n>) or (evidence: "
                      "roots/<n>/<path> line <n>)" % (bare, len(items)))
        self.facts["findings"] = len(items)

    def fix_brief(self):
        """fix-brief.md goes to an agent that edits code, so it has "## " blocks and each one cites
        evidence (citations() resolves it). What a block asks for, and any text before the first
        block, is for the reviewer to judge."""
        if not os.path.isfile(os.path.join(self.case, "fix-brief.md")):
            return
        blocks = re.split(r"(?m)^##(?=[ \t])", self.read("fix-brief.md"))[1:]
        bare = sum(1 for b in blocks if not CITE_RE.search(b))
        if not blocks:
            self.fail("fix-brief.md has no block: write one '## ' section per confirmed finding, with its evidence")
        elif bare:
            self.fail("%d of %d blocks (## sections) of fix-brief.md cite no evidence: one per confirmed finding, and "
                      "nothing else under a ## heading" % (bare, len(blocks)))

    def dump_lines(self, ref):
        """(lines, what is wrong) for dumps/<file>."""
        p = os.path.join(self.case, "dumps", ref[len("dumps/"):])
        if os.path.islink(p) or not os.path.isfile(p):
            return 0, "which does not exist"
        with open(p, "rb") as fh:
            return sum(1 for _ in fh), ""

    def root_lines(self, ref):
        """(lines, what is wrong) for roots/<n>/<path>. The file may change after
        the case, so the log keeps its sha256."""
        _, n, rel = ref.split("/", 2)
        if not tc.citeable(rel):
            return 0, "which cannot be cited (no . or .. or empty segments, no link, tag, scheme or escape in the path)"
        if int(n) > len(self.roots):
            return 0, "but the case has no such read root (case.json lists %d)" % len(self.roots)
        root = os.path.realpath(self.roots[int(n) - 1])
        real = os.path.realpath(os.path.join(root, rel))
        try:
            if guard.in_store(root) or guard.contains_store(root) or guard.in_store(real):
                return 0, "but that read root is in or contains the samples store"
        except guard.Deny as e:
            return 0, "but the samples store cannot be told apart: %s" % e.reason
        if not tc.under(real, root):
            return 0, "which leads outside its read root"
        if tc.under(guard.norm(real), guard.norm(os.path.realpath(self.case))):
            return 0, "but the case's own files are no evidence: cite the original"
        if not os.path.isfile(real):
            return 0, "which does not exist"
        digest, lines, last = hashlib.sha256(), 0, b"\n"
        try:
            with open(real, "rb") as fh:
                for block in iter(lambda: fh.read(1 << 20), b""):
                    digest.update(block)
                    lines += block.count(b"\n")
                    last = block[-1:]
        except OSError as e:
            return 0, "which cannot be read (%s)" % type(e).__name__
        self.log("cited %s sha256 %s" % (ref, digest.hexdigest()))
        return lines + (last != b"\n"), ""

    def citations(self, rels):
        n_ok = 0
        for rel in rels:
            if rel not in PROSE:
                continue
            text = self.read(rel)
            if LANE_CITE_RE.search(text):
                self.fail("%s cites lanes/: lane files are not evidence, cite the original dump or read-root line" % rel)
            elif len(re.findall(r"\(evidence:", text)) != len(CITE_RE.findall(text)):
                self.fail("%s has a malformed (evidence: ...) citation" % rel)
            for group in CITE_RE.findall(text):
                for ref, n in ONE_CITE_RE.findall(group):
                    if ref not in self.cited:
                        self.cited[ref] = self.dump_lines(ref) if ref.startswith("dumps/") else self.root_lines(ref)
                    count, wrong = self.cited[ref]
                    if wrong:
                        self.fail("%s cites %s, %s" % (rel, safe(ref), wrong))
                    elif int(n) < 1 or int(n) > count:
                        self.fail("%s cites %s line %s, but it has %d lines" % (rel, safe(ref), n, count))
                    else:
                        n_ok += 1
        self.facts["citations"] = n_ok
        self.facts["root_files"] = sum(1 for ref, (_, wrong) in self.cited.items()
                                       if ref.startswith("roots/") and not wrong)

    def prose(self, rel):
        """The text of a prose file as the indicator and link checks see it: in a
        citation, the path of a read-root file that was found is replaced by a plain word, because
        a real path can look like a domain or an address (lib/$foo.pl, logs/10.1.2.3/syslog).
        Only there: the same name anywhere else, and a path that was not found, are checked."""
        def ref(m):
            found = m.group(1).startswith("roots/") and not self.cited.get(m.group(1), (0, "?"))[1]
            return "roots/file line " + m.group(2) if found else m.group(0)
        return CITE_RE.sub(lambda m: ONE_CITE_RE.sub(ref, m.group(0)), self.read(rel))

    def defanged(self, rels):
        live = 0
        for rel in rels:
            if rel not in PROSE:
                continue
            if len(self.read(rel)) > WHOLE_BYTES:
                self.fail("%s is over 100 KiB, too long to check: shorten or split it" % rel)
                continue
            raw = text = self.prose(rel)
            text = normalised(text)
            for name, rx in (("URL", URL_RE), ("IPv4", IPV4_RE), ("IPv6", None), ("domain", DOMAIN_RE),
                             ("email", EMAIL_RE)):
                def found(t):
                    if rx is None:
                        return ipv6_hits(t)
                    if rx is URL_RE:
                        return [m.group(0) for m in rx.finditer(t)
                                if not (m.group(1) and m.group(1).lower() in DEFANGED_SCHEMES)]
                    if rx is DOMAIN_RE:
                        return [h for h in rx.findall(t) if tld_ok(h)]
                    return rx.findall(t)
                # as rendered (entities and escapes decoded), else as written
                hits = found(text) or found(raw)
                if hits:
                    live += len(hits)
                    self.fail("%s has %d live %s indicator%s (defang prose: hxxp, 203.0.113[.]5, evil[.]com, "
                              "user[@]evil[.]com; literal ones go in iocs.json or rules/)"
                              % (rel, len(hits), name, "" if len(hits) == 1 else "s"))
        self.facts["defanged"] = live == 0

    def images(self, rels):
        """Links, images and raw HTML in prose files (rules and iocs.json are not rendered)."""
        for rel in rels:
            if rel not in PROSE:
                continue
            if len(self.read(rel)) > WHOLE_BYTES:
                continue  # failed as too long by defanged()
            text = self.prose(rel)
            if LINK_RE.search(text) or LINK_RE.search(normalised(text)):
                self.fail("%s has a markdown link, image or link definition: deliverables carry no hyperlinks "
                          "(write sources as defanged text)" % rel)
            if raw_html(text):
                self.fail("%s has raw HTML or an autolink (a '<' followed by a letter, /, ! or ?): write &lt; "
                          "to quote markup" % rel)

    def iocs(self, rels):
        if "iocs.json" in rels:
            try:
                data = json.loads(self.read("iocs.json"))
            except ValueError:
                self.fail("iocs.json is not valid JSON")
                return
            if cites_lanes(data):
                self.fail("iocs.json cites lanes/: lane files are not evidence, cite the original line")

    def yara(self, rels, meta):
        rules = [r for r in rels if r.endswith(".yar")]
        if not rules:
            return
        if not broker.installed("yara"):
            self.note("yara not verified (not installed)")
            return
        samples = meta.get("samples") or []
        if not samples:
            self.fail("YARA rules but no case samples to test them against")
            return
        corpus = []
        try:
            cdir = (tc.load_config(self.repo).get("threat-crew") or {}).get("clean_corpus", "")
        except ValueError:
            cdir = ""
        if cdir:
            cdir = os.path.realpath(os.path.expanduser(cdir))
            for base, _, names in os.walk(cdir):
                corpus += [os.path.join(base, n) for n in sorted(names)]
            corpus = [p for p in corpus if os.path.isfile(p) and not os.path.islink(p)][:500]
        for r in rules:
            path = os.path.join(self.case, r)
            try:
                broker.check_yara_rules(path)
            except broker.Bad:
                self.fail("%s: include, or an import outside the allow-list (%s)" % (r, ", ".join(broker.YARA_IMPORTS)))
                continue
            hit = False
            for sha in samples:
                try:
                    out, rc, trailer = broker.run_profile("yara", broker.sample_checked(sha), path, self.repo)
                except broker.Bad as e:
                    self.log("yara could not run: %s" % e)
                    self.fail("%s: yara could not run (see the log)" % r)
                    break
                self.log("yara %s on %s: rc %s, %s" % (r, sha[:12], rc, trailer))
                if rc != 0:
                    self.fail("%s does not compile or yara failed (exit %s)" % (r, rc))
                    break
                if out.strip():
                    hit = True
            else:
                if not hit:
                    self.fail("%s matches none of the case's samples" % r)
            false = 0
            for p in corpus:
                try:
                    out, rc, _ = broker.run_profile("yara", p, path, self.repo)
                except broker.Bad:
                    continue
                if rc == 0 and out.strip():
                    false += 1
            if false:
                self.fail("%s matches %d file%s of the clean corpus" % (r, false, "" if false == 1 else "s"))
        self.facts["yara"] = "checked" + (" incl. clean corpus (%d files)" % len(corpus) if corpus else "")

    def sigma(self, rels):
        rules = [r for r in rels if r.endswith(".yml")]
        if not rules:
            return
        if not broker.installed("sigma-check"):
            self.note("sigma not verified (sigma-cli not installed)")
            return
        for r in rules:
            try:
                out, rc, trailer = broker.run_profile("sigma-check", None, os.path.join(self.case, r), self.repo)
            except broker.Bad as e:
                self.log("sigma could not run: %s" % e)
                self.fail("%s: sigma could not run (see the log)" % r)
                continue
            self.log("sigma check %s: rc %s %s" % (r, rc, trailer))
            if rc != 0:
                self.fail("%s fails sigma check" % r)
        self.facts["sigma"] = "checked"

    def review(self, rels):
        root, how = sa_root(self.repo)
        if not root:
            self.fail("security-advisor not found (SECURITY_ADVISOR_ROOT or the plugin cache): the Mythos review "
                      "cannot be proven")
            return
        env = [k for k in ("SECURITY_ADVISOR_ROOT", "SECURITY_ADVISOR_HOME", "SECURITY_ADVISOR_MODEL")
               if os.environ.get(k)]
        self.facts["sa"] = root + (" (env override: %s)" % ",".join(env) if env else "")
        deliverables = [r for r in rels if tc.analyst_file_ok(r)]
        models, done = set(), 0
        for rel in deliverables:
            p = os.path.realpath(os.path.join(self.case, rel))
            with open(p, "rb") as f:
                data = f.read()
            lines = data.split(b"\n")
            if lines and lines[-1] == b"":
                lines.pop()
            if len(data) > WHOLE_BYTES or len(lines) > WHOLE_LINES or any(len(x) > WHOLE_LINE_BYTES for x in lines):
                self.fail("%s is too long for the reviewer to read whole in one Read (100 KiB, 2000 lines, 2000 "
                          "bytes a line): split it" % rel)
                continue
            mine = hashlib.sha256(data).hexdigest()
            try:
                r = subprocess.run([sys.executable, "-I", "-X", "utf8", os.path.join(root, "bin", "security_hooks.py"),
                                    "confirmed", p], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, timeout=60)
                out = r.stdout.decode("utf-8", "replace").strip().splitlines()
                first, code = (out[0] if out else ""), r.returncode
            except (OSError, subprocess.SubprocessError) as e:
                first, code = "NOT-CONFIRMED could not run (%s)" % type(e).__name__, 1
            self.log("confirmed %s: exit %s: %s" % (rel, code, first))
            m = re.match(r"^CONFIRMED ([0-9a-f]{64}) (\S+) (\S+)$", first)
            if code != 0 or not m:
                self.fail("%s not reviewed: %s" % (rel, safe(first or "no answer (security-advisor older than 0.3.0?)",
                                                              120)))
                continue
            if m.group(1) != mine:
                self.fail("%s: the review on record is for other bytes" % rel)
                continue
            if "mythos" not in m.group(2).lower():
                self.fail("%s: reviewed by %s, not a Mythos model" % (rel, safe(m.group(2), 60)))
                continue
            models.add(m.group(2))
            done += 1
            if rel == "report.md":
                self.facts["report_sha"] = mine
        self.facts["reviewed"] = "%d/%d deliverables reviewed by %s" % (done, len(deliverables),
                                                                         ",".join(sorted(safe(x, 60) for x in models))
                                                                         or "nobody")

    def remotes(self):
        try:
            allowed = tc.config_list((tc.load_config(self.repo).get("threat-crew") or {}).get("remotes", ""))
        except ValueError as e:
            self.fail(str(e))
            return
        out = self.git("remote", "-v").stdout.decode("utf-8", "replace")
        urls = sorted({ln.split()[1] for ln in out.splitlines() if len(ln.split()) >= 2})
        if not urls:
            self.facts["remotes"] = "none"
            return
        unknown = [u for u in urls if u not in allowed]
        if unknown:
            self.fail("git remote%s not listed in .threat-crew/config remotes: %s"
                      % ("" if len(unknown) == 1 else "s", ", ".join(safe(u, 100) for u in unknown)))
        unverified = []
        for u in urls:
            m = re.match(r"^(?:https://|ssh://git@|git@)(github\.com|gitlab\.com)[:/]([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+?)"
                         r"(?:\.git)?/?$", u)
            tool = {"github.com": "gh", "gitlab.com": "glab"}.get(m.group(1)) if m else None
            exe = broker.find_exe((tool,)) if tool else None
            if not exe:
                unverified.append(safe(u, 100))
                continue
            path = m.group(2)
            cmd = ([exe, "repo", "view", path, "--json", "visibility", "-q", ".visibility"] if tool == "gh"
                   else [exe, "repo", "view", path, "--output", "json"])
            try:
                r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   timeout=30)
                text = r.stdout.decode("utf-8", "replace")
                vis = text.strip().upper() if tool == "gh" else str(json.loads(text).get("visibility", "")).upper()
            except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
                vis, r = "", None
            if not vis or (r is not None and r.returncode != 0):
                self.fail("could not confirm that %s is private (%s failed)" % (safe(u, 100), tool))
            elif vis != "PRIVATE":
                self.fail("remote %s is %s, not private: case work never goes to a public repo"
                          % (safe(u, 100), vis.lower()))
        self.facts["remotes"] = "private" if not unverified else "privacy not verified for %s" % ", ".join(unverified)


def _ver(path):
    v = os.path.basename(os.path.normpath(path))
    return tuple(int(x) if x.isdigit() else -1 for x in re.split(r"[.\-+]", v))


def sa_root(repo):
    """(root, how): the INSTALLED security-advisor, never one relative to this plugin."""
    env = os.environ.get("SECURITY_ADVISOR_ROOT")
    if env:
        return (env, "env") if os.path.isfile(os.path.join(env, "bin", "security_hooks.py")) else (None, "env")
    cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    cands = []
    try:
        with open(os.path.join(cfg, "plugins", "installed_plugins.json"), encoding="utf-8") as f:
            data = json.load(f)
        plugins = data.get("plugins", data) if isinstance(data, dict) else {}
        for key, entries in plugins.items():
            if not str(key).startswith("security-advisor@"):
                continue
            for e in entries if isinstance(entries, list) else [entries]:
                if not isinstance(e, dict):
                    continue
                if e.get("scope") == "user" or os.path.realpath(str(e.get("projectPath") or "/nonexistent")) == repo:
                    p = str(e.get("installPath") or "")
                    if os.path.isfile(os.path.join(p, "bin", "security_hooks.py")):
                        cands.append(p)
    except (OSError, ValueError, AttributeError):
        pass
    how = "installed"
    if not cands:
        how = "cache"
        cands = [os.path.dirname(os.path.dirname(p)) for p in
                 glob.glob(os.path.join(glob.escape(cfg), "plugins", "cache", "*", "security-advisor", "*", "bin",
                                        "security_hooks.py"))]
    cands = [c for c in cands if os.path.realpath(c) != os.path.realpath(tc.ROOT)]
    if not cands:
        return None, how
    return sorted(cands, key=_ver)[-1], how


def main(argv):
    a, rest = {}, list(argv[1:])
    while rest:
        k = rest.pop(0)
        if k in ("--case", "--repo", "--log") and rest:
            a[k] = rest.pop(0)
        else:
            print("GATE: USAGE: case_gate.py --case <slug> --repo <dir> --log <file>")
            return 2
    slug, repo, logf = a.get("--case", ""), a.get("--repo", ""), a.get("--log", os.devnull)
    if not tc.SLUG_RE.match(slug) or not repo:
        print("GATE: USAGE: --case <slug> and --repo <dir> are required")
        return 2
    repo = os.path.realpath(repo)
    g = Gate(repo, slug, logf)
    g.log("### case-gate: %s case %s" % (tc.now_iso(), slug))
    if not os.path.isdir(g.case) or os.path.islink(g.case):
        print("GATE: FAIL %s: no case folder cases/%s/; log %s" % (slug, slug, logf))
        return 1
    meta = g.metadata()
    rels = g.files()
    g.settings()
    g.dumps_ignored()
    g.lanes()
    g.report()
    g.fix_brief()
    g.citations(rels)
    g.defanged(rels)
    g.images(rels)
    g.iocs(rels)
    g.yara(rels, meta)
    g.sigma(rels)
    g.review(rels)
    g.remotes()
    f = g.facts
    if g.fails:
        more = " (+%d more)" % (len(g.fails) - 4) if len(g.fails) > 4 else ""
        print("GATE: FAIL %s: %s%s; log %s" % (slug, "; ".join(g.fails[:4]), more, logf))
        return 1
    parts = ["%s, %s, isolation %s" % (f.get("case_type"), f.get("use"), f.get("isolation")),
             "report sha256 %s" % f.get("report_sha", "?")[:16], f.get("reviewed", "review ?"),
             "security-advisor %s" % f.get("sa", "?"),
             "%d findings, %d citations resolved" % (f.get("findings", 0), f.get("citations", 0)) +
             (" (%d read-root file%s, sha256 in the log)" % (f["root_files"], "" if f["root_files"] == 1 else "s")
              if f.get("root_files") else ""),
             "prose IOCs defanged", "yara %s" % f.get("yara", "none"), "sigma %s" % f.get("sigma", "none"),
             "remotes %s" % f.get("remotes", "?")]
    if f.get("lanes"):
        parts.insert(5, "%d lane%s accounted for" % (f["lanes"], "" if f["lanes"] == 1 else "s"))
    notes = ("; " + "; ".join(g.notes)) if g.notes else ""
    print("GATE: PASS %s (%s)%s; log %s" % (slug, "; ".join(parts), notes, logf))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
