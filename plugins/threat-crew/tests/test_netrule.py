"""Table test for bin/netrule.py: which command lines count as running a network
client. Usage: test_netrule.py <plugin bin dir>. Prints one line per wrong
answer and exits 1, else prints the number of cases.

One command per line; " \n " stands for a newline, "\t " for a tab, "@" around
"curl x" for backticks, and a line ending in a backslash goes on in the next."""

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
print("%d wrong of %d" % (bad, n) if bad else "%d command lines" % n)
sys.exit(1 if bad else 0)
