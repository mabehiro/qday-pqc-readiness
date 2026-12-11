#!/usr/bin/env bash
# When the FSC Job built the lab (rhdp/fsc/), its SSH key, inventory and route certificate are in
# the cluster, in the Secret qday-state. This copies them to $QDAY_STATE on this machine and allows
# this machine's public IP on tcp/22, so live-wireshark.sh (and aws-down.sh, aap-reach.sh) work here.
#
#   bash rhdp/fsc-pull.sh      # set KC, PROFILE and QDAY_STATE as for setup.sh
#
# Changes: files in $QDAY_STATE (overwritten), and one tcp/22 rule in the lab's security group.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
NS="${QDAY_NS:-qday}"
need_oc
need_aws
command -v jq >/dev/null || die "jq not found"

saved=$(ocq get secret qday-state -n "$NS" -o json 2>/dev/null) || die "no Secret qday-state in namespace $NS: has the FSC Job run?"
mkdir -p "$OUTDIR" && chmod 700 "$QDAY_STATE"
for f in "$TAG.pem" aws-state.env inventory.yml qbank-route.crt qbank-route.key; do
  v=$(jq -r --arg k "$f" '.data[$k] // empty' <<<"$saved")
  [[ -n "$v" ]] || { echo "  $f: not in the Secret, skipped"; continue; }
  base64 -d <<<"$v" > "$QDAY_STATE/$f" && chmod 600 "$QDAY_STATE/$f" && echo "  $f -> $QDAY_STATE/$f"
done
# The inventory names the key where the pod kept it; point it at this machine's copy.
sed -i.bak "s#ansible_ssh_private_key_file: .*#ansible_ssh_private_key_file: $KEY#" "$INV" && rm -f "$INV.bak"
allow_this_machine || die "could not allow this machine's IP on tcp/22"
echo "done: try 'bash rhdp/live-wireshark.sh --test'"
