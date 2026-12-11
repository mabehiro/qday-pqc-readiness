#!/bin/bash
# Capture and freeze the "before" archive: the bank's classical traffic, recorded by the tap.
# Run on qday-tap, once.
#
#   bash /tmp/b9-capture.sh              # 30 minutes on the default-route NIC
#   bash /tmp/b9-capture.sh 30 eth1      # minutes, capture NIC
#
# The archive is never re-recorded after remediation: that would be staging (README, RULE 1).
# So this refuses to run if an archive already exists, and refuses to keep one that holds any
# post-quantum handshake.
#
# The filter admits ONLY qday-legacy-a <-> qday-legacy-b. The discovery probe (30-discover.yml) runs from
# qday-modern-a and offers 0x11ec; it must never land in the "before" archive.

MIN=${1:-30}
IFACE=${2:-$(ip -o route show default | awk '{print $5; exit}')}
FILTER="tcp port 443 and host qday-legacy-a and host qday-legacy-b"
ARCH=/var/lib/qday-archive
# classical groups a TLS 1.3 ServerHello may select: x25519, secp256r1/384r1/521r1, x448, ffdhe*
CLASSICAL='^(23|24|25|29|30|256|257|258|259|260)$'

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root from a login shell: sudo -i, then bash /tmp/b9-capture.sh" >&2; exit 1
fi
echo "$MIN" | grep -qE '^[0-9]+$' || { echo "usage: bash /tmp/b9-capture.sh [minutes] [nic]" >&2; exit 1; }
command -v tshark >/dev/null || { echo "tshark missing: dnf -y install wireshark-cli" >&2; exit 1; }
[ -n "$IFACE" ] && ip link show dev "$IFACE" >/dev/null 2>&1 || { echo "No interface '$IFACE'" >&2; exit 1; }
for h in qday-legacy-a qday-legacy-b; do
  getent hosts "$h" >/dev/null || { echo "$h does not resolve: re-run 00-bootstrap.yml (cloud-init resets /etc/hosts on reboot)" >&2; exit 1; }
done
if ls "$ARCH"/harvest-before-*.pcap >/dev/null 2>&1; then
  echo "An archive already exists in $ARCH. It is never re-recorded (RULE 1). Stop and raise it." >&2
  exit 1
fi

STAMP=$(date +%F)
OUT=/tmp/b9-$STAMP
mkdir -p "$OUT" "$ARCH"
NAME=harvest-before-$STAMP
PCAP="$OUT/$NAME.pcap"
exec > >(tee "$OUT/$NAME.log") 2>&1
set -x

cat /etc/redhat-release
hostname -s
date -u
# tcpdump writes to /tmp from a root login shell; under SELinux, plain sudo gets Permission denied
# --foreground keeps tcpdump on the terminal, so Ctrl-C stops it (and nothing is kept)
timeout --foreground "${MIN}m" tcpdump -i "$IFACE" -nn -s0 -w "$PCAP" "$FILTER"
date -u

# ClientHello: every distinct offered-groups list, counted
tshark -r "$PCAP" -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_supported_group | sort | uniq -c
# ServerHello: every selected group, counted
tshark -r "$PCAP" -Y 'tls.handshake.type == 2' -T fields -e tls.handshake.extensions_key_share_group | sort | uniq -c
set +x

CH=$(tshark -r "$PCAP" -Y 'tls.handshake.type == 1' 2>/dev/null | wc -l)
SH=$(tshark -r "$PCAP" -Y 'tls.handshake.type == 2' -T fields -e tls.handshake.extensions_key_share_group)
PQ_OFFERED=$(tshark -r "$PCAP" -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_supported_group \
  | grep -ciE '0x11e[bcd]|0x020[012]|0x6399')
NOT_CLASSICAL=$(echo "$SH" | grep -v '^$' | grep -cvE "$CLASSICAL")

echo
echo "ClientHellos: $CH   ServerHellos: $(echo "$SH" | grep -c .)   minutes: $MIN"
if [ "$CH" -eq 0 ]; then
  echo "EMPTY: no handshake captured. Run b9-tap-check.sh first. Nothing kept."
  exit 1
fi
if [ "$PQ_OFFERED" -ne 0 ] || [ "$NOT_CLASSICAL" -ne 0 ]; then
  echo "NOT A BEFORE ARCHIVE: $PQ_OFFERED ClientHello(s) offer an ML-KEM group, $NOT_CLASSICAL ServerHello(s)"
  echo "select a non-classical group. The legacy tier is not on DEFAULT. Do not keep this, and do not"
  echo "force the tier back with NO-PQ: run 10-baseline-check.yml, find out why, and raise it."
  echo "The capture stays in $OUT for the investigation."
  exit 1
fi
# A mirror that copies a frame at two points (e.g. both hosts' ports) delivers every frame twice.
# The ClientHello count can't show it: tshark treats the second copy as a retransmission. A real
# retransmission has a new IP ID, so an identical pair is a mirror copy.
TOTAL=$(tshark -r "$PCAP" 2>/dev/null | wc -l)
DUP=$(tshark -r "$PCAP" -T fields -e ip.src -e ip.id -e tcp.srcport -e tcp.seq_raw -e tcp.ack_raw \
  -e tcp.flags -e tcp.len 2>/dev/null | sort | uniq -d | wc -l)
echo "Packets: $TOTAL   identical pairs: $DUP"
if [ $((DUP * 100)) -gt "$TOTAL" ]; then
  echo "DUPLICATE: $DUP of $TOTAL packets arrive twice. The mirror copies each frame more than once;"
  echo "fix it on the node (legacy-b's port only, ingress + egress) and capture again. Nothing kept."
  echo "The capture stays in $OUT."
  exit 1
fi

mv "$PCAP" "$ARCH/"
( cd "$ARCH" && sha256sum "$NAME.pcap" > "$NAME.pcap.sha256" && cat "$NAME.pcap.sha256" )
chmod 0444 "$ARCH/$NAME".*
ls -l "$ARCH"
echo
echo "FROZEN: $ARCH/$NAME.pcap — every handshake classical."
echo "It stays on this host, read-only, for the end of the demo. The run log is $OUT/$NAME.log."
