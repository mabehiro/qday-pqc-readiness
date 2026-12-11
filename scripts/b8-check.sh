#!/bin/bash
# One real bank transaction over TLS, captured and decoded. Run on the CLIENT host.
#
#   bash /tmp/b8-check.sh qday-legacy-b                 # from qday-legacy-a
#   bash /tmp/b8-check.sh qday-modern-a                 # from qday-modern-a
#   bash /tmp/b8-check.sh qbank.apps.sno-a.qday.lab     # from qday-modern-a (the OpenShift route)
#
# Use the film-safe name (it must resolve via /etc/hosts), never an IP: the argument lands in the
# log. Never add a groups option to curl: that would test curl, not the crypto policy.

TARGET=$1
PORT=${2:-443}
[ -n "$TARGET" ] || { echo "usage: bash /tmp/b8-check.sh <film-safe host> [port]" >&2; exit 1; }
if echo "$TARGET" | grep -qE '^[0-9.]+$'; then
  echo "Use the film-safe hostname, not an IP: the argument lands in the log." >&2; exit 1
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root from a login shell: sudo -i, then bash /tmp/b8-check.sh $TARGET" >&2
  exit 1
fi
command -v tshark >/dev/null || { echo "tshark missing: dnf -y install wireshark-cli" >&2; exit 1; }
if systemctl is-active -q qbank-txn.timer 2>/dev/null; then
  echo "qbank-txn.timer is running here; stop it first so only this transaction is captured:" >&2
  echo "  systemctl stop qbank-txn.timer" >&2
  exit 1
fi

POLICY=$(update-crypto-policies --show)
TAG=$(echo "$POLICY" | tr 'A-Z:' 'a-z-')
OUT=/tmp/b8-$(date +%F)
mkdir -p "$OUT"
NAME="$(hostname -s)-to-${TARGET%%.*}-$TAG"
PCAP="$OUT/$NAME.pcap"
exec > >(tee "$OUT/$NAME.log") 2>&1
set -x

cat /etc/redhat-release
rpm -q openssl crypto-policies curl
update-crypto-policies --show

tcpdump -i any -nn -s0 -w "$PCAP" "tcp port $PORT" & TD=$!
sleep 2
curl -sk --max-time 10 -o "$OUT/$NAME.body" -w 'HTTP %{http_code}\n' "https://$TARGET:$PORT/api/transfer.json"
RC=$?
sleep 1
# wait on this PID only: a bare wait also waits for the tee above and never returns
kill $TD; wait $TD 2>/dev/null
cat "$OUT/$NAME.body"; echo

# ClientHello: supported groups, then key shares offered
tshark -r "$PCAP" -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_supported_group
tshark -r "$PCAP" -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_key_share_group
# ServerHello: the group actually selected (last line wins if there was a HelloRetryRequest)
SH=$(tshark -r "$PCAP" -Y 'tls.handshake.type == 2' -T fields -e tls.handshake.extensions_key_share_group | tail -1)
echo "$SH"
set +x

echo
if [ "$RC" -ne 0 ] && [ -z "$SH" ]; then
  echo "No handshake (curl exit $RC). Is httpd up on $TARGET, is $PORT open, does the name resolve?"
elif echo "$SH" | grep -qE '4588|0x11ec'; then
  echo "ServerHello selected X25519MLKEM768 (4588). Policy here: $POLICY"
elif echo "$SH" | grep -qE '^(29|0x001d)$'; then
  echo "ServerHello selected x25519 (29), classical. Policy here: $POLICY"
else
  echo "ServerHello selected '$SH'. Policy here: $POLICY"
fi
echo "The capture and its decode are in $OUT/ on this host."
