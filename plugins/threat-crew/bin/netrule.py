"""Which network client, if any, a shell command line would run (guard.py's rule
for Bash in a THREAT_CREW=on session). Python 3.9+ standard library only.

network_client(cmd) returns the client's name, or "" for none. It looks at
command words only: the first word of every simple command, after pipes, lists,
subshells, substitutions, assignments and redirections, and behind the wrappers
below (sudo, env, xargs, timeout, sh -c, find -exec and the like). A client named
in an argument, a quoted string, a comment or a here-document is no command.

An accident guard on text, not a shell: a client started by an interpreter
(python -c), a script, an alias, a variable or git is not seen. Where a
construct is broken or nested too deep to follow, the answer leans to "yes".
"""

import re

CLIENTS = frozenset((
    "curl", "wget", "wget2", "nc", "nc.openbsd", "nc.traditional", "ncat", "netcat", "socat", "telnet", "ftp", "sftp",
    "scp", "ssh", "dig", "nslookup", "host", "whois", "ping", "ping6", "traceroute", "traceroute6", "nmap"))
HUBS = {"gh": (("repo", "view"), ("auth", "status")), "glab": (("repo", "view"), ("auth", "status"))}
SHELLS = ("sh", "bash", "zsh", "dash", "ksh")
# Commands that run another one: (short options that take a value, long ones that
# take it as the next word, operands before the command).
WRAPPERS = {
    "sudo": ("ugpCDRTUrth", ("--user", "--group", "--prompt", "--close-from", "--chdir", "--chroot", "--host",
                             "--command-timeout", "--other-user", "--role", "--type"), 0),
    "doas": ("uC", (), 0),
    "env": ("uCSP", ("--unset", "--chdir", "--split-string"), 0),
    "command": ("", (), 0), "builtin": ("", (), 0), "exec": ("a", (), 0), "nohup": ("", (), 0), "setsid": ("", (), 0),
    "nice": ("n", ("--adjustment",), 0), "ionice": ("cnpPu", ("--class", "--classdata"), 0),
    "time": ("fo", ("--format", "--output"), 0),
    "timeout": ("ks", ("--kill-after", "--signal"), 1), "gtimeout": ("ks", ("--kill-after", "--signal"), 1),
    "stdbuf": ("ioe", ("--input", "--output", "--error"), 0), "caffeinate": ("tw", (), 0),
    "xargs": ("adEILnPsRSJ", ("--arg-file", "--delimiter", "--max-lines", "--max-args", "--max-procs", "--max-chars",
                              "--process-slot-var"), 0),
    "parallel": ("jnNLPS", ("--jobs", "--max-args", "--max-procs", "--sshlogin"), 0),
    "watch": ("n", ("--interval",), 0), "coproc": ("", (), 0), "busybox": ("", (), 0),
}
RESERVED = ("if", "then", "elif", "else", "while", "until", "do", "!", "{", "}")
FIND_EXEC = ("-exec", "-execdir", "-ok", "-okdir")
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
REMOTE_RE = re.compile(r"^(?:rsync://|[^/]*:)")
REDIR_RE = re.compile(r"<<<|<<-|<<|<>|<&|>>|>&|>\||<|>")
SOCKET_RE = re.compile(r"^/dev/(tcp|udp)/")
PLAIN_RE = re.compile(r"""[^\\'"$\x60\s#|&;()<>]+""")  # text that means nothing to the shell, read at once
QUOTED_RE = re.compile(r"""[^\\"$\x60]+""")
MAX_DEPTH = 12
TOO_DEEP = "nested too deep to follow"


class Command:
    """One simple command: its words, redirection targets and here-documents."""

    def __init__(self):
        self.words, self.targets, self.stdin, self.pipe = [], [], [], False


class Parser:
    """Splits a command line into simple commands (Parser(text).commands)."""

    def __init__(self, text):
        self.t, self.i, self.n = text, 0, len(text)
        self.commands, self.heredocs = [], []
        self.run("")

    def run(self, stop):
        """Reads commands up to the closing stop (")" or none at all)."""
        cmd, word, quoted, want = Command(), None, False, ""

        def end_word():
            nonlocal word, quoted, want
            if word is None:
                return
            text = "".join(word)
            if want in ("<<", "<<-"):
                self.heredocs.append((text, want == "<<-", not quoted, cmd))
            elif want == "<<<":
                cmd.stdin.append(text)
            elif want:
                cmd.targets.append(text)
            else:
                cmd.words.append(text)
            word, quoted, want = None, False, ""

        def end_command(pipe=False):
            nonlocal cmd, want
            end_word()
            want = ""
            cmd.pipe = pipe
            if cmd.words or cmd.targets:
                self.commands.append(cmd)
            cmd = Command()

        def add(text):
            nonlocal word
            word = [] if word is None else word
            word.append(text)

        t = self.t
        while self.i < self.n:
            c = t[self.i]
            nxt = t[self.i + 1] if self.i + 1 < self.n else ""
            in_test = cmd.words[:1] == ["[["] and "]]" not in cmd.words
            if c == "\\":
                if nxt != "\n":
                    add(nxt)
                    quoted = True
                self.i += 2
            elif c == "'":
                end = t.find("'", self.i + 1)
                end = self.n if end < 0 else end
                add(t[self.i + 1:end])
                quoted = True
                self.i = end + 1
            elif c == '"':
                self.i += 1
                add(self.double('"'))
                quoted = True
            elif c == "$":
                add(self.dollar())
            elif c == "\x60":
                add(self.backtick())
            elif c in " \t\r":
                end_word()
                self.i += 1
            elif c == "\n":
                end_command()
                self.i += 1
                self.bodies()
            elif c == "#" and word is None:
                end = t.find("\n", self.i)
                self.i = self.n if end < 0 else end
            elif in_test and c in "|&;()<>":
                add(c)
                self.i += 1
            elif c in "<>" and nxt == "(":
                self.i += 2
                self.run(")")
                add("()")
            elif c in "<>" or (c == "&" and nxt == ">"):
                if word is not None and "".join(word).isdigit() and not quoted:
                    word = None  # the descriptor number of the redirection
                end_word()
                self.i += c == "&"
                want = REDIR_RE.match(t, self.i).group(0)
                self.i += len(want)
            elif c == "(" and not want and word is not None and ASSIGN_RE.match("".join(word)) and t[self.i - 1] == "=":
                self.i += 1
                self.array()
                add("()")
            elif c == "(":
                end_command()
                if nxt == "(" and self.arithmetic():
                    continue
                self.i += 1
                self.run(")")
            elif c == ")":
                last = cmd
                end_command()
                self.i += 1
                if stop == ")":
                    return
                self.drop_pattern(last)
            elif c in "|&;":
                end_command(c == "|" and nxt not in "|&" if nxt else c == "|")
                self.i += 1
            else:
                run = PLAIN_RE.match(t, self.i)
                add(run.group(0) if run else c)
                self.i = run.end() if run else self.i + 1
        end_command()

    def drop_pattern(self, last):
        """A ")" that closes nothing ends a pattern of a case statement: the
        single words before it, joined by "|", are no commands."""
        while self.commands and self.commands[-1] is last and len(last.words) == 1:
            self.commands.pop()
            last = self.commands[-1] if self.commands and self.commands[-1].pipe else None

    def double(self, stop):
        """The text of a double-quoted string (or, with no stop, of a here-document
        body) up to its end; what it substitutes is read as commands."""
        out = []
        while self.i < self.n:
            c = self.t[self.i]
            if c == stop:
                self.i += 1
                break
            if c == "\\":
                out.append(self.t[self.i + 1:self.i + 2])
                self.i += 2
            elif c == "$":
                out.append(self.dollar())
            elif c == "\x60":
                out.append(self.backtick())
            else:
                run = QUOTED_RE.match(self.t, self.i)
                out.append(run.group(0) if run else c)
                self.i = run.end() if run else self.i + 1
        return "".join(out)

    def dollar(self):
        """What follows a "$": a substitution (read as commands), a parameter
        expansion, $'...', or just the character."""
        t, i = self.t, self.i
        if t.startswith("$(", i):
            self.i += 1
            if t.startswith("$((", i) and self.arithmetic():
                return "$(())"
            self.i += 1
            self.run(")")
            return "$()"
        if t.startswith("$" + "{", i):
            self.i += 2
            while self.i < self.n and t[self.i] != "}":
                c = t[self.i]
                if c == "\\":
                    self.i += 2
                elif c == "'" and t.find("'", self.i + 1) > 0:
                    self.i = t.find("'", self.i + 1) + 1
                elif c == '"':
                    self.i += 1
                    self.double('"')
                elif c == "$":
                    self.dollar()
                elif c == "\x60":
                    self.backtick()
                else:
                    self.i += 1
            self.i += 1
            return "$" + "{}"
        if t.startswith("$'", i):
            end = i + 2
            while end < self.n and t[end] != "'":
                end += 2 if t[end] == "\\" else 1
            self.i = end + 1
            return t[i + 2:end]
        self.i += 1
        return "$"

    def backtick(self):
        end = self.i + 1
        while end < self.n and self.t[end] != "\x60":
            end += 2 if self.t[end] == "\\" else 1
        inner = re.sub(r"\\([\\$\x60])", r"\1", self.t[self.i + 1:end])
        self.i = end + 1
        self.commands += Parser(inner).commands
        return "$()"

    def arithmetic(self):
        """At "((": skips an arithmetic expression, reading what it substitutes.
        False, with nothing skipped, when the brackets do not close as "))"."""
        depth, j = 0, self.i
        while j < self.n:
            if self.t[j] == "(":
                depth += 1
            elif self.t[j] == ")":
                depth -= 1
                if depth == 1 and self.t[j + 1:j + 2] != ")":
                    return False
                if depth == 0:
                    inner = Parser.__new__(Parser)
                    inner.t, inner.i, inner.n = self.t[self.i + 2:j - 1], 0, max(0, j - 3 - self.i)
                    inner.commands, inner.heredocs = self.commands, []
                    inner.double("")
                    self.i = j + 1
                    return True
            j += 1
        return False

    def array(self):
        """The words of an array assignment, up to its ")"."""
        while self.i < self.n:
            c = self.t[self.i]
            self.i += 1
            if c == ")":
                return
            if c == "\\":
                self.i += 1
            elif c == "'":
                end = self.t.find("'", self.i)
                self.i = self.n if end < 0 else end + 1
            elif c == '"':
                self.double('"')
            elif c == "$":
                self.i -= 1
                self.dollar()
            elif c == "\x60":
                self.i -= 1
                self.backtick()

    def bodies(self):
        """The here-document bodies that start after this newline."""
        for name, tabs, expands, cmd in self.heredocs:
            start, end = self.i, None
            while self.i < self.n:
                stop = self.t.find("\n", self.i)
                stop = self.n if stop < 0 else stop
                line = self.t[self.i:stop]
                if (line.lstrip("\t") if tabs else line) == name:
                    end = self.i
                    self.i = min(self.n, stop + 1)
                    break
                self.i = stop + 1
            if end is None:  # never closed: read the rest as commands rather than skip it
                self.i = start
                break
            body = self.t[start:end]
            cmd.stdin.append(body)
            if expands:
                inner = Parser.__new__(Parser)
                inner.t, inner.i, inner.n = body, 0, len(body)
                inner.commands, inner.heredocs = self.commands, []
                inner.double("")
        self.heredocs = []


def _unwrap(name, args):
    """The words a wrapper runs. A value given to an unknown option is taken for
    the command, so the tables above matter."""
    short, long_opts, operands = WRAPPERS[name]
    args = list(args)
    while args:
        a = args[0]
        if a == "--":
            args.pop(0)
            break
        if a.startswith("--"):
            args.pop(0)
            if a in long_opts and args:
                value = args.pop(0)
                if a == "--split-string":
                    return ["eval", value] + args
            elif a.startswith("--split-string="):
                return ["eval", a.split("=", 1)[1]] + args
            continue
        if not a.startswith("-") or a == "-":
            break
        args.pop(0)
        if name == "command" and re.match(r"^-[pvV]*[vV]", a):
            return []  # command -v only looks a name up
        for k, letter in enumerate(a[1:], 1):
            if letter in short:
                value = a[k + 1:]
                if not value and args:
                    value = args.pop(0)
                if name == "env" and letter == "S":
                    return ["eval", value] + args
                break
    if name == "watch":
        return ["eval"] + args
    return args[operands:]


def _shell(args, stdin, depth):
    """sh, bash, ...: the -c string, or what it reads as a script on stdin."""
    args, code = list(args), False
    while args and args[0][:1] in ("-", "+") and len(args[0]) > 1:
        a = args.pop(0)
        if a.startswith("--"):
            if a in ("--rcfile", "--init-file") and args:
                args.pop(0)
            continue
        if ("o" in a or "O" in a) and args:
            args.pop(0)
        code = code or "c" in a
        if a == "-s":
            args = []
    if code:
        return _scan(args[0], depth + 1) if args else ""
    if args and args[0] != "-":
        return ""  # a script file
    for text in stdin:
        hit = _scan(text, depth + 1)
        if hit:
            return hit
    return ""


def _client(words, stdin, depth):
    """The network client these words run, or ""."""
    words = list(words)
    while words:
        w = words.pop(0)
        if ASSIGN_RE.match(w) or w in RESERVED:
            continue
        name = w.rsplit("/", 1)[-1].lower()
        name = name[:-4] if name.endswith(".exe") else name
        if name in CLIENTS:
            return name
        if name in HUBS:
            return "" if tuple(words[:2]) in HUBS[name] else name
        if name == "openssl":
            return "openssl s_client" if words[:1] == ["s_client"] else ""
        if name == "rsync":
            return "rsync" if any(REMOTE_RE.match(a) for a in words if not a.startswith("-")) else ""
        if name in SHELLS:
            return _shell(words, stdin, depth)
        if name == "eval":
            return _scan(" ".join(words), depth + 1)
        if name == "function":  # function f { ...: the body follows the name
            words = words[1:]
            continue
        if name == "trap":
            return _scan(words[0], depth + 1) if words else ""
        if name == "find":
            for k, a in enumerate(words):
                if a in FIND_EXEC:
                    end = next((j for j in range(k + 1, len(words)) if words[j] in (";", "+")), len(words))
                    hit = _client(words[k + 1:end], [], depth)
                    if hit:
                        return hit
            return ""
        if name not in WRAPPERS:
            return ""
        words = _unwrap(name, words)
    return ""


def _scan(text, depth):
    if depth > MAX_DEPTH:
        return TOO_DEEP
    for cmd in Parser(text).commands:
        for target in cmd.targets:
            m = SOCKET_RE.match(target)
            if m:
                return "/dev/" + m.group(1)
        hit = _client(cmd.words, cmd.stdin, depth)
        if hit:
            return hit
    return ""


def network_client(cmd):
    """The network client this command line would run, "" for none."""
    try:
        return _scan(cmd, 0)
    except RecursionError:
        return TOO_DEEP
