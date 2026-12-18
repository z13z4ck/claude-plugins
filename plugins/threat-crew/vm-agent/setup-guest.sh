#!/bin/bash
# threat-crew: provision the analysis VM's restricted broker channel.
#
# Run as root INSIDE the analysis VM (Linux, x86-64; REMnux or Ubuntu), after
# the analysis tools are installed (docs/hyperv-setup.md, step 3) and before
# egress is blocked. Usage:
#
#   setup-guest.sh <stage dir>
#
# <stage dir> holds: agent.py, default.yar, nftables.conf (all from the
# plugin's vm-agent/ folder) and tc_broker.pub (the PUBLIC half of the broker
# key the Mac uses; never the private key, never an admin key).
#
# Two layers on the channel: authorized_keys restrict,command="..." and an
# sshd Match block with ForceCommand; the key file lives outside the broker
# user's home. Samples live on a tmpfs mounted noexec,nodev,nosuid, so they
# are gone at every reboot or checkpoint restore.
set -euo pipefail
STAGE="${1:?usage: setup-guest.sh <stage dir>}"
for f in agent.py default.yar nftables.conf tc_broker.pub; do
  [ -f "$STAGE/$f" ] || { echo "missing $STAGE/$f" >&2; exit 1; }
done
# exactly one key: every line of the key file would become an unrestricted entry
[ "$(grep -c . "$STAGE/tc_broker.pub")" = 1 ] || { echo "tc_broker.pub must hold exactly one public key" >&2; exit 1; }

id tcbroker >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/tcbroker --shell /bin/sh tcbroker
passwd -l tcbroker

install -d -o root -g root -m 0755 /opt/tc /opt/tc/yara-rules /opt/tc/capa-cache
install -o root -g root -m 0755 "$STAGE/agent.py" /opt/tc/agent.py
install -o root -g root -m 0644 "$STAGE/default.yar" /opt/tc/yara-rules/default.yar
if [ -d /opt/tc/capa-src/sigs ] && [ ! -d /opt/tc/capa-sigs ]; then cp -r /opt/tc/capa-src/sigs /opt/tc/capa-sigs; fi
chown -R root:root /opt/tc
chmod -R go-w /opt/tc

# Sample store: tmpfs, noexec,nodev,nosuid; directories recreated at boot.
grep -q '^tmpfs /srv/tc ' /etc/fstab ||
  echo 'tmpfs /srv/tc tmpfs noexec,nodev,nosuid,size=6g,mode=0755 0 0' >>/etc/fstab
install -d -m 0755 /srv/tc
mountpoint -q /srv/tc || mount /srv/tc
cat >/etc/tmpfiles.d/threat-crew.conf <<'EOF'
d /srv/tc/in 0700 tcbroker tcbroker -
d /srv/tc/work 0700 tcbroker tcbroker -
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/threat-crew.conf

# Broker key: root-owned file outside the user's home, restrict + forced command.
install -d -o root -g root -m 0755 /etc/ssh/tc_keys
printf 'restrict,command="/opt/tc/agent.py" %s\n' "$(cat "$STAGE/tc_broker.pub")" >/etc/ssh/tc_keys/tcbroker
chown root:root /etc/ssh/tc_keys/tcbroker
chmod 0644 /etc/ssh/tc_keys/tcbroker
cat >/etc/ssh/sshd_config.d/10-tcbroker.conf <<'EOF'
Match User tcbroker
    AuthorizedKeysFile /etc/ssh/tc_keys/%u
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    ForceCommand /opt/tc/agent.py
    PermitTTY no
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitUserRC no
    PermitListen none
    PermitOpen none
    GatewayPorts no
EOF
sshd -t
systemctl reload ssh 2>/dev/null || systemctl reload sshd

# capa rule cache, pre-built and read-only (a text file makes capa bail out
# before loading rules, so warm it on an ELF).
if [ -x /opt/tc/venv/bin/capa ]; then
  XDG_CACHE_HOME=/opt/tc/capa-cache /opt/tc/venv/bin/capa -q -r /opt/tc/capa-rules -s /opt/tc/capa-sigs \
    /usr/bin/true >/dev/null 2>&1 || true
  chmod -R a+rX,go-w /opt/tc/capa-cache
fi

# rsyslog stalls boot ~10 s once egress is blocked; journald keeps the
# tc-agent audit lines (ship them off the VM: docs/hyperv-setup.md, step 6).
systemctl mask --now rsyslog.service 2>/dev/null || true

# In-guest egress block: the SECOND layer. The first is outside the guest
# (Hyper-V port ACLs); root in the guest can flush these rules.
install -o root -g root -m 0644 "$STAGE/nftables.conf" /etc/nftables.conf
systemctl enable --now nftables

echo "threat-crew guest setup done. Next: static IP, then shut down and take the golden checkpoint."
