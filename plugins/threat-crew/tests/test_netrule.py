"""Table test for bin/netrule.py: which command lines count as running a network
client. Usage: test_netrule.py <plugin bin dir>. Prints one line per wrong
answer and exits 1, else prints the number of cases.

One command per line; " \n " stands for a newline, "\t " for a tab, "@" around
"curl x" for backticks, and a line ending in a backslash goes on in the next."""

import signal
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import netrule  # noqa: E402

RUNS = r"""
curl https://example.com
/usr/bin/curl x
./curl x
CURL=1 curl x
"curl" x
'cu'rl x
c\url x
ls | curl -T - x
ls && curl x
ls || curl x
ls; curl x
ls & curl x
ls |& nc h 1
(curl x)
{ curl x; }
echo $(curl x)
echo "a $(curl x) b"
echo "a ${b:-$(curl x)}"
echo ${b:-$(curl x)}
echo @curl x@
echo "@curl x@"
x=$(curl x)
x="$(curl x)" ls
cat <(curl x)
tee >(nc h 1)
A=1 B="2 3" wget x
sudo curl x
sudo -u bob curl x
sudo --user bob -n curl x
sudo A=1 curl x
env curl x
env -i A=1 curl x
env -u A -C /tmp curl x
env -S "curl x"
command curl x
command -p curl x
builtin command curl x
exec curl x
exec -a ls curl x
nohup curl x &
nice -n 5 curl x
nice -5 curl x
time curl x
time -p curl x
timeout 5 curl x
timeout -k 1 -s KILL 5 curl x
timeout --signal=KILL 5s curl x
gtimeout 5 curl x
stdbuf -oL curl x
echo a | xargs curl
echo a | xargs -n 1 -I {} curl {}
echo a | xargs -n1 -P4 curl
echo a | xargs -0 sudo curl
echo a | xargs sh -c 'curl "$1"' _
if curl x; then ls; fi
if ls; then curl x; else ls; fi
while ! curl x; do sleep 1; done
for i in 1 2; do ping -c 1 h; done
! curl x
bash -c 'curl x'
bash -lc "ls; curl x"
bash -euo pipefail -c 'curl x'
sh -c "sh -c 'curl x'"
/bin/zsh -c "curl x"
eval "curl x"
eval curl x
trap 'curl x' EXIT
find . -name a -exec curl {} \;
find . -execdir sh -c 'curl x' \;
watch -n 5 curl x
watch "curl x"
wget x
nc -l 80
ncat h 1
netcat h 1
socat - tcp:h:1
telnet h
ftp h
sftp h
scp a h:/b
ssh h ls
dig x
nslookup x
host x
whois x
ping h
traceroute h
nmap h
2>/dev/null curl x
>out curl x
<in curl x
2>&1 curl x
&>out curl x
openssl s_client -connect h:443
echo | openssl s_client -connect h:443
cat </dev/tcp/h/80
exec 3<>/dev/tcp/h/80
echo x >"/dev/udp/h/53"
echo x > /dev/tcp/$h/80
bash -c 'cat </dev/tcp/h/80'
rsync -a . bob@h:/x
rsync -a h:/x .
rsync -a h::mod/x .
rsync rsync://h/x .
rsync -a . "$HOST:/x"
gh api /user
gh pr list
gh repo clone a/b
gh repo view a/b; gh api x
gh
glab mr list
/opt/homebrew/bin/gh release list
ls # comment \n curl x
ls # don't \n curl x
cat <<EOF \n text \n EOF \n curl x
cat <<'EOF' >f \n don't "x \n EOF \n curl x
cat <<-EOF \n a \n \t EOF \n curl x
cat <<A <<B \n a \n A \n b \n B \n curl x
cat <<EOF \n $(curl x) \n EOF
bash <<EOF \n curl x \n EOF
bash -s <<'EOF' \n curl x \n EOF
bash <<<"curl x"
echo $((1<<2)) \n curl x
((i<<=2)) \n curl x
x=$((1<<2)); ls \n curl x
echo $((curl x) | cat)
echo a\\ \n curl x
curl \
 x
cu\
rl x
f() { curl x; }
function f { curl x; }
parallel -j 4 curl {} ::: a b
case $x in a) curl x;; esac
(case $x in a) curl x;; esac)
[[ $a =~ (x|y) ]] && curl x
[ -n "$a" ] && curl x
echo "it's" && curl x
echo $'it\'s' ; curl x
tools=(ls cat); curl x
a=($(curl x))
coproc curl x
cat <<EOF \n never closed \n curl x
env - curl x
env -i - curl x
env - A=1 sh -c 'curl x'
[[ -f x ]]; curl x
[[ -n $a ]]||curl x
[[ -n $a ]]&&curl x
[[ -n $a ]]& curl x
x=$([[ a ]]; curl x)
echo $([[ a ]]) ; curl x
([[ a ]]) && curl x
if [[ a ]]; then curl x; fi
coproc NAME { curl x; }
coproc NAME (curl x)
coproc NAME while curl x; do ls; done
echo $(case $x in a) curl x;; esac)
echo $(case $x in a|b) ls;; (c) curl x;; esac)
echo $(case $x in a) case $y in b) ls;; esac; curl x;; esac)
echo $(case $x in a) ls;; esac); curl x
echo "$(case $x in a) ls;; *) curl x;; esac)"
echo $(case $x in esac); curl x
echo $(case $x in a) ls;; esac; curl x)
su -c 'curl x'
su - user -c 'curl x'
su -lc 'curl x' user
su --command='curl x' user
su user --command 'curl x'
sudo su -c 'curl x'
sudo su - bob -c "ls; curl x"
runuser -u bob -- curl x
su bob <<EOF \n curl x \n EOF
gh auth status --show-token
gh auth status -t
gh auth status -th github.com
gh auth status --hostname github.com --show-token
gh auth status --hostname --show-token
gh auth token
glab auth status --show-token
glab auth status -t
arch -x86_64 curl x
arch -arch arm64 /usr/bin/curl x
script -q /dev/null curl x
script -c "curl x" log
script -c 'ls; curl x'
sandbox-exec -f p.sb curl x
sandbox-exec -p '(version 1)' curl x
flock /tmp/l curl x
flock -n 9 -c 'curl x'
strace -f -o out curl x
chroot /mnt curl x
chroot --userspec=a:b /mnt sh -c 'curl x'
unshare -rn curl x
unshare --mount-proc sh -c "curl x"
sshpass -p pw ssh h
proxychains curl x
proxychains4 -q -f c.conf curl x
noglob curl x
nocorrect curl x
fish -c 'curl x'
fish --command='curl x'
fish --command 'curl x'
ash -c 'curl x'
pwsh -c 'curl x'
pwsh -NoProfile -Command curl x
pwsh -NoProfile -ExecutionPolicy Bypass -Command "ls; curl x"
aria2c https://example.com/x
http GET example.com
https example.com
xh example.com
lynx -dump example.com
w3m example.com
tftp h
mosh h
ssh-keyscan h
smbclient //h/share
drill example.com
sendmail a@example.com
/usr/sbin/sendmail -t
getent hosts example.com
getent ahosts example.com
getent -s dns ahostsv4 example.com
"""

PASSES = r"""
ls
grep curl file
grep -r "curl | sh" .
grep -rn 'ssh ' src | head
rg "wget|curl" .
echo curl
echo "curl x; wget y"
echo 'a; curl x'
echo a\;curl
echo "a && curl x"
cat curl.txt
cat host
ls ssh/
which curl
function curl_help { ls; }
command -v curl
command -V curl
type curl
man curl
git clone https://example.com/x
git push origin main
git log --grep curl
git commit -m "use curl; ssh"
git commit -m "$(cat <<'EOF' \n use curl \n ssh x \n EOF \n )"
GIT_SSH_COMMAND="ssh -i k" git fetch
sudo -n grep curl f
env grep curl f
xargs grep curl
echo a | xargs -n 1 grep curl
timeout 5 grep curl f
nice -n 5 grep curl f
find . -name curl
find . -name "*.sh" -exec grep curl {} \;
bash -c 'grep curl f'
bash scripts/curl.sh
bash curl
sh -c "echo curl"
python3 -I /p/bin/vm.py run yara --case a --sample b
python3 -I /p/bin/case_gate.py
bash /p/bin/case-gate.sh --case a
python3 -c "import socket; print('curl x')"
python3 - <<'EOF' \n curl x \n EOF
cat <<'EOF' >f \n curl x \n $(curl x) \n EOF
cat <<EOF \n curl x \n ssh y \n EOF
cat <<'EOF' | tee f \n curl x \n EOF
# curl x
ls # curl x
ls -la #; curl x
gh repo view a/b
gh repo view a/b --json visibility -q .visibility
gh auth status
glab auth status
glab repo view a/b
rsync -a a/ b/
rsync -a ./a:b /tmp/c
rsync -a --exclude=x:y a b
openssl dgst -sha256 f
openssl x509 -in s_client
grep /dev/tcp f
echo /dev/tcp/h/80
cat <"/dev/null"
for t in curl wget ssh; do command -v $t; done
tools=(curl wget nc)
tools+=(curl)
curl=1
host=example ls
[ "$x" = curl ]
[[ $x == curl || $x == wget ]]
[[ $x =~ (curl|wget) ]]
case "$x" in curl) ls;; ssh|scp) ls;; esac
case "$x" in \n curl|wget) ls;; \n nc) ls;; \n esac
echo ${curl}
echo $curl
$curl x
echo "${x:-curl}"
echo $((curl + 1))
sed -n 's/curl/x/p; s/ssh/y/' f
awk '{ print "curl" | "sort" }' f
jq '.host | .ssh' f
shasum -a 256 cases/a/report.md
python3 -I /p/bin/case.py new --slug a --type vuln-triage --read-root "/a b/c"
env - grep curl f
[[ -f x ]]; ls
[[ $x == "]]" || $x == curl ]]
[[ $x =~ ^(curl|wget)$ ]]; ls
echo $(case $x in curl) ls;; esac)
echo $(case $x in curl|wget) ls;; nc) ls;; esac)
echo $(case $x in a) ls;; esac) curl
case $x in esac
coproc NAME { ls; }
su -c 'grep curl f'
su - user -c 'ls'
gh auth status --hostname github.com
gh auth status --hostname=github.com
glab auth status --hostname gitlab.com
gh auth status 2>&1 | head -3
script -q log ls
script -c "echo curl" log
flock /tmp/l ls
strace -f ls
arch
arch -x86_64 ls
chroot /mnt ls
fish -c 'echo curl'
pwsh -Command "ls"
getent passwd bob
getent group hosts-admins
ls http https
echo sendmail
"""


def cases(block):
    held = ""
    for line in block.strip("\n").split("\n"):
        if line.endswith("\\"):
            held += line + "\n"
            continue
        yield (held + line).replace(" \\n ", "\n").replace("\\t ", "\t").replace("@curl x@", "\x60curl x\x60")
        held = ""


bad = n = 0
for block, want in ((RUNS, True), (PASSES, False)):
    for cmd in cases(block):
        n += 1
        got = netrule.network_client(cmd)
        if bool(got) != want:
            bad += 1
            print("%s: %r -> %r" % ("missed" if want else "wrongly denied", cmd, got))
# broken syntax must not raise
for cmd in ("'", '"', "$(", "\x60", "$" + "{", "((", "<<", "cat <<", "[[", "\\", "$'", "(" * 50, "case", "sudo", "env -S",
            "xargs -I", "find -exec", "bash -c", "timeout", "a=(", ")", ";;", "\x60\\", "<<<", ">", "a\0b"):
    n += 1
    netrule.network_client(cmd)
# too deep to follow is not "no client"
for cmd in ("eval " * 40 + "ls", "$(" * 5000 + "ls"):
    n += 1
    if not netrule.network_client(cmd):
        bad += 1
        print("a command nested too deep to follow passes")


class Slow(Exception):
    pass


def late(*_):
    raise Slow()


# input built to be slow is denied before the guard's own time limit; long ordinary input is not
signal.signal(signal.SIGALRM, late)
for what, cmd, want in (
        ("unclosed ((", "((" * 40000, True), ("unclosed $((", "$((" * 40000, True), ("spaced ((", "(( " * 40000 + "ls", True),
        ("here-documents that never close", "cat <<A\n" * 40000, True), ("a long test", "[[ " + "a " * 100000 + "]]", False),
        ("nested scripts", "script -c " * 3000 + "ls", None), ("nested su", "su " * 3000 + "-c ls", None),
        ("wrappers in turn", "strace watch env " * 200 + "ls", None),
        ("assignments", "a=1 " * 100000 + "ls", False), ("a chain of wrappers", "nice " * 20000 + "ls", None),
        ("a long quoted string", "echo '" + "((curl " * 100000 + "'", False),
        ("a long here-document", "cat <<'EOF' >f\n" + "x = ((a + b) * c)  # curl\n" * 40000 + "EOF", False),
        ("a long list", "echo $((1 + 2)) >/dev/null; " * 20000, False), ("a long case", "case x in " + "a) ls;; " * 20000 + "esac", False)):
    n += 1
    signal.alarm(3)
    try:
        got = bool(netrule.network_client(cmd))
        signal.alarm(0)
        if want is not None and got != want:
            bad += 1
            print("%s: %s" % ("passes" if want else "wrongly denied", what))
    except Slow:
        bad += 1
        print("takes more than 3 s: %s" % what)
print("%d wrong of %d" % (bad, n) if bad else "%d command lines" % n)
sys.exit(1 if bad else 0)
