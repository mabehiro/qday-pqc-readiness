#!/usr/bin/env bash
# Watch the bank's traffic live in Wireshark on your Mac, as the tap records it. Runs on your Mac,
# not on the bastion.
#
#   bash rhdp/live-wireshark.sh lab-user@<bastion-host> [port]          # open Wireshark, live
#   bash rhdp/live-wireshark.sh lab-user@<bastion-host> [port] --test   # 15 s, count bytes only
#
# The bastion SSH login and port are on the RHDP order page. Two hops: your Mac -> the bastion ->
# qday-tap, using the key setup.sh left on the bastion. On the tap, tcpdump writes to the SSH pipe
# instead of a file, so nothing is stored and nothing is installed there. Closing Wireshark ends the
# pipe, and tcpdump exits on its next packet.
#
# Wireshark opens showing ServerHellos only, with Wireshark's usual columns plus Group (29 = x25519,
# classical; 4588 = X25519MLKEM768, hybrid).
# Launch Remediate in AAP and watch new rows change from 29 to 4588.
set -uo pipefail

die() { echo "live-wireshark: $*" >&2; exit 1; }
# Which hop failed, from the outer ssh's exit status: 255 is the Mac -> bastion SSH itself; REMOTE
# exits 3 when the bastion -> qday-tap SSH fails.
hop_failed() {
  case "$1" in
    255) die "Mac -> $BASTION:$PORT: SSH failed: check the login and port on the RHDP order page" ;;
    3) die "bastion -> qday-tap: SSH failed. The bastion's public IP is probably not allowed on tcp/22
  (it can change after a stop/start): on the bastion, run 'bash rhdp/setup.sh refresh'" ;;
  esac
}

BASTION="${1:-}"; PORT=22; TEST=""
[[ -n "$BASTION" && "$BASTION" != -* ]] || die "usage: bash rhdp/live-wireshark.sh lab-user@<bastion-host> [port] [--test]"
for a in "${@:2}"; do
  case "$a" in
    --test) TEST=1 ;;
    *[!0-9]*|'') die "not a port: $a" ;;
    *) PORT="$a" ;;
  esac
done

FILTER="tcp port 443 and host qday-legacy-a and host qday-legacy-b"
# Runs on the bastion: find the tap in setup.sh's inventory, then stream its capture to stdout.
REMOTE='TAP=$(sed -nE "s/.*qday-tap: \{ ansible_host: ([0-9.]+).*/\1/p" ~/.qday-rhdp/inventory.yml)
[ -n "$TAP" ] || { echo "no qday-tap in ~/.qday-rhdp/inventory.yml: run setup.sh refresh" >&2; exit 1; }
ssh -i ~/.qday-rhdp/qday-rhdp.pem -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
  ec2-user@"$TAP" sudo '"${TEST:+timeout 15 }"'tcpdump -i qday-mirror -U -w - "'"$FILTER"'"
rc=$?; [ "$rc" -ne 255 ] || exit 3; exit "$rc"'

if [[ -n "$TEST" ]]; then
  echo "15-second test: Mac -> $BASTION:$PORT -> qday-tap"
  BYTES=$(ssh -o ConnectTimeout=10 -p "$PORT" "$BASTION" "$REMOTE" | wc -c | tr -d ' '); RC=$?
  if [[ "$BYTES" -gt 24 ]]; then
    echo "OK: $BYTES bytes of capture reached this Mac"
  else
    hop_failed "$RC"
    die "no packets arrived ($BYTES bytes; see any message above): is the bank running and the
  tap's qday-mirror up? On the bastion: 'bash rhdp/setup.sh check'"
  fi
  exit 0
fi

WS=$(command -v wireshark || true)
[[ -n "$WS" ]] || WS=/Applications/Wireshark.app/Contents/MacOS/Wireshark
[[ -x "$WS" ]] || die "Wireshark not found: install it from wireshark.org (or 'brew install --cask wireshark')"

# Preferences for this window only (-o): nothing is saved to your Wireshark profile.
COLUMNS='"No.","%m","Time","%t","Source","%s","Destination","%d","Protocol","%p","Length","%L","Group","%Cus:tls.handshake.extensions_key_share_group:0:R","Info","%i"'
# No exit-status check here: closing Wireshark breaks the pipe, and ssh's status then says nothing
# about the hops. If Wireshark stays empty, close it and run --test, which names the failing hop.
echo "Mac -> $BASTION:$PORT -> qday-tap: streaming. Close Wireshark to stop (empty? run --test)."
ssh -o ConnectTimeout=10 -p "$PORT" "$BASTION" "$REMOTE" \
  | "$WS" -k -i - -Y 'tls.handshake.type == 2' -o "gui.column.format:$COLUMNS"
