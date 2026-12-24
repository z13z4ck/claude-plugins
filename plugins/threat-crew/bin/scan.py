#!/usr/bin/env python3
r"""threat-crew scanner: pattern rules over the source code and configuration in a
case's read roots. Python 3.9+ standard library only.

  scan.py --case <slug> [--root <n>] [--repo <dir>]

Reads every read root of the case (or only roots/<n>) and writes, per root,
  cases/<slug>/dumps/scan-root<n>.txt     one block of lines per finding, citeable as
                                          "(evidence: dumps/scan-root<n>.txt line <n>)"
  cases/<slug>/dumps/scan-root<n>.sarif   the same findings as SARIF 2.1.0
Exit 0 when it ran (with or without findings), 2 on a usage error or a refusal.

A heuristic baseline: every rule looks at one line at a time and knows nothing
about data flow. It only reads: it starts nothing, has no network code, follows
no symlink and never enters the samples store. Caps on files, sizes, line
length, findings and time keep it finite; a "CUT:" line says what a cap left out.

The evidence shows only the words a rule matched, never the text around them,
and nothing of a secret: a source tree is full of both hostile text and live
keys. File names are escaped like the extractor's.

The rules, the manifest list, the skip lists and the .env check are ported from
opencode-security's scanner.ts (https://github.com/z13z4ck/opencode-security,
MIT License, Copyright (c) 2026 Aziz (z13z4ck)). Changed here: patterns that could
backtrack for long are rewritten, crypto.createHash with a literal strong hash
is no hit, and an f-string that holds the SQL statement is one.
"""

import json
import os
import re
import stat
import sys
import time

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import guard  # noqa: E402
import tc_common as tc  # noqa: E402

MAX_FILES = 5000
MAX_FILE_BYTES = 1000000
MAX_LINE = 4000       # characters of a line that are checked
MAX_PER_FILE = 15     # findings of one rule in one file
MAX_FINDINGS = 500    # findings listed for one root, most severe first
MAX_SECONDS = 60      # for the whole run
SEVERITIES = ("critical", "high", "medium", "low")
GAP = " [...] "

JS = r"\.(?:[cm]?[jt]sx?)\Z"
YAML = r"(?i)\.ya?ml\Z"
TERRAFORM = r"(?i)\.(?:tf|tfvars)\Z"
DOCKERFILE = r"(?i)(?:\A|/)Dockerfile(?:\.[^/]+)?\Z"
SLASH_COMMENT = r"^\s*(?://|\*)"
HASH_COMMENT = r"^\s*#"
ANY_COMMENT = r"^\s*(?://|#|\*)"


class Rule:
    """pattern: what a line must match; its groups, and nothing else of the line,
    are the evidence. hints: lower-case texts of which a file must hold one for
    the pattern to match at all. secret: the evidence is only "[REDACTED]"."""

    def __init__(self, rid, category, severity, confidence, cwe, title, message, fix, pattern, hints, files=None,
                 ignore=None, secret=False, flags=0):
        self.id, self.category, self.severity, self.confidence, self.cwe = rid, category, severity, confidence, cwe
        self.title, self.message, self.fix, self.hints, self.secret = title, message, fix, hints, secret
        # ASCII: \b, \s and \w mean what they mean in the JavaScript the rules come from
        self.match = pattern if callable(pattern) else self._regex(re.compile(pattern, re.ASCII | flags))
        self.files = re.compile(files, re.ASCII) if files else None
        self.ignore = re.compile(ignore, re.ASCII) if ignore else None

    def _regex(self, rx):
        def match(line):
            m = rx.search(line)
            if not m:
                return None
            shown = GAP.join(g for g in m.groups() if g)
            return ("%s = [REDACTED]" % shown if shown else "[REDACTED]") if self.secret else shown
        return match


SQL_WORD_RE = re.compile(r"\b(SELECT|INSERT\s+INTO|UPDATE|DELETE\s+FROM|WHERE)\b", re.ASCII | re.I)
SQL_PARTS = ((re.compile(r"\+\s*(?:req\.|request\.|params|input|user)", re.ASCII | re.I), "+ ..."),
             (re.compile(r"\$\{[^}]+\}"), "$" + "{...}"),
             (re.compile(r"%s", re.I), "%s"),
             (re.compile(r"f['\"](?:[^'\"{]|\{\})*\{[^}]", re.I), "f\"{...}\""))
FSTRING_RE = re.compile(r"\b(?:f|rf|fr)(\"\"\"|'''|\"|')", re.ASCII | re.I)


def sql_match(line):
    """A SQL word, then text put into the statement, with no ";" between; or an
    f-string that holds both. Goes over the line once per part."""
    pos, brace = 0, line.rfind("}") + 1
    while True:
        word = SQL_WORD_RE.search(line, pos)
        if not word:
            break
        end = line.find(";", word.end())
        end = len(line) if end < 0 else end
        for rx, shown in SQL_PARTS:
            # up to the last "}", so a search for "{...}" never runs to the end in vain
            if rx.search(line, word.end(), min(end, brace) if "{" in shown else end):
                return word.group(1) + GAP + shown
        pos = end
    pos = 0
    while True:
        start = FSTRING_RE.search(line, pos)
        if not start:
            return None
        end = line.find(start.group(1), start.end())
        end = len(line) if end < 0 else end
        word = SQL_WORD_RE.search(line, start.end(), end)
        if word and re.search(r"\{[^{}]", line[start.end():end]):
            return "f\"" + word.group(1) + GAP + "{...}\""
        pos = end + len(start.group(1))


SECRET_SHAPES = {
    "secret-aws-access-key": r"\b(?:AKIA|ASIA|AGPA|AIDA|AROA|AIPA|ANPA|ANVA)[0-9A-Z]{16}\b",
    "secret-github-token": r"\b(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{20,})\b",
    "secret-slack-token": r"\bxox[abprs]-[A-Za-z0-9-]{10,}\b",
    "secret-stripe-key": r"\b[rs]k_(?:live|test)_[A-Za-z0-9]{16,}\b",
    "secret-google-api-key": r"\bAIza[0-9A-Za-z_-]{35}\b",
    "secret-llm-api-key": r"\b(?:sk-ant-[A-Za-z0-9_-]{20,}|sk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{20,})\b",
    "secret-jwt": r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b",
}
# The same shapes in a file name. There "_" may touch a token, so only a letter or a digit does not bound
# one. And ordinary names (task-management-dashboard) have the look of the two sk shapes, so those need a digit.
NAME_SHAPES = dict(SECRET_SHAPES, **{
    "secret-stripe-key": r"\b[rs]k_(?:live|test)_(?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{16,}\b",
    "secret-llm-api-key": r"\bsk-(?:(?:ant|proj|svcacct|admin)-(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{20,}"
                          r"|(?:[A-Za-z0-9]+-){0,4}(?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{20,})\b",
})
SECRET_IN_NAME_RE = re.compile("|".join(p.replace(r"\b", "(?<![A-Za-z0-9])", 1).replace(r"\b", "(?![A-Za-z0-9])")
                                        for p in NAME_SHAPES.values()))
ENV_RULE = Rule(
    "env-file-committed", "secrets", "medium", "medium", "CWE-538", "Environment file with values in the tree",
    "A .env file with KEY=VALUE entries is in the tree. Check that it is not committed to git.",
    "Add .env files to .gitignore, commit only a .env.example, and rotate any committed values.", lambda line: None, ())

RULES = (
    # secrets
    Rule("secret-private-key", "secrets", "critical", "high", "CWE-798", "Private key material in source",
         "A PEM private key block was found in a file of the tree.",
         "Remove the key, rotate it, and load it from a secret manager or environment injection.",
         r"-----BEGIN (?:[A-Z0-9 ]* )?PRIVATE\x20KEY(?: BLOCK)?-----", ("-----begin ",), secret=True),
    Rule("secret-aws-access-key", "secrets", "high", "high", "CWE-798", "AWS access key ID",
         "A string with the shape of an AWS access key ID was found.",
         "Confirm whether it is live, rotate it, and move credentials out of the repository.",
         SECRET_SHAPES["secret-aws-access-key"],
         ("akia", "asia", "agpa", "aida", "aroa", "aipa", "anpa", "anva"), secret=True),
    Rule("secret-github-token", "secrets", "high", "high", "CWE-798", "GitHub token",
         "A GitHub personal access or fine-grained token was found.",
         "Revoke the token, issue a scoped replacement, and store it outside the repository.",
         SECRET_SHAPES["secret-github-token"], ("ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_"), secret=True),
    Rule("secret-slack-token", "secrets", "high", "high", "CWE-798", "Slack token", "A Slack API token was found.",
         "Rotate the token in Slack and load it from a secret store.",
         SECRET_SHAPES["secret-slack-token"], ("xox",), secret=True),
    Rule("secret-stripe-key", "secrets", "high", "high", "CWE-798", "Stripe secret key",
         "A Stripe secret or restricted key was found.",
         "Roll the key in the Stripe dashboard and keep it server-side in a secret store.",
         SECRET_SHAPES["secret-stripe-key"], ("k_live_", "k_test_"), secret=True),
    Rule("secret-google-api-key", "secrets", "medium", "high", "CWE-798", "Google API key",
         "A Google API key was found.",
         "Restrict the key by API and origin, or rotate it and load it from configuration.",
         SECRET_SHAPES["secret-google-api-key"], ("aiza",), secret=True),
    Rule("secret-llm-api-key", "secrets", "high", "high", "CWE-798", "LLM provider API key",
         "An Anthropic- or OpenAI-shaped API key was found.",
         "Rotate the key with the provider and move it into a secret manager.",
         SECRET_SHAPES["secret-llm-api-key"], ("sk-",), secret=True),
    Rule("secret-jwt", "secrets", "medium", "medium", "CWE-798", "JSON Web Token",
         "A JWT literal was found; it may be a test fixture or a live credential.",
         "Check whether the token is live, avoid committing real tokens, and prefer short-lived test tokens.",
         SECRET_SHAPES["secret-jwt"], ("eyj",), secret=True),
    Rule("secret-assignment", "secrets", "high", "medium", "CWE-798", "Hardcoded credential assignment",
         "A password, secret, token or API key is assigned a literal value.",
         "Read the value from the environment or a secret store; rotate it if it was ever committed.",
         r"\b(password|passwd|pwd|secret|api[_-]?key|access[_-]?key|auth[_-]?token|client[_-]?secret|"
         r"private[_-]?key)\b\s*[:=]\s*['\"][^'\"\s]{8,}['\"]",
         ("password", "passwd", "pwd", "secret", "key", "token"),
         ignore=r"(?i)(?:example|sample|placeholder|change[-_ ]?me|your[-_ ]|dummy|fake|test[-_ ]?(?:pass|key|secret)|xxx+|"
                r"redacted|<[^<>]+>|\$\{|process\.env|os\.environ|getenv|env\(|config\.|settings\.|undefined|null|true|false)",
         secret=True, flags=re.I),
    # injection and unsafe code
    Rule("js-eval", "injection", "medium", "medium", "CWE-95", "Dynamic code evaluation",
         "eval() or new Function() executes a string as code.",
         "Replace dynamic evaluation with explicit parsing or a constrained interpreter.",
         r"\b(eval\s*\(|new\s+Function\s*\()", ("eval", "function"), JS, SLASH_COMMENT),
    Rule("js-command-injection", "injection", "high", "medium", "CWE-78", "Possible command injection",
         "A child process is started through a shell with an argument that is not a literal.",
         "Use execFile or spawn with an argument array, or validate and escape every dynamic part.",
         r"\b((?:child_process\.)?(?:exec|execSync)\s*\()[^)]*(\+|\$\{)", ("exec",), JS, SLASH_COMMENT),
    Rule("js-shell-true", "injection", "medium", "medium", "CWE-78", "Shell option enabled",
         "spawn() or execFile() is called with shell: true, which enables shell metacharacter injection.",
         "Avoid shell: true and pass arguments as an array.", r"\b(shell\s*:\s*true)\b", ("shell",), JS),
    Rule("py-command-injection", "injection", "high", "medium", "CWE-78", "Possible command injection",
         "os.system() or a process API with shell=True is used.",
         "Use subprocess with a list of arguments and shell=False; never interpolate untrusted input.",
         r"\b(?:(os\.system\s*\()|(subprocess\.(?:call|run|Popen|check_output)\s*\()[^)]*(shell\s*=\s*True))",
         ("os.system", "subprocess."), r"\.py\Z", HASH_COMMENT),
    Rule("sql-string-interpolation", "injection", "high", "medium", "CWE-89", "SQL query built by string interpolation",
         "A SQL statement is put together by concatenation or formatting instead of placeholders.",
         "Use parameterized queries or a query builder with bound parameters.",
         sql_match, ("select", "insert", "update", "delete", "where"), r"\.(?:[cm]?[jt]sx?|py|php|rb|java|go|cs)\Z",
         ANY_COMMENT),
    Rule("js-xss-sink", "xss", "medium", "medium", "CWE-79", "Unsafe HTML sink",
         "innerHTML, document.write() or dangerouslySetInnerHTML writes HTML that may contain untrusted input.",
         "Use textContent or a sanitizer (DOMPurify, say) before injecting HTML.",
         r"(dangerouslySetInnerHTML|\.innerHTML\s*=|document\.write\s*\()", ("innerhtml", "document.write"),
         r"\.(?:[cm]?[jt]sx?|html?)\Z", SLASH_COMMENT),
    Rule("insecure-tls", "crypto", "medium", "high", "CWE-295", "TLS certificate verification disabled",
         "Certificate verification is disabled for outbound connections.",
         "Enable verification and configure a trusted CA bundle instead.",
         r"(rejectUnauthorized\s*:\s*false|NODE_TLS_REJECT_UNAUTHORIZED\s*=\s*['\"]?0|verify\s*=\s*False|"
         r"InsecureSkipVerify\s*:\s*true)|\b(curl)\s[^\n]*-[a-zA-Z]*k\b",
         ("rejectunauthorized", "node_tls", "verify", "curl"), None, ANY_COMMENT),
    Rule("py-unsafe-deserialization", "deserialization", "high", "medium", "CWE-502", "Unsafe deserialization",
         "pickle.loads() or yaml.load() without SafeLoader can execute code from untrusted data.",
         "Use json or yaml.safe_load(); never deserialize untrusted pickle data.",
         r"\b(pickle\.loads?\s*\(|yaml\.load\s*\((?![^)\n]*SafeLoader))", ("pickle", "yaml"), r"\.py\Z", HASH_COMMENT),
    Rule("java-deserialization", "deserialization", "medium", "medium", "CWE-502",
         "Unsafe deserialization or execution primitive",
         "ObjectInputStream, Runtime.exec or unserialize() may process untrusted data.",
         "Use allow-listed deserialization filters or safe formats such as JSON.",
         r"\b(ObjectInputStream|Runtime\.getRuntime\(\)\.exec\s*\(|unserialize\s*\()",
         ("objectinputstream", "runtime", "unserialize"), r"\.(?:java|php)\Z", ANY_COMMENT),
    Rule("weak-hash", "crypto", "low", "medium", "CWE-327", "Weak hash algorithm",
         "MD5 or SHA-1 is used, or the algorithm is not a literal; avoid them for integrity, signatures and passwords.",
         "Use SHA-256 or better for integrity and a password KDF (argon2, bcrypt, scrypt) for passwords.",
         r"(hashlib\.(?:md5|sha1)\s*\(|createHash\s*\(\s*['\"](?:md5|sha1)['\"]\s*\)|crypto\.createHash\s*\((?!\s*['\"])|"
         r"MessageDigest\.getInstance\s*\(\s*[\"'](?:MD5|SHA-?1)[\"'])", ("hashlib", "createhash", "messagedigest"),
         None, ANY_COMMENT, flags=re.I),
    Rule("flask-debug", "misconfiguration", "low", "medium", "CWE-489", "Debug mode enabled",
         "Debug mode can expose an interactive debugger and stack traces in production.",
         "Disable debug mode in deployed environments and control it with an environment variable.",
         r"\b(?:(app\.run\s*\()[^)]*(debug\s*=\s*True)|(DEBUG\s*=\s*True))", ("debug",), r"\.py\Z"),
    # infrastructure as code
    Rule("docker-user-root", "containers", "low", "high", "CWE-250", "Container runs as root",
         "The Dockerfile sets USER root.", "Create a non-root user and add a USER instruction before the entrypoint.",
         r"^\s*(USER\s+(?:root|0))\s*\Z", ("user",), DOCKERFILE, flags=re.I),
    Rule("docker-latest-tag", "containers", "low", "medium", "CWE-1357", "Unpinned base image",
         "FROM uses :latest or no tag, so builds are not reproducible.",
         "Pin the base image by version and ideally by digest.",
         r"^\s*(FROM)\s+(?!scratch\b)[^\s:@]+(:latest)?(?:\s+AS\s+\S+)?\s*\Z", ("from",), DOCKERFILE, flags=re.I),
    Rule("k8s-privileged", "containers", "high", "high", "CWE-250", "Privileged container",
         "privileged: true grants full host device and capability access.",
         "Set privileged: false and grant only the required Linux capabilities.",
         r"^\s*(privileged\s*:\s*true)\s*\Z", ("privileged",), YAML, flags=re.I),
    Rule("k8s-host-namespace", "containers", "medium", "high", "CWE-250", "Host namespace shared",
         "hostNetwork, hostPID or hostIPC exposes host resources to the pod.",
         "Remove the host namespace flag unless it is strictly required.",
         r"^\s*(host(?:Network|PID|IPC)\s*:\s*true)\s*\Z", ("host",), YAML, flags=re.I),
    Rule("k8s-privilege-escalation", "containers", "medium", "high", "CWE-250", "Privilege escalation allowed",
         "allowPrivilegeEscalation: true lets a process gain more privileges than its parent.",
         "Set allowPrivilegeEscalation: false and drop ALL capabilities.",
         r"^\s*(allowPrivilegeEscalation\s*:\s*true)\s*\Z", ("allowprivilege",), YAML, flags=re.I),
    Rule("docker-socket-mount", "containers", "high", "high", "CWE-250", "Docker socket mounted",
         "Mounting /var/run/docker.sock gives the container root-equivalent control of the host.",
         "Avoid mounting the Docker socket; use a restricted proxy or a rootless alternative.",
         r"(/var/run/docker\.sock)", ("docker.sock",), YAML),
    Rule("terraform-open-ingress", "cloud", "high", "medium", "CWE-284", "Ingress open to the internet",
         "A security group or firewall rule names 0.0.0.0/0.",
         "Restrict the CIDR range to known networks; put public services behind a load balancer or WAF.",
         r"(0\.0\.0\.0/0)", ("0.0.0.0/0",), TERRAFORM, r"^\s*(?:#|//)"),
    Rule("terraform-public-storage", "cloud", "high", "high", "CWE-284", "Public storage or database",
         "A storage bucket or database is configured as publicly accessible.",
         "Disable public access and use signed URLs or private networking.",
         r"(acl\s*=\s*\"public-read\"|publicly_accessible\s*=\s*true)", ("public",), TERRAFORM, flags=re.I),
    Rule("gha-pull-request-target", "ci", "high", "medium", "CWE-829", "pull_request_target workflow",
         "pull_request_target runs with repository secrets and a write token on fork PRs.",
         "Use pull_request, or avoid checking out and executing PR code with secrets in scope.",
         r"^\s*(pull_request_target)\s*:", ("pull_request_target",), YAML),
    Rule("gha-write-all", "ci", "medium", "high", "CWE-250", "Workflow has write-all permissions",
         "GITHUB_TOKEN is granted write access to every scope.",
         "Declare minimal per-job permissions (contents: read and so on).",
         r"^\s*(permissions\s*:\s*write-all)\s*\Z", ("write-all",), YAML),
)

SKIP_DIRS = frozenset(("node_modules", ".git", "dist", "build", "vendor", ".venv", "venv", "__pycache__", ".next", ".nuxt",
                       "target", "coverage", ".opencode", ".cache"))
SKIP_FILES = frozenset(("package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb", "Cargo.lock",
                        "poetry.lock", "Pipfile.lock", "composer.lock", "go.sum"))
BINARY = frozenset((
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".bmp", ".pdf", ".zip", ".gz", ".tgz", ".bz2", ".xz", ".7z", ".rar",
    ".tar", ".mp3", ".mp4", ".mov", ".avi", ".wav", ".ogg", ".woff", ".woff2", ".ttf", ".otf", ".eot", ".so", ".dll", ".dylib",
    ".exe", ".bin", ".class", ".jar", ".wasm", ".db", ".sqlite", ".sqlite3", ".pyc", ".o", ".a"))
MANIFESTS = {
    "package.json": ("npm", "npm audit --omit=dev"), "requirements.txt": ("pip", "pip-audit -r requirements.txt"),
    "pyproject.toml": ("python", "pip-audit"), "Pipfile": ("pipenv", "pipenv check"),
    "go.mod": ("go", "govulncheck ./..."), "Cargo.toml": ("cargo", "cargo audit"),
    "Gemfile": ("ruby", "bundle audit check --update"), "composer.json": ("composer", "composer audit"),
    "pom.xml": ("maven", "mvn org.owasp:dependency-check-maven:check"),
    "build.gradle": ("gradle", "gradle dependencyCheckAnalyze"),
    "build.gradle.kts": ("gradle", "gradle dependencyCheckAnalyze"),
}
SAFE_ENV = frozenset((".env.example", ".env.sample", ".env.template", ".env.dist"))
ENV_ENTRY_RE = re.compile(r"^(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*\s*=\s*\S", re.ASCII)


class Bad(Exception):
    pass


class OutOfTime(Exception):
    pass


def shown(path):
    """A path under the root as the output prints it: one line, no control, bidi or
    undecodable characters, and no token in a file name."""
    path = SECRET_IN_NAME_RE.sub("[REDACTED]", path)
    path = tc.escape_text(path).replace("\n", "\\x0a").replace("\t", "\\x09")
    return re.sub("[\ud800-\udfff]", lambda m: "\\u%04x" % ord(m.group(0)), path)


def scannable(name):
    return not (name in SKIP_FILES or os.path.splitext(name)[1].lower() in BINARY or name.endswith((".min.js", ".map")))


def plural(n, word):
    return "%d %s%s" % (n, word, "" if n == 1 else "s")


class Scan:
    """One read root."""

    def __init__(self, root, n, deadline):
        self.root, self.n, self.deadline = root, n, deadline
        self.findings, self.total = [], dict.fromkeys(SEVERITIES, 0)
        self.manifests, self.skipped_dirs = [], {}
        self.files = self.by_name = self.binary = self.unread = self.special = 0
        self.big = self.long_lines = self.more = 0
        self.cut = []

    def clock(self):
        if time.monotonic() >= self.deadline:
            raise OutOfTime()

    def add(self, rule, rel, line, evidence):
        self.total[rule.severity] += 1
        self.findings.append((SEVERITIES.index(rule.severity), rel, line, rule.id, rule,
                              re.sub(r"\s+", " ", evidence).strip()))
        if len(self.findings) > 4 * MAX_FINDINGS:
            self.keep_worst()

    def keep_worst(self):
        self.findings.sort(key=lambda f: f[:4])
        del self.findings[MAX_FINDINGS:]

    def run(self):
        try:
            self.walk()
        except OutOfTime:
            self.cut.append("stopped after %d seconds; the rest of the tree was not scanned" % MAX_SECONDS)
        self.keep_worst()
        found = sum(self.total.values())
        if self.big:
            self.cut.append("%s over %d bytes not read" % (plural(self.big, "file"), MAX_FILE_BYTES))
        if self.long_lines:
            self.cut.append("%s longer than %d characters checked only up to there"
                            % (plural(self.long_lines, "line"), MAX_LINE))
        if self.more:
            self.cut.append("%s of a rule that already had %d in the same file" % (plural(self.more, "more hit"),
                                                                                   MAX_PER_FILE))
        if found > len(self.findings):
            self.cut.append("only the first %d of %d findings are listed, most severe first" % (len(self.findings), found))

    def walk(self):
        queue, at = [""], 0
        while at < len(queue):
            self.clock()
            rel_dir, at = queue[at], at + 1
            try:
                with os.scandir(os.path.join(self.root, rel_dir)) as it:
                    entries = sorted(it, key=lambda e: e.name)
            except OSError:
                self.unread += 1
                continue
            for e in entries:
                self.clock()
                rel = rel_dir + "/" + e.name if rel_dir else e.name
                try:
                    if e.is_symlink():
                        self.special += 1
                    elif e.is_dir(follow_symlinks=False):
                        if e.name in SKIP_DIRS:
                            self.skipped_dirs[e.name] = self.skipped_dirs.get(e.name, 0) + 1
                        else:
                            queue.append(rel)
                    elif not e.is_file(follow_symlinks=False):
                        self.special += 1
                    elif not scannable(e.name):
                        self.by_name += 1
                    elif self.files >= MAX_FILES:
                        self.cut.append("stopped after %d files; the rest of the tree was not scanned" % MAX_FILES)
                        return
                    else:
                        self.file(rel, e.name)
                except OSError:
                    self.unread += 1

    def file(self, rel, name):
        # opened without following a symlink or waiting on a pipe put there meanwhile
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        with os.fdopen(os.open(os.path.join(self.root, rel), flags), "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode):
                self.special += 1
                return
            if st.st_size > MAX_FILE_BYTES:
                self.big += 1
                return
            data = f.read(MAX_FILE_BYTES)
        if b"\0" in data[:1024]:
            self.binary += 1
            return
        self.files += 1
        text = data.decode("utf-8", "replace")
        lines = [ln[:-1] if ln.endswith("\r") else ln for ln in text.split("\n")]  # not splitlines(): Read counts "\n"
        self.long_lines += sum(1 for ln in lines if len(ln) > MAX_LINE)
        lines = [ln[:MAX_LINE] for ln in lines]
        if name in MANIFESTS:
            self.manifests.append((rel, name))
        if (name == ".env" or name.startswith(".env.")) and name not in SAFE_ENV:
            keys = sum(1 for ln in lines if ENV_ENTRY_RE.match(ln.strip()))
            if keys:
                self.add(ENV_RULE, rel, 1, "%d KEY=VALUE %s (not shown)" % (keys, "entry" if keys == 1 else "entries"))
        low = text.lower()
        for rule in RULES:
            if rule.files and not rule.files.search(rel) or not any(h in low for h in rule.hints):
                continue
            hits = 0
            for i, ln in enumerate(lines, 1):
                self.clock()
                evidence = rule.match(ln)
                if evidence is None or (rule.ignore and rule.ignore.search(ln)):
                    continue
                hits += 1
                if hits <= MAX_PER_FILE:
                    self.add(rule, rel, i, evidence)
                else:
                    self.more += 1

    # --- output ---------------------------------------------------------------

    def counts(self):
        found = sum(self.total.values())
        return plural(found, "finding") + (" (%s)" % ", ".join("%s %d" % (s, self.total[s]) for s in SEVERITIES
                                                                if self.total[s]) if found else "")

    def text(self):
        out = ["threat-crew scan of roots/%d" % self.n,
               "A heuristic baseline: pattern rules over single lines, not a proof of anything, neither of a flaw nor of "
               "its absence.",
               "Confirm every hit in the code before you report it, and look for what no rule here can see: authorisation, "
               "business logic, races, data flow.",
               "Evidence is only the words a rule matched; [...] stands for text of the file, and secrets are never shown.",
               "scanned: %s" % plural(self.files, "file"),
               "not scanned: %d by name or type (lock files, images, archives, minified code), %d binary, %d symlinks or "
               "special files, %d unreadable; folders: %s"
               % (self.by_name, self.binary, self.special, self.unread,
                  ", ".join("%s (%d)" % kv for kv in sorted(self.skipped_dirs.items())) or "none")]
        out += ["CUT: " + c for c in self.cut]
        if self.manifests:
            out.append("dependency manifests (no audit was run; run one yourself, outside this session):")
            out += ["  roots/%d/%s (%s): %s" % (self.n, shown(rel), MANIFESTS[name][0], MANIFESTS[name][1])
                    for rel, name in sorted(self.manifests)[:200]]
        out.append("findings: " + (self.counts() if self.findings else "no rule matched"))
        for i, (_, rel, line, _, rule, evidence) in enumerate(self.findings, 1):
            path = shown(rel)
            out += ["", "[%d] %s | %s | confidence %s | %s" % (i, rule.id, rule.severity, rule.confidence, rule.cwe),
                    "at: roots/%d/%s line %d%s" % (self.n, path, line, "" if path == rel and tc.citeable(rel) else
                                                   " (this path cannot be cited: cite this line of the dump)"),
                    "what: %s. %s" % (rule.title, rule.message),
                    "evidence: %s" % evidence,
                    "fix: %s" % rule.fix]
        return "\n".join(out) + "\n"

    def sarif(self):
        level = {"critical": "error", "high": "error", "medium": "warning", "low": "note"}
        rules = [{"id": r.id, "name": r.title, "shortDescription": {"text": r.title}, "fullDescription": {"text": r.message},
                  "help": {"text": r.fix}, "defaultConfiguration": {"level": level[r.severity]},
                  "properties": {"tags": [r.category, r.cwe], "severity": r.severity, "confidence": r.confidence}}
                 for r in RULES + (ENV_RULE,)]
        results = [{"ruleId": rule.id, "level": level[rule.severity],
                    "message": {"text": "%s: %s" % (rule.title, rule.message)},
                    "locations": [{"physicalLocation": {
                        "artifactLocation": {"uri": uri(shown(rel)), "uriBaseId": "ROOT%d" % self.n},
                        "region": {"startLine": line, "snippet": {"text": evidence}}}}],
                    "properties": {"severity": rule.severity, "confidence": rule.confidence, "cwe": [rule.cwe]}}
                   for _, rel, line, _, rule, evidence in self.findings]
        return json.dumps({
            "$schema": "https://json.schemastore.org/sarif-2.1.0.json", "version": "2.1.0",
            "runs": [{"tool": {"driver": {"name": "threat-crew",
                                          "informationUri": "https://github.com/z13z4ck/claude-plugins", "rules": rules}},
                      "originalUriBaseIds": {"ROOT%d" % self.n: {"description": {"text": "roots/%d of the case" % self.n}}},
                      "invocations": [{"executionSuccessful": True, "toolExecutionNotifications": [
                          {"level": "warning", "message": {"text": c}} for c in self.cut]}],
                      "results": results}]}, indent=1) + "\n"


def uri(path):
    return "".join(chr(b) if re.match(r"[A-Za-z0-9._~/-]", chr(b)) else "%%%02X" % b for b in path.encode("utf-8"))


def main(argv):
    a, rest = {}, list(argv[1:])
    while rest:
        k = rest.pop(0)
        if k in ("--case", "--root", "--repo") and rest:
            a[k] = rest.pop(0)
        else:
            sys.stderr.write("usage: scan.py --case <slug> [--root <n>] [--repo <dir>]\n")
            return 2
    try:
        repo = tc.repo_root(a.get("--repo") or os.getcwd())
        if not repo:
            raise Bad("run it in the case repo (a git repository)")
        meta, why = tc.load_case(repo, a.get("--case", ""))
        if meta is None:
            raise Bad(why)
        roots = meta.get("read_roots") or []
        if not roots:
            raise Bad("the case has no read root to scan (case.py new --read-root)")
        which = a.get("--root")
        if which is not None and not (re.match(r"^[1-9][0-9]{0,2}\Z", which) and int(which) <= len(roots)):
            raise Bad("--root must be from 1 to %d, the case's read roots" % len(roots))
        picked = [int(which)] if which else list(range(1, len(roots) + 1))
        for n in picked:  # all of them are checked before anything is read
            real = os.path.realpath(roots[n - 1])
            if not os.path.isdir(real):
                raise Bad("roots/%d is not a directory any more" % n)
            try:
                if guard.in_store(real) or guard.contains_store(real):
                    raise Bad("roots/%d is in or contains the samples store" % n)
            except guard.Deny as e:
                raise Bad(e.reason)
        dumps = tc.dumps_dir(repo, a["--case"])
        deadline = time.monotonic() + MAX_SECONDS
        for n in picked:
            s = Scan(os.path.realpath(roots[n - 1]), n, deadline)
            s.run()
            tc.write_fixed(dumps, "scan-root%d.txt" % n, s.text())
            tc.write_fixed(dumps, "scan-root%d.sarif" % n, s.sarif())
            print("roots/%d: %s in %s: dumps/scan-root%d.txt, dumps/scan-root%d.sarif"
                  % (n, s.counts(), plural(s.files, "scanned file"), n, n))
            for c in s.cut:
                print("roots/%d CUT: %s" % (n, c))
    except (Bad, ValueError) as e:
        sys.stderr.write("scan.py: %s\n" % e)
        return 2
    except OSError as e:
        sys.stderr.write("scan.py: %s\n" % type(e).__name__)
        return 2
    print("A heuristic baseline: the analyst confirms each hit in the code.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
