# Shared settings for the rhdp/ scripts. Sourced by them, not run.
#
# Everything a run generates (the SSH key, AWS resource IDs, the inventory with public IPs, saved
# output) goes to $QDAY_STATE, outside the repo, so none of it can be committed.
#
# Overrides, from the environment:
#   PROFILE      aws CLI profile for the RHDP sandbox                  qday-rhdp
#   REGION       AWS region of the sandbox       AWS_REGION, else the profile's region, else us-east-2
#   TAG_KEY/TAG  tag on every AWS resource these scripts create;
#                teardown finds exactly those by it                     qday / qday-rhdp
#   VPC_PREFIX   first two octets of the hosts' VPC (a /16)             10.99
#   KC           kubeconfig for the RHDP cluster        ~/.kube/qday-rhdp if it exists, else oc's
#                default (on the order's bastion, oc is already logged in)
#   QDAY_STATE   where generated files go                               ~/.qday-rhdp

PROFILE="${PROFILE:-qday-rhdp}"
PATH="$HOME/.local/bin:$PATH"   # setup.sh installs the aws CLI here
REGION="${REGION:-${AWS_REGION:-$(aws configure get region --profile "${PROFILE:-qday-rhdp}" 2>/dev/null || true)}}"
REGION="${REGION:-us-east-2}"
TAG_KEY="${TAG_KEY:-qday}"
TAG="${TAG:-qday-rhdp}"
VPC_PREFIX="${VPC_PREFIX:-10.99}"
VPC_CIDR="$VPC_PREFIX.0.0/16"
SUBNET_CIDR="$VPC_PREFIX.1.0/24"
KC="${KC:-}"
[[ -z "$KC" && -f "$HOME/.kube/qday-rhdp" ]] && KC="$HOME/.kube/qday-rhdp"
QDAY_STATE="${QDAY_STATE:-$HOME/.qday-rhdp}"
KEY="$QDAY_STATE/$TAG.pem"
STATE="$QDAY_STATE/aws-state.env"
INV="$QDAY_STATE/inventory.yml"
OUTDIR="$QDAY_STATE/out"
RHDP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

A=(--profile "$PROFILE" --region "$REGION")
F=(--filters "Name=tag:$TAG_KEY,Values=$TAG")
TAGSPEC() { echo "ResourceType=$1,Tags=[{Key=$TAG_KEY,Value=$TAG},{Key=Name,Value=$2}]"; }

die() { echo "ERROR: $*" >&2; exit 1; }
need_aws() {
  command -v aws >/dev/null || die "aws not found"
  aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1 || die "aws profile '$PROFILE' not working"
}
need_oc() {
  command -v oc >/dev/null || die "oc not found"
  ocq whoami >/dev/null 2>&1 || die "cluster API not answering, or not logged in (${KC:-oc default kubeconfig})"
}
ocq() { if [[ -n "$KC" ]]; then oc --kubeconfig="$KC" "$@"; else oc "$@"; fi; }

# resolve4 NAME: the first IPv4 address NAME resolves to. getent on Linux (the order's bastion ships a
# dig that fails to load against its OpenSSL); python3 on a Mac, which has no getent.
resolve4() {
  local ip
  ip=$(getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 && $1 ~ /^[0-9.]+$/ {print $1}')
  [[ -n "$ip" ]] || ip=$(python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$1" 2>/dev/null)
  echo "$ip"
}

# resolve4_public NAME: as resolve4, but the address the internet sees. In a pod (the FSC Job) the
# cluster's private DNS zone answers for the API name with the internal load balancer's 10.x address,
# which the RHEL hosts, in their own VPC, can't reach. Then ask public DNS over HTTPS (no dig needed).
resolve4_public() {
  local ip
  ip=$(resolve4 "$1")
  if [[ -z "$ip" || "$ip" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]]; then
    ip=$(curl -s --max-time 10 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$1&type=A" \
      | jq -r '[.Answer[]? | select(.type == 1) | .data][0] // empty' 2>/dev/null || true)
  fi
  echo "$ip"
}

# This machine SSHes to the hosts too (live-wireshark.sh's second hop, to qday-tap). After a
# stop/start its public IP can be a new one, so allow the current one on tcp/22 if it isn't yet.
allow_this_machine() {
  local ip sg allowed
  ip=$(curl -s --max-time 5 https://checkip.amazonaws.com | tr -d '[:space:]' || true)
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echo "could not learn this machine's public IP: tcp/22 not checked"; return 0; }
  sg=$(aws ec2 describe-security-groups "${A[@]}" "${F[@]}" --query 'SecurityGroups[0].GroupId' --output text)
  allowed=$(aws ec2 describe-security-groups "${A[@]}" --group-ids "$sg" \
    --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`].IpRanges[].CidrIp' --output text)
  if grep -qwF "$ip/32" <<<"$allowed"; then echo "this machine already allowed on tcp/22"; return 0; fi
  aws ec2 authorize-security-group-ingress "${A[@]}" --group-id "$sg" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$ip/32,Description=qday-bastion}]" >/dev/null || return 1
  echo "added tcp/22 from this machine's public IP"
}

# One field of a host's inventory line: inv_field <host> 1 = public IP, 2 = private IP.
inv_field() { sed -nE "s/^ *$1: \{ ansible_host: ([0-9.]+), private_ip: ([0-9.]+) \}.*/\\$2/p" "$INV"; }

# Write the Ansible inventory from "name public-ip private-ip" rows on stdin. The groups are the
# ones the playbooks target, so every playbook runs unchanged with -i "$INV".
write_inventory() {
  local rows; rows="$(cat)"
  line() { awk -v n="$1" '$1 == n { printf "        %s: { ansible_host: %s, private_ip: %s }\n", $1, $2, $3 }' <<<"$rows"; }
  mkdir -p "$QDAY_STATE"
  {
    echo "# Generated by rhdp/$(basename "$0") $(date -u +%Y-%m-%dT%H:%M:%SZ). Holds public IPs: never commit."
    echo "all:"
    echo "  vars:"
    echo "    ansible_user: ec2-user"
    echo "    ansible_ssh_private_key_file: $KEY"
    echo "    ansible_ssh_common_args: -o StrictHostKeyChecking=accept-new   # new hosts: trust on first use"
    echo "  children:"
    echo "    qday_targets:"
    echo "      hosts:"
    line qday-legacy-b; line qday-legacy-a; line qday-modern-a
    echo "    servers:"
    echo "      hosts:"
    echo "        qday-legacy-b:"
    echo "        qday-modern-a:"
    echo "    clients:"
    echo "      hosts:"
    echo "        qday-legacy-a:"
    echo "    scanner:            # probes from here; RHEL 10.2 stock DEFAULT offers X25519MLKEM768"
    echo "      hosts:"
    echo "        qday-modern-a:"
    echo "    capture:"
    echo "      hosts:"
    line qday-tap
  } > "$INV"
  chmod 600 "$INV"
}
