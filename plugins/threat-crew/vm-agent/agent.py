#!/usr/bin/python3 -I
"""threat-crew VM agent: the forced command for the analysis VM's broker user.

sshd runs it for every connection of the broker key (authorized_keys
restrict,command="/opt/tc/agent.py" and ForceCommand); the client's command
arrives in SSH_ORIGINAL_COMMAND and only these are accepted:

  put <sha256>                     sample on stdin -> <root>/in/<sha256> (0400);
                                   the hash is verified, size capped at 64 MiB
  run <profile> <sha256> [<arg>]   run one allow-listed profile on a stored sample
  list                             stored samples: <sha256> <size>
  wipe                             delete every stored sample and work directory
  profiles                         the allow-listed profiles installed here
  selftest                         egress check (a DNS lookup and outbound TCP
                                   connects must FAIL) plus tool versions

Anything else is refused on stderr with exit 2. The command is limited to
[a-z0-9 _-] and 512 bytes, profiles and arguments are allow-listed, and argv is
never passed to a shell. Outputs are capped at 2 MiB and stripped of control
characters; the Mac side treats them as untrusted text all the same.

The VM is the containment, not this script: run it in a guest whose egress is
denied outside the guest (docs/hyperv-setup.md), restored from a clean
checkpoint before each case. Python 3 standard library only. Paths default to
/srv/tc and /opt/tc; "--root <dir>" (argv, fixed by the forced command, so a
client cannot change it) moves the sample and work directories for tests.
"""
import hashlib
import os
import re
import resource
import shutil
import signal
import socket
import subprocess
import sys
import syslog
import tempfile
import time
import unicodedata

ROOT = "/srv/tc"
OPT = "/opt/tc"
VENV = OPT + "/venv/bin"
YARA_DIR = OPT + "/yara-rules"
MAX_PUT = 64 * 1024 * 1024
MAX_OUT = 2 * 1024 * 1024
MAX_CMD = 512
MAX_MEMBERS = 500
MAX_STORED = 500                 # samples in <root>/in
MAX_STORE_BYTES = 4 * 1024 ** 3  # total bytes in <root>/in
PUT_RATE = (30, 60)              # at most 30 puts per 60 seconds
BWRAP = "/usr/bin/bwrap"
# root-owned marker: run profiles with rlimits only when bubblewrap is missing
# (selftest then passes with a warning instead of failing)
ALLOW_NO_BWRAP = OPT + "/allow-no-bwrap"
SHA_RE = re.compile(r"^[0-9a-f]{64}\Z")
ARG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,39}\Z")
GiB = 1024 ** 3
ARCHIVE_PASSWORD = "infected"


def _py(tool):
    return [VENV + "/python", "-I", VENV + "/" + tool]


# profile -> (argv builder, timeout seconds, address-space bytes, binary that must exist)
# "f" is the absolute sample path, "w" the run's private work directory, "a" the
# allow-listed argument. Nothing here executes the sample natively; emulators
# and deobfuscators run inside this VM only.
PROFILES = {
    "file": (lambda f, w, a: ["/usr/bin/file", "-b", "--", f], 20, 1 * GiB, "/usr/bin/file"),
    "strings": (lambda f, w, a: ["/usr/bin/strings", "-a", "-n", "6", "--", f], 60, 1 * GiB, "/usr/bin/strings"),
    "yara": (lambda f, w, a: ["/usr/bin/yara", "-w", "-s", "-p", "1", "-a", "60",
                              os.path.join(YARA_DIR, a + ".yar"), f], 90, 2 * GiB, "/usr/bin/yara"),
    "capa": (lambda f, w, a: _py("capa") + ["-q", "-r", OPT + "/capa-rules", "-s", OPT + "/capa-sigs", "--", f],
             600, 6 * GiB, VENV + "/capa"),
    "floss": (lambda f, w, a: _py("floss") + ["-q", "--disable-progress", "--", f], 600, 6 * GiB, VENV + "/floss"),
    "olevba": (lambda f, w, a: _py("olevba") + ["--decode", f], 120, 2 * GiB, VENV + "/olevba"),
    "oleid": (lambda f, w, a: _py("oleid") + [f], 60, 1 * GiB, VENV + "/oleid"),
    "mraptor": (lambda f, w, a: _py("mraptor") + [f], 60, 1 * GiB, VENV + "/mraptor"),
    "pdfid": (lambda f, w, a: _py("pdfid.py") + [f], 60, 1 * GiB, VENV + "/pdfid.py"),
    "exiftool": (lambda f, w, a: ["/usr/bin/exiftool", "-config", "", "-a", "-G1", "--", f], 60, 1 * GiB,
                 "/usr/bin/exiftool"),
    # binwalk, ssdeep, r2, rizin and 7z get no "--" (binwalk 2.4.3 reads it as a file name, r2 6.0.7 then
    # opens nothing); safe because f is always <root>/in/<64 hex>.
    "binwalk-scan": (lambda f, w, a: ["/usr/bin/binwalk", "--signature", f], 180, 2 * GiB, "/usr/bin/binwalk"),
    "ssdeep": (lambda f, w, a: ["/usr/bin/ssdeep", "-b", f], 60, 1 * GiB, "/usr/bin/ssdeep"),
    # VM-only: disassemblers with rc and plugin loading off and the sandbox set by the FIRST command
    # (-e cfg.sandbox=... is accepted and ignored), archive extraction, emulation
    "r2-info": (lambda f, w, a: ["/usr/bin/r2", "-N", "-q", "-e", "scr.color=0", "-e", "scr.interactive=false",
                                 "-c", "e cfg.sandbox=true;iI;iS;ii;iE", f], 120, 2 * GiB, "/usr/bin/r2"),
    "rizin-info": (lambda f, w, a: ["/usr/bin/rizin", "-N", "-q", "-e", "scr.color=0", "-e", "scr.interactive=false",
                                    "-c", "e cfg.sandbox=true;iI;iS;ii;iE", f], 120, 2 * GiB, "/usr/bin/rizin"),
    "ghidra-headless": (lambda f, w, a: [OPT + "/ghidra/support/analyzeHeadless", w, "tc", "-import", f,
                                         "-deleteProject", "-scriptPath", OPT + "/ghidra-scripts",
                                         "-postScript", "ListFunctions.java"], 900, 8 * GiB,
                        OPT + "/ghidra-scripts/ListFunctions.java"),
    "speakeasy": (lambda f, w, a: _py("speakeasy") + ["-t", f, "-o", os.path.join(w, "report.json")], 600,
                  4 * GiB, VENV + "/speakeasy"),
    "unpack": (lambda f, w, a: ["/usr/bin/7z", "x", "-p" + ARCHIVE_PASSWORD, "-y", "-o" + os.path.join(w, "out"),
                                f], 300, 2 * GiB, "/usr/bin/7z"),
}
PROFILE_ARG = {"yara": "default"}
VERSION_ARGS = {"file": ["--version"], "yara": ["--version"], "exiftool": ["-ver"], "r2-info": ["-v"],
                "rizin-info": ["-v"], "ssdeep": ["-V"], "binwalk-scan": ["--help"], "unpack": []}


def dirs():
    return os.path.join(ROOT, "in"), os.path.join(ROOT, "work")


def log(msg):
    try:
        syslog.openlog("tc-agent", syslog.LOG_PID, syslog.LOG_AUTH)
        syslog.syslog(syslog.LOG_INFO, msg)
    except Exception:
        pass


def refuse(reason, code=2):
    log("refused: " + reason)
    sys.stderr.write("refused: " + reason + "\n")
    sys.stderr.flush()
    sys.exit(code)


def safe_text(b):
    """Decoded output with control characters (ANSI escapes, NUL, CR) and
    format characters (bidi overrides, zero-width) replaced by U+FFFD."""
    t = b.decode("utf-8", errors="replace")
    return "".join(c if c in "\n\t" or (ord(c) >= 32 and ord(c) != 127 and not 0x80 <= ord(c) < 0xA0
                                          and unicodedata.category(c) != "Cf") else "\ufffd" for c in t)


def installed(profile):
    return os.path.exists(PROFILES[profile][3])


def put_budget(in_dir, work_dir):
    """Bytes a put may still store; refuses when the store is full or puts
    come too fast (a runaway client)."""
    names = [n for n in os.listdir(in_dir) if SHA_RE.match(n)]
    if len(names) >= MAX_STORED:
        refuse("put: store holds %d samples; wipe first" % len(names))
    used = sum(os.path.getsize(os.path.join(in_dir, n)) for n in names)
    if used >= MAX_STORE_BYTES:
        refuse("put: store is full; wipe first")
    rate = os.path.join(work_dir, ".put-times")
    now = time.time()
    try:
        with open(rate) as f:
            times = [float(x) for x in f.read().split() if x.replace(".", "", 1).isdigit()]
    except OSError:
        times = []
    times = [t for t in times if now - t < PUT_RATE[1]]
    if len(times) >= PUT_RATE[0]:
        refuse("put: more than %d puts in %d s" % PUT_RATE)
    with open(rate, "w") as f:
        f.write(" ".join("%.3f" % t for t in times + [now]))
    return min(MAX_PUT, MAX_STORE_BYTES - used)


def cmd_put(sha):
    os.umask(0o077)
    in_dir, work_dir = dirs()
    final = os.path.join(in_dir, sha)
    if os.path.exists(final):
        while sys.stdin.buffer.read(1 << 20):
            pass
        print("exists " + sha)
        return 0
    budget = put_budget(in_dir, work_dir)
    fd, tmp = tempfile.mkstemp(prefix=".put-", dir=in_dir)
    h = hashlib.sha256()
    total = 0
    try:
        with os.fdopen(fd, "wb") as out:
            while True:
                chunk = sys.stdin.buffer.read(1 << 20)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_PUT:
                    raise ValueError("input exceeds 64 MiB")
                if total > budget:
                    raise ValueError("store is full")
                h.update(chunk)
                out.write(chunk)
        if h.hexdigest() != sha:
            raise ValueError("sha256 mismatch")
        os.chmod(tmp, 0o400)
        os.rename(tmp, final)
    except ValueError as e:
        os.unlink(tmp)
        refuse("put: " + str(e))
    log("put %s %d bytes" % (sha, total))
    print("stored %s %d" % (sha, total))
    return 0


def limits(as_bytes, cpu):
    def fn():
        os.setsid()
        resource.setrlimit(resource.RLIMIT_AS, (as_bytes, as_bytes))
        resource.setrlimit(resource.RLIMIT_CPU, (cpu, cpu + 5))
        resource.setrlimit(resource.RLIMIT_FSIZE, (256 * 1024 * 1024,) * 2)
        resource.setrlimit(resource.RLIMIT_NOFILE, (256, 256))
        resource.setrlimit(resource.RLIMIT_NPROC, (256, 256))
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    return fn


def confine(argv, sample, work):
    """(argv, label). With bubblewrap installed, a profile runs with no network,
    its own pid/ipc/uts namespaces, /tmp and the store replaced by empty tmpfs,
    and only its own sample (read-only) and work directory mapped back, so a
    parser exploit cannot reach the network or other samples. Without it:
    rlimits only (the VM's egress rules still apply). A bwrap that fails to
    start fails the run; there is no silent fallback."""
    if not os.path.exists(BWRAP):
        return argv, "rlimits only"  # cmd_run checked ALLOW_NO_BWRAP first
    return [BWRAP, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
            "--tmpfs", ROOT, "--ro-bind", sample, sample, "--bind", work, work,
            "--unshare-all", "--die-with-parent", "--new-session", "--chdir", work, "--"] + argv, "bwrap"


def store_members(work, in_dir):
    """After unpack: hash each extracted regular file (no symlinks), store it by
    sha256 and list it. Names are printed escaped; they never become paths."""
    lines = []
    for base, subdirs, files in os.walk(os.path.join(work, "out"), followlinks=False):
        for name in sorted(files):
            p = os.path.join(base, name)
            if os.path.islink(p) or not os.path.isfile(p):
                continue
            if len(lines) >= MAX_MEMBERS:
                lines.append("(member limit reached)")
                return lines
            h = hashlib.sha256()
            with open(p, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
            sha = h.hexdigest()
            size = os.path.getsize(p)
            dest = os.path.join(in_dir, sha)
            if size <= MAX_PUT and not os.path.exists(dest):
                os.chmod(p, 0o400)
                shutil.move(p, dest)
            rel = os.path.relpath(p, os.path.join(work, "out"))
            lines.append("member %s %d %s" % (sha, size, safe_text(rel.encode("utf-8", "replace")).replace("\n", " ")))
    return lines


def cmd_run(profile, sha, arg):
    if profile not in PROFILES:
        refuse("unknown profile")
    if not SHA_RE.match(sha):
        refuse("bad sha256")
    if arg is None:
        arg = PROFILE_ARG.get(profile)
    elif profile not in PROFILE_ARG:
        refuse("profile takes no argument")
    if arg is not None and not ARG_RE.match(arg):
        refuse("bad argument")
    if profile == "yara" and not os.path.isfile(os.path.join(YARA_DIR, arg + ".yar")):
        refuse("unknown yara ruleset")
    if not installed(profile):
        refuse("profile not installed in this VM")
    if not os.path.exists(BWRAP) and not os.path.exists(ALLOW_NO_BWRAP):
        refuse("bubblewrap is not installed in this VM (install it, or create %s to accept rlimits only)"
               % ALLOW_NO_BWRAP)
    in_dir, work_dir = dirs()
    path = os.path.join(in_dir, sha)
    if not os.path.isfile(path):
        refuse("no such sample")
    build, timeout, as_bytes, _ = PROFILES[profile]
    work = tempfile.mkdtemp(prefix="run-", dir=work_dir)
    home = os.path.join(work, "home")
    os.mkdir(home, 0o700)
    argv, box = confine(build(path, work, arg), path, work)
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": home,
        "TMPDIR": work,
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "XDG_CACHE_HOME": OPT + "/capa-cache" if profile == "capa" else os.path.join(home, ".cache"),
        "XDG_CONFIG_HOME": os.path.join(home, ".config"),
        "R2_NOPLUGINS": "1",
        "RZ_NOPLUGINS": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
        "TERM": "dumb",
    }
    log("run %s %s %s" % (profile, sha, arg or ""))
    t0 = time.monotonic()
    p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         cwd=work, env=env, close_fds=True, preexec_fn=limits(as_bytes, timeout))
    buf = bytearray()
    capped = timed_out = False

    def kill():
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def on_alarm(*_):
        raise TimeoutError()

    signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(timeout)
    try:
        while True:
            chunk = p.stdout.read1(65536) if hasattr(p.stdout, "read1") else p.stdout.read(65536)
            if not chunk:
                break
            room = MAX_OUT - len(buf)
            if len(chunk) > room:
                buf += chunk[:room]
                capped = True
                kill()
                break
            buf += chunk
    except TimeoutError:
        timed_out = True
        kill()
    finally:
        signal.alarm(0)
    try:
        rc = p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        kill()
        rc = p.wait()
    kill()
    extra = []
    if profile == "unpack" and not timed_out:
        extra = store_members(work, in_dir)
    report = os.path.join(work, "report.json")
    if profile == "speakeasy" and os.path.isfile(report):
        with open(report, "rb") as f:
            room = MAX_OUT - len(buf)
            buf += b"\n" + f.read(max(0, room))
    shutil.rmtree(work, ignore_errors=True)
    sys.stdout.write(safe_text(bytes(buf)))
    if buf and not buf.endswith(b"\n"):
        sys.stdout.write("\n")
    for line in extra:
        sys.stdout.write(line + "\n")
    trailer = "[tc] profile=%s rc=%s secs=%.1f bytes=%d sandbox=%s" % (profile, rc, time.monotonic() - t0,
                                                                         len(buf), box)
    if capped:
        trailer += " TRUNCATED at 2 MiB"
    if timed_out:
        trailer += " TIMEOUT after %ds" % timeout
    sys.stdout.write(trailer + "\n")
    return 0 if not (capped or timed_out) else 3


def cmd_list():
    in_dir, _ = dirs()
    for name in sorted(os.listdir(in_dir)):
        if SHA_RE.match(name):
            print("%s %d" % (name, os.path.getsize(os.path.join(in_dir, name))))
    return 0


def cmd_wipe():
    n = 0
    for d in dirs():
        for name in os.listdir(d):
            p = os.path.join(d, name)
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p, ignore_errors=True)
            else:
                os.unlink(p)
            n += 1
    log("wipe %d" % n)
    print("wiped %d" % n)
    return 0


def egress_blocked():
    """(dns_blocked, tcp_blocked): both must be True on a correctly set-up VM."""
    socket.setdefaulttimeout(3)
    try:
        socket.getaddrinfo("example.com", 443)
        dns = False
    except OSError:
        dns = True
    tcp = True
    for host, port in (("1.1.1.1", 443), ("8.8.8.8", 53), ("9.9.9.9", 443)):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(3)
        try:
            s.connect((host, port))
            tcp = False
        except OSError:
            pass
        finally:
            s.close()
    return dns, tcp


def mount_options(path):
    """The mount options of the filesystem holding path, from /proc/mounts."""
    best, opts = "", ""
    try:
        with open("/proc/mounts") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 4 and (path == parts[1] or path.startswith(parts[1].rstrip("/") + "/")) \
                        and len(parts[1]) >= len(best):
                    best, opts = parts[1], parts[3]
    except OSError:
        return ""
    return opts


def cmd_selftest():
    dns, tcp = egress_blocked()
    print("dns: %s" % ("blocked" if dns else "OPEN"))
    print("tcp: %s" % ("blocked" if tcp else "OPEN"))
    sandbox_ok = True
    opts = mount_options(ROOT).split(",")
    missing = [o for o in ("noexec", "nodev", "nosuid") if o not in opts]
    print("store mount: %s" % ("noexec,nodev,nosuid" if not missing else "WARNING missing " + ",".join(missing)))
    if os.path.exists(BWRAP):
        probe = [BWRAP, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--unshare-all",
                 "--die-with-parent", "--", "/usr/bin/python3", "-I", "-c",
                 "import socket; socket.create_connection(('1.1.1.1', 443), 3)"]
        def rc_of(argv):
            try:
                return subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                      stderr=subprocess.DEVNULL, timeout=15).returncode
            except (OSError, subprocess.SubprocessError):
                return -1
        if rc_of(probe[:probe.index("--") + 1] + ["/bin/true"]) != 0:
            print("profile sandbox: FAIL bwrap does not start (profiles will fail)")
            sandbox_ok = False
        elif rc_of(probe) == 0:
            print("profile sandbox: FAIL bwrap probe connected out")
            sandbox_ok = False
        else:
            print("profile sandbox: bwrap, no network")
    elif os.path.exists(ALLOW_NO_BWRAP):
        print("profile sandbox: WARNING bubblewrap not installed, rlimits only (%s present)" % ALLOW_NO_BWRAP)
    else:
        print("profile sandbox: FAIL bubblewrap not installed (or create %s to accept rlimits only)"
              % ALLOW_NO_BWRAP)
        sandbox_ok = False
    for name in sorted(PROFILES):
        if not installed(name):
            print("tool %s: not installed" % name)
            continue
        args = VERSION_ARGS.get(name)
        ver = "installed"
        if args:
            try:
                out = subprocess.run([PROFILES[name][3]] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, timeout=10, env={"PATH": "/usr/bin:/bin"}).stdout
                ver = safe_text(out.splitlines()[0] if out.splitlines() else b"installed")[:120]
            except (OSError, subprocess.SubprocessError):
                ver = "installed (version unknown)"
        print("tool %s: %s" % (name, ver))
    ok = dns and tcp and sandbox_ok
    print("selftest: %s" % ("PASS" if ok else "FAIL egress is open" if not (dns and tcp) else "FAIL profile sandbox"))
    return 0 if ok else 4


def main(argv):
    global ROOT
    if len(argv) == 3 and argv[1] == "--root":
        ROOT = argv[2]
    raw = os.environ.get("SSH_ORIGINAL_COMMAND")
    if raw is None:
        refuse("no command (interactive sessions are not allowed)")
    if len(raw) > MAX_CMD or not re.fullmatch(r"[a-z0-9 _-]*", raw):
        refuse("command contains disallowed characters")
    words = raw.split()
    if not words:
        refuse("empty command")
    verb, args = words[0], words[1:]
    if verb == "put" and len(args) == 1 and SHA_RE.match(args[0]):
        return cmd_put(args[0])
    if verb == "run" and len(args) in (2, 3):
        return cmd_run(args[0], args[1], args[2] if len(args) == 3 else None)
    if verb == "list" and not args:
        return cmd_list()
    if verb == "wipe" and not args:
        return cmd_wipe()
    if verb == "selftest" and not args:
        return cmd_selftest()
    if verb == "profiles" and not args:
        for k in sorted(PROFILES):
            if installed(k):
                print(k + (" [ruleset=%s]" % PROFILE_ARG[k] if k in PROFILE_ARG else ""))
        return 0
    refuse("command not allowed")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
