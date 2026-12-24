"""Which network client, if any, a shell command line would run (guard.py's rule
for Bash in a THREAT_CREW=on session). Python 3.9+ standard library only.

network_client(cmd) returns the client's name, or "" for none. It looks at
command words only: the first word of every simple command, after pipes, lists,
subshells, substitutions, assignments and redirections, and behind the wrappers
below (sudo, env, xargs, timeout, sh -c, find -exec and the like). A client named
in an argument, a quoted string, a comment or a here-document is no command.
Behind a wrapper with a syntax of its own (LOOSE) any later word counts as one.

An accident guard on text, not a shell: a client started by an interpreter
(python -c), a script, an alias, a variable or git is not seen. Where a
construct is broken, nested too deep or too much work to follow, the answer
leans to "yes".
"""

import re

CLIENTS = frozenset((
    "curl", "wget", "wget2", "nc", "nc.openbsd", "nc.traditional", "ncat", "netcat", "socat", "telnet", "ftp", "sftp",
    "scp", "ssh", "dig", "nslookup", "host", "whois", "ping", "ping6", "traceroute", "traceroute6", "nmap", "aria2c",
    "http", "https", "xh", "lynx", "w3m", "tftp", "mosh", "ssh-keyscan", "smbclient", "drill", "sendmail"))
HUBS = ("gh", "glab")
SHELLS = ("sh", "bash", "zsh", "dash", "ksh", "ash", "fish")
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
    "noglob": ("", (), 0), "nocorrect": ("", (), 0), "sandbox-exec": ("fnpD", (), 0), "chroot": ("ugG", (), 1),
    "sshpass": ("pfdP", (), 0), "proxychains": ("f", (), 0), "proxychains4": ("f", (), 0),
}
# Commands that run another one, or a string, in a syntax not worth a table: any
# later word that is a client counts, and so does one in a string they are given.
LOOSE = ("su", "runuser", "arch", "script", "flock", "strace", "unshare", "pwsh")
# The words worth reading on from there; what the other wrappers run is a later word as well.
READ_ON = CLIENTS.union(HUBS, SHELLS, ("openssl", "getent", "rsync", "eval", "trap", "watch"))
RESERVED = ("if", "then", "elif", "else", "while", "until", "do", "!", "{", "}")
FIND_EXEC = ("-exec", "-execdir", "-ok", "-okdir")
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
REMOTE_RE = re.compile(r"^(?:rsync://|[^/]*:)")
REDIR_RE = re.compile(r"<<<|<<-|<<|<>|<&|>>|>&|>\||<|>")
SOCKET_RE = re.compile(r"^/dev/(tcp|udp)/")
PLAIN_RE = re.compile(r"""[^\\'"$\x60\s#|&;()<>]+""")  # text that means nothing to the shell, read at once
QUOTED_RE = re.compile(r"""[^\\"$\x60]+""")
HOSTS_RE = re.compile(r"^a?hosts(?:v[46])?$")
MAX_DEPTH = 12
MAX_WORK = 4000000  # characters and words read more than once, in all: input built to be slow stops here
TOO_DEEP, TOO_MUCH = "nested too deep to follow", "too much to follow"


class TooMuch(Exception):
    pass


class Work:
    """What the analysis of one command line has cost so far."""

    def __init__(self):
        self.spent = 0

    def add(self, n):
        self.spent += n
        if self.spent > MAX_WORK:
            raise TooMuch()


class Command:
    """One simple command: its words, redirection targets and here-documents."""

    def __init__(self):
        self.words, self.targets, self.stdin, self.pipe = [], [], [], False


class Parser:
    """Splits a command line into simple commands (Parser(text, work).commands)."""

    def __init__(self, text, work):
        self.t, self.i, self.n, self.work = text, 0, len(text), work
        self.commands, self.heredocs = [], []
        work.add(self.n)
        self.run("")

    def substitutions(self, text):
        """Reads what a text substitutes (an arithmetic expression, a here-document body)."""
        inner = Parser.__new__(Parser)
        inner.t, inner.i, inner.n, inner.work = text, 0, len(text), self.work
        inner.commands, inner.heredocs = self.commands, []
        self.work.add(inner.n)
        inner.double("")

    def run(self, stop):
        """Reads commands up to the closing stop (")" or none at all)."""
        cmd, word, quoted, want = Command(), None, False, ""
        in_test, cases = False, 0  # between [[ and ]]; case statements still open

        def end_word():
            nonlocal word, quoted, want, in_test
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
                if in_test:
                    in_test = quoted or text != "]]"
                else:
                    in_test = text == "[[" and all(w in RESERVED for w in cmd.words)
                cmd.words.append(text)
            word, quoted, want = None, False, ""

        def end_command(pipe=False):
            nonlocal cmd, want, in_test, cases
            end_word()
            want, in_test = "", False
            cmd.pipe = pipe
            first = next((w for w in cmd.words if w not in RESERVED), "")
            if first == "case" and cmd.words[-1] != "esac":
                cases += 1
            elif first == "esac":
                cases = max(0, cases - 1)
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
            if in_test and c in "|&;()<>" and word and len(word) < 4 and "".join(word) == "]]" and not quoted:
                end_word()  # "]];" and the like close the test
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
                if stop == ")" and cases < 1:
                    return
                self.drop_pattern(last)  # in $(case x in a) ...) the first ")" ends a pattern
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
        self.commands += Parser(inner, self.work).commands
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
                    break
                if depth == 0:
                    self.substitutions(self.t[self.i + 2:j - 1])
                    self.i = j + 1
                    return True
            j += 1
        self.work.add(j - self.i)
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
            self.work.add(self.i - start)
            if end is None:  # never closed: read the rest as commands rather than skip it
                self.i = start
                break
            body = self.t[start:end]
            cmd.stdin.append(body)
            if expands:
                self.substitutions(body)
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
        if a == "-" and name == "env":  # env - is env -i
            args.pop(0)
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


def _shell(args, stdin, depth, work):
    """sh, bash, ...: the -c string, or what it reads as a script on stdin."""
    args, code = list(args), False
    while args and args[0][:1] in ("-", "+") and len(args[0]) > 1:
        a = args.pop(0)
        if a.startswith("--"):
            if a.startswith("--command="):  # fish
                return _scan(a.split("=", 1)[1], depth + 1, work)
            code = code or a == "--command"
            if a in ("--rcfile", "--init-file") and args:
                args.pop(0)
            continue
        if ("o" in a or "O" in a) and args:
            args.pop(0)
        code = code or "c" in a
        if a == "-s":
            args = []
    if code:
        return _scan(args[0], depth + 1, work) if args else ""
    if args and args[0] != "-":
        return ""  # a script file
    return _script(stdin, depth, work)


def _script(stdin, depth, work):
    """What a shell reads on stdin, as far as the command line shows it."""
    for text in stdin:
        hit = _scan(text, depth + 1, work)
        if hit:
            return hit
    return ""


def _loose(name, words, stdin, depth, work):
    """What a LOOSE wrapper may run: any of its words, or a string given to an option."""
    before = ""
    for k, w in enumerate(words):
        text = w if before.startswith("-") else w.split("=", 1)[1] if w.startswith("--") and "=" in w else ""
        if w.startswith("-") and not w.startswith("--"):
            text = w[2:]  # -c'curl x'
        hit = _scan(text, depth + 1, work) if text else ""
        if not hit and _name(w) in READ_ON:
            hit = _client(words[k:], [], depth, work)
        if hit:
            return hit
        before = w
    return _script(stdin, depth, work) if name in ("su", "runuser", "pwsh") else ""


def _name(word):
    name = word.rsplit("/", 1)[-1].lower()
    return name[:-4] if name.endswith(".exe") else name


def _hub_ok(words):
    """True for the two gh and glab commands the gate and the user need. "auth status"
    takes no option but --hostname: -t and --show-token print the token."""
    if words[:2] == ["repo", "view"]:
        return True
    rest = words[2:]
    return words[:2] == ["auth", "status"] and (
        not rest or len(rest) == 1 and rest[0].startswith("--hostname=")
        or len(rest) == 2 and rest[0] == "--hostname" and not rest[1].startswith("-"))


def _client(words, stdin, depth, work):
    """The network client these words run, or ""."""
    work.add(len(words))
    words, i = list(words), 0
    while i < len(words):
        w, i = words[i], i + 1
        if ASSIGN_RE.match(w) or w in RESERVED:
            continue
        name, rest = _name(w), words[i:]
        if name in CLIENTS:
            return name
        if name in HUBS:
            return "" if _hub_ok(rest) else name
        if name == "openssl":
            return "openssl s_client" if rest[:1] == ["s_client"] else ""
        if name == "getent":
            return "getent hosts" if any(HOSTS_RE.match(a) for a in rest) else ""
        if name == "rsync":
            return "rsync" if any(REMOTE_RE.match(a) for a in rest if not a.startswith("-")) else ""
        if name in SHELLS:
            return _shell(rest, stdin, depth, work)
        if name in LOOSE:
            return _loose(name, rest, stdin, depth, work)
        if name == "eval":
            return _scan(" ".join(rest), depth + 1, work)
        if name == "function" or (name == "coproc" and rest[1:2] and rest[1] in RESERVED):
            i += 1  # function f { ..., coproc NAME { ...: the body follows the name
            continue
        if name == "trap":
            return _scan(rest[0], depth + 1, work) if rest else ""
        if name == "find":
            for k, a in enumerate(rest):
                if a in FIND_EXEC:
                    end = next((j for j in range(k + 1, len(rest)) if rest[j] in (";", "+")), len(rest))
                    hit = _client(rest[k + 1:end], [], depth, work)
                    if hit:
                        return hit
            return ""
        if name not in WRAPPERS:
            return ""
        work.add(len(rest))
        words, i = _unwrap(name, rest), 0
    return ""


def _scan(text, depth, work):
    if depth > MAX_DEPTH:
        return TOO_DEEP
    for cmd in Parser(text, work).commands:
        for target in cmd.targets:
            m = SOCKET_RE.match(target)
            if m:
                return "/dev/" + m.group(1)
        hit = _client(cmd.words, cmd.stdin, depth, work)
        if hit:
            return hit
    return ""


def network_client(cmd):
    """The network client this command line would run, "" for none."""
    try:
        return _scan(cmd, 0, Work())
    except RecursionError:
        return TOO_DEEP
    except TooMuch:
        return TOO_MUCH
