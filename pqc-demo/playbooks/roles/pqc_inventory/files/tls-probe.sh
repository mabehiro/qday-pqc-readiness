#!/bin/bash
# Probe one TLS endpoint from the scanner and report what the SERVER selects when offered
# hybrid post-quantum key exchange. Run by the pqc_inventory role on the scanner host, as root.
#
#   tls-probe.sh <label> <connect-to> <port> <sni> <pcap dir> [timeout s]
#
# Prints exactly one JSON line on stdout: {"ch": ..., "sh": ..., "tcp": ..., "note": ..., "pcap": ...}
#   ch = supported groups in the scanner's ClientHello (hex), sh = group the ServerHello selected
#   (decimal, as tshark prints it), tcp = "accepted" if the capture holds the server's SYN-ACK.
#   A note starting "capture failed:" means the capture holds no packets, so the probe proves
#   nothing either way; pcap is then empty. Everything else goes to /dev/null.
#
# RULE 0: s_client's output is discarded unread. It prints the server certificate's subject, which
# for a cluster carries its real base domain. Only the tshark fields and the pcap are kept, and in
# TLS 1.3 the certificate inside the pcap is encrypted. The SNI sent is always the film-safe name.
#
# RULE 1: the evidence is the decode of the capture, never s_client's summary.

LABEL=$1 CONNECT=$2 PORT=$3 SNI=$4 OUT=$5 T=${6:-10}
PCAP="" TCP=""

emit() {
  printf '{"ch": "%s", "sh": "%s", "tcp": "%s", "note": "%s", "pcap": "%s"}\n' "$1" "$2" "$TCP" "$3" "$PCAP"
  exit 0
}

[ $# -ge 5 ] || emit "" "" "usage: tls-probe.sh <label> <connect-to> <port> <sni> <pcap dir> [timeout]"
command -v tshark >/dev/null || emit "" "" "tshark missing on the scanner: dnf -y install wireshark-cli"

IP=$(getent ahostsv4 "$CONNECT" | awk 'NR == 1 { print $1 }')
[ -n "$IP" ] || emit "" "" "$CONNECT does not resolve on the scanner"

mkdir -p "$OUT"
# Let tcpdump create the file itself: it drops privileges before opening it.
TMP=/tmp/pqi-$$-$LABEL.pcap
ERR=/tmp/pqi-$$-$LABEL.err
rm -f "$TMP" "$ERR"
tcpdump -i any -nn -s0 -U -w "$TMP" "host $IP and tcp port $PORT" >/dev/null 2>"$ERR" &
TD=$!
# Wait until tcpdump says it is capturing, not a fixed sleep: a probe sent before that is lost, and
# the file still gets its 24-byte header, so it looks like a capture.
for _ in $(seq 50); do
  grep -q 'listening on' "$ERR" 2>/dev/null && break
  kill -0 "$TD" 2>/dev/null || break
  sleep 0.1
done
if ! grep -q 'listening on' "$ERR" 2>/dev/null; then
  kill "$TD" 2>/dev/null; wait "$TD" 2>/dev/null
  WHY=$(grep -v 'listening on' "$ERR" 2>/dev/null | head -1 | tr -d '"\\')
  rm -f "$TMP" "$ERR"
  emit "" "" "capture failed: tcpdump did not start (${WHY:-no message}) (try pqi_become_flags='-H -S -n -i')"
fi
timeout "$T" openssl s_client -connect "$IP:$PORT" -servername "$SNI" </dev/null >/dev/null 2>&1
sleep 1
kill "$TD" 2>/dev/null
wait "$TD" 2>/dev/null
rm -f "$ERR"

# Count packets, not bytes: a pcap with no packets is still 24 bytes of header.
N=$(tshark -r "$TMP" -T fields -e frame.number 2>/dev/null | wc -l)
if [ "${N:-0}" -eq 0 ]; then
  rm -f "$TMP"
  emit "" "" "capture failed: 0 packets captured (try pqi_become_flags='-H -S -n -i')"
fi
PCAP="$OUT/$LABEL.pcap"
mv -f "$TMP" "$PCAP"

# Decode as TLS whatever the port: on :80 tshark would otherwise try HTTP and miss the ClientHello.
DEC="tcp.port==$PORT,tls"
[ -n "$(tshark -r "$PCAP" -Y "tcp.srcport == $PORT && tcp.flags.syn == 1 && tcp.flags.ack == 1" \
  -T fields -e frame.number 2>/dev/null | head -1)" ] && TCP=accepted
CH=$(tshark -r "$PCAP" -d "$DEC" -Y 'tls.handshake.type == 1' -T fields -e tls.handshake.extensions_supported_group 2>/dev/null | head -1)
# last ServerHello wins: after a HelloRetryRequest, the second one is the real selection
SH=$(tshark -r "$PCAP" -d "$DEC" -Y 'tls.handshake.type == 2' -T fields -e tls.handshake.extensions_key_share_group 2>/dev/null | tail -1)

if [ "$TCP" != accepted ]; then
  emit "$CH" "" "no SYN-ACK: nothing accepted a TCP connection on $PORT"
elif [ -z "$SH" ]; then
  emit "$CH" "" "no ServerHello: not a TLS listener"
fi
emit "$CH" "$SH" ""
