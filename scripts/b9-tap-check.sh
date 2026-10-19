#!/bin/bash
# Does qday-tap see the bank's traffic? A 20-second look. Run on qday-tap.
#
#   bash /tmp/b9-tap-check.sh            # capture on the NIC that carries the default route
#   bash /tmp/b9-tap-check.sh eth1       # or on a dedicated capture NIC
#
# Capture on a named NIC, never on "any": only a named NIC goes promiscuous, and the mirrored
# frames are addressed to other hosts' MACs.

IFACE=${1:-$(ip -o route show default | awk '{print $5; exit}')}
SECS=20
FILTER="tcp port 443 and host qday-legacy-a and host qday-legacy-b"

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root from a login shell: sudo -i, then bash /tmp/b9-tap-check.sh" >&2; exit 1
fi
command -v tshark >/dev/null || { echo "tshark missing: dnf -y install wireshark-cli" >&2; exit 1; }
[ -n "$IFACE" ] && ip link show dev "$IFACE" >/dev/null 2>&1 || { echo "No interface '$IFACE'" >&2; exit 1; }
for h in qday-legacy-a qday-legacy-b; do
  getent hosts "$h" >/dev/null || { echo "$h does not resolve: re-run 00-bootstrap.yml (cloud-init resets /etc/hosts on reboot)" >&2; exit 1; }
done

OUT=/tmp/b9-$(date +%F)
mkdir -p "$OUT"
PCAP="$OUT/tap-check.pcap"
exec > >(tee "$OUT/tap-check.log") 2>&1
set -x

cat /etc/redhat-release
hostname -s
timeout $SECS tcpdump -i "$IFACE" -nn -s0 -w "$PCAP" "$FILTER"
CH=$(tshark -r "$PCAP" -Y 'tls.handshake.type == 1' 2>/dev/null | wc -l)
tshark -r "$PCAP" -Y 'tls.handshake.type == 2' -T fields -e tls.handshake.extensions_key_share_group | sort | uniq -c
set +x

echo
if [ "$CH" -eq 0 ]; then
  echo "No ClientHello in ${SECS}s. Is qbank-txn.timer running on qday-legacy-a? Is the mirror applied"
  echo "(on RHDP, rhdp/tap-mirror.sh plan shows the session)? Is $IFACE the NIC it mirrors to?"
  exit 1
fi
echo "$CH ClientHello(s) seen in ${SECS}s (the timer makes one every 5 s, so expect about 4)."
echo "ServerHello groups are counted above: 29 = x25519, classical. Nothing kept; ready for b9-capture.sh."
