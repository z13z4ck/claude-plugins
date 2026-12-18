# threat-crew: the Hyper-V analysis VM (isolation: vm)

The VM backend runs the VM-only broker profiles (disassemblers, real archive
extraction, emulators) on a Linux server VM on a separate Windows Hyper-V
machine. The Mac talks to it over one SSH key whose only power is the forced
command `/opt/tc/agent.py` (put, run, list, wipe, selftest, profiles); a
second key may reset the VM to its clean checkpoint and do nothing else.
Neither key ever gives a shell.

This setup was prototyped on 2026-12-18 with a Lima VM on the Mac as a
stand-in (Ubuntu 26.04 arm64): every profile ran through the forced command,
every out-of-policy request was refused (`id`, `bash`, metacharacters, a pty,
`-L`/`-D`/`-W`/`-R` forwards, sftp, scp, the key as another user), egress
was blocked while the channel kept working, and a reset to clean took about
6.4 s. Hyper-V itself was not part of that spike: the steps below are the
spike's recommendations, untested on Hyper-V.

The VM is the containment. The plugin's hooks are an accident guard on the
Mac; they do not isolate anything.

## 1. Network: no route out, one way in

- Put the VM's NIC on a **Private** vSwitch (VM-to-VM only) plus a small jump
  VM, or on an **Internal** vSwitch (host plus VMs) where the Windows host is
  the only peer that can reach the VM's sshd. Never an External switch. A VLAN
  on an External switch is weaker (one upstream misconfiguration from a
  routed path); use it only if physical separation requires it, with an
  upstream ACL that denies everything but SSH from the Mac.
- Give the VM a **static IP**: once egress is blocked, DHCP renewals are too.
- Enforce egress **outside the guest** with stateful extended port ACLs
  (PowerShell as administrator on the Hyper-V host; `<VM>` is the VM name,
  `<MAC-IP>` the Mac's address as the VM sees it):

  ```powershell
  # allow SSH in from the Mac only; replies flow back statefully
  Add-VMNetworkAdapterExtendedAcl -VMName <VM> -Action Allow -Direction Inbound -RemoteIPAddress <MAC-IP> -LocalPort 22 -Protocol TCP -Weight 100 -Stateful $true
  # deny everything else, both directions, IPv4 and IPv6
  Add-VMNetworkAdapterExtendedAcl -VMName <VM> -Action Deny -Direction Inbound -RemoteIPAddress 0.0.0.0/0 -Weight 1
  Add-VMNetworkAdapterExtendedAcl -VMName <VM> -Action Deny -Direction Outbound -RemoteIPAddress 0.0.0.0/0 -Weight 1
  Add-VMNetworkAdapterExtendedAcl -VMName <VM> -Action Deny -Direction Inbound -RemoteIPAddress ::/0 -Weight 2
  Add-VMNetworkAdapterExtendedAcl -VMName <VM> -Action Deny -Direction Outbound -RemoteIPAddress ::/0 -Weight 2
  Set-VMNetworkAdapter -VMName <VM> -MacAddressSpoofing Off -RouterGuard On -DhcpGuard On
  ```

  The older `Add-VMNetworkAdapterAcl` also works but is not stateful. Add
  the Windows host firewall on the Internal vNIC (or use a Private switch and
  no host vNIC at all), and turn off IPv6 router advertisements there.
- Keep the in-guest nftables rules (`vm-agent/nftables.conf`) as a second
  layer only: root in the guest, or a kernel exploit, can flush them.
- Turn off integration services the VM does not need, in particular file
  copy into the guest:
  `Disable-VMIntegrationService -VMName <VM> -Name 'Guest Service Interface'`.
  No shared folders, no enhanced session (clipboard, drives), no credentials
  of any kind stored in the VM.

## 2. The VM

- Linux server, x86-64. REMnux (preferred, it ships most of the tools) or
  Ubuntu Server LTS with the tools installed by hand.
- OpenSSH server in the VM; on the Windows host, OpenSSH server only if you
  use the SSH reset endpoint (section 5).
- Install every tool **before** egress is blocked (containment 1.1: nothing is
  fetched mid-case): yara (apt), flare-capa and flare-floss (pip, in
  `/opt/tc/venv`; capa-rules and the capa FLIRT signatures in
  `/opt/tc/capa-rules` and `/opt/tc/capa-sigs`), oletools (pip), pdfid (pip
  or REMnux), exiftool (apt libimage-exiftool-perl), binwalk (apt; signature
  scan only), ssdeep (the apt CLI; the pip binding fails to build on Python
  3.14, ppdeep is a pure-Python alternative), radare2 (apt) or rizin, p7zip
  (`/usr/bin/7z`) for the `unpack` profile, bubblewrap (apt) for the per-run
  sandbox, and optionally speakeasy and Ghidra (headless, with your own
  scripts in `/opt/tc/ghidra-scripts` only).

## 3. The broker channel

1. On the Mac, make the broker key, a dedicated key with no other use:
   `ssh-keygen -t ed25519 -f ~/.ssh/threat-crew-broker -C threat-crew-broker`.
   The broker runs non-interactively (`BatchMode=yes`), so the key must be
   usable without a prompt: keep it on this Mac only.
2. Copy `vm-agent/agent.py`, `vm-agent/default.yar`,
   `vm-agent/nftables.conf`, `vm-agent/setup-guest.sh` and
   `~/.ssh/threat-crew-broker.pub` (renamed `tc_broker.pub`) into a stage
   directory in the VM, then as root: `bash setup-guest.sh <stage dir>`. It
   creates the locked `tcbroker` user, installs the agent root-owned in
   `/opt/tc`, mounts `/srv/tc` as tmpfs `noexec,nodev,nosuid`, writes the key
   to the root-owned `/etc/ssh/tc_keys/tcbroker` as
   `restrict,command="/opt/tc/agent.py" ...` plus an sshd `Match User tcbroker`
   block with `ForceCommand` and every forwarding off (two layers), warms the
   capa rule cache, masks rsyslog (it stalls boot about 10 s once egress is
   blocked) and enables nftables.
3. Pin the VM's host key on the Mac in a file used for nothing else:
   `ssh-keyscan -t ed25519 <VM-IP> > ~/.ssh/threat-crew-known_hosts`, then
   compare its fingerprint with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`
   read on the VM console.
4. In the case repo's `.threat-crew/config`:

   ```ini
   [vm]
   backend = ssh
   host = <VM-IP>
   port = 22
   user = tcbroker
   identity = ~/.ssh/threat-crew-broker
   known_hosts = ~/.ssh/threat-crew-known_hosts
   ```

5. Before the golden checkpoint, test the outside-the-guest egress block on its
   own: as root in the VM, `systemctl stop nftables`, then
   `curl -m 5 https://example.com` and `getent hosts example.com` must both fail
   (only the Hyper-V ACLs are in the way now), then `systemctl start nftables`.
   The agent's selftest cannot tell the two layers apart.
6. `/threat-crew:health` (or `python3 <threat-crew>/bin/vm.py check`) must
   show: the channel answers `list`, `id` is refused, a pty is refused, and
   `selftest` passes (a DNS lookup and outbound TCP connects fail from inside
   the VM; tool versions listed; `/srv/tc` noexec,nodev,nosuid; bubblewrap
   starts and blocks the network for profile runs). Without bubblewrap the
   selftest fails and the agent refuses to run profiles; to accept rlimits only,
   create the root-owned marker `/opt/tc/allow-no-bwrap` (not recommended).

## 4. Clean state per case

Shut the VM down and take a standard checkpoint named `golden` (or keep a
read-only golden VHDX and make a differencing child per case). Before each
case: `Stop-VM -TurnOff`, `Restore-VMCheckpoint -Name golden -Confirm:$false`,
`Start-VM`, then wait for SSH. A graceful stop is pointless when the disk is
thrown away. Samples live on tmpfs, so a reboot also drops them.

## 5. The reset endpoint (optional, second key)

Expose the restore only through a constrained endpoint, never an admin shell:

- **JEA:** a PowerShell session configuration whose role capability offers one
  function, `Reset-TcCase` (no parameters), running as a virtual account,
  with `LanguageMode NoLanguage`.
- **Or OpenSSH on Windows:** a `Match User tcreset` block with `ForceCommand`
  pointing at one PowerShell script that does the four steps above,
  `PermitTTY no` and every forwarding off.

Make a second key for it (`~/.ssh/threat-crew-reset`) and pin the Windows
host's key in its own known_hosts file. In `.threat-crew/config` `[vm]`:

```ini
reset_host = <HYPERV-HOST-IP>
reset_port = 22
reset_user = tcreset
reset_identity = ~/.ssh/threat-crew-reset
reset_known_hosts = ~/.ssh/threat-crew-reset-known_hosts
reset_command = Reset-TcCase
```

`vm.py reset` sends only that fixed command, with the same hardened ssh
options as the broker channel.

The Mac side (and so Claude Code) must hold **only** these two keys: never
the VM's admin credentials, never Hyper-V administrator rights.

## 6. Logs off the VM

Every agent call is logged to journald under the tag `tc-agent`, and the
nftables drop counter logs with the prefix `tc-egress-drop`. Logs inside the
guest are lost at every checkpoint restore, so ship them out: for example
journald `ForwardToConsole=yes` with `TTYPath=/dev/ttyS0` and a Hyper-V COM
port mapped to a named pipe that a host-side logger reads. Keep these logs,
with the Claude Code transcripts, for at least 30 days (containment 1.3), and
review any `tc-egress-drop` line: it is an outbound attempt from the VM.

## 7. Known limits

- Tools run as `tcbroker`, which owns `/srv/tc/in`. With bubblewrap (required
  unless `/opt/tc/allow-no-bwrap` exists) each run sees only its own sample,
  read-only, and has no network; with the marker and no bubblewrap a
  compromised parser could tamper with other stored samples (not with
  `/opt/tc`).
  A throwaway uid per run would be stronger still and is not implemented.
- The agent's timeout path was not exercised in the spike, nor the
  bubblewrap wrapper, the put limits or the tmpfs mount check (added after
  it); olevba was not run on a document with a real macro, nor floss on a
  sample with decoded strings.
- `ghidra-headless`, `speakeasy`, `rizin-info`, `oleid`, `mraptor`, `pdfid`,
  `ssdeep` and `unpack` are registry entries that were not part of the
  spike; check them in your VM before relying on them.
