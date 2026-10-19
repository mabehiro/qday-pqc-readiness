#!/usr/bin/env bash
# Rewrite the inventory from the hosts' current IPs. A stop/start gives an EC2 host a new public
# IP, so the inventory from aws-up.sh goes stale. AWS is only read here.
#
#   bash rhdp/inventory-refresh.sh
#
# Locally it keeps the old inventory as inventory.yml.<time>, writes the new one, and removes
# ~/.ssh/known_hosts entries for the new public IPs (EC2 recycles IPs, and a stale key would block
# SSH). It prints host names and changed/same, not IPs. It also says whether this machine may still
# SSH in; it does not change the security group ('setup.sh vms' and 'refresh' do).
#
# AAP on the cluster uses the same public IPs: after a refresh, update the AAP inventory too.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

need_aws

ROWS=$(aws ec2 describe-instances "${A[@]}" "${F[@]}" 'Name=instance-state-name,Values=running' --output text \
  --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,PublicIpAddress,PrivateIpAddress]' | sort)
N=$(grep -c . <<<"$ROWS" || true)
if [[ "$N" -ne 4 ]] || grep -q None <<<"$ROWS"; then
  echo "ERROR: want 4 running hosts with public IPs, found $N:" >&2
  awk '{print "  " $1, ($2=="None" ? "(no public IP)" : "")}' <<<"$ROWS" >&2
  echo "Inventory left unchanged." >&2; exit 1
fi

[[ -f "$INV" ]] && cp -p "$INV" "$INV.$(date +%Y%m%d-%H%M%S)"
OLD="$(cat "$INV" 2>/dev/null || true)"
write_inventory <<<"$ROWS"

echo "== inventory: $INV"
while read -r n pub priv; do
  if grep -q "$n: { ansible_host: $pub, private_ip: $priv }" <<<"$OLD"; then s=same; else s=CHANGED; fi
  printf '  %-14s %s\n' "$n" "$s"
  ssh-keygen -R "$pub" >/dev/null 2>&1 || true
done <<<"$ROWS"

echo "== SSH from this machine"
SG=$(aws ec2 describe-security-groups "${A[@]}" "${F[@]}" --query 'SecurityGroups[0].GroupId' --output text)
ALLOWED=$(aws ec2 describe-security-groups "${A[@]}" --group-ids "$SG" \
  --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`].IpRanges[].CidrIp' --output text)
MYIP=$(curl -s --max-time 5 https://checkip.amazonaws.com || true)
if [[ -n "$MYIP" ]] && grep -qw "$MYIP/32" <<<"$ALLOWED"; then
  echo "  allowed. Next: ansible -i $INV all -m ping"
else
  echo "  NOT allowed: this machine's public IP isn't in the security group (it changed since aws-up.sh)."
  echo "  SSH will time out until tcp/22 from it is added to security group $SG ('setup.sh vms' adds it)."
fi
