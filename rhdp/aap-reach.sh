#!/usr/bin/env bash
# Let AAP (on the RHDP cluster) reach the EC2 hosts over SSH, and prove it. Runs on your laptop.
#
#   bash rhdp/aap-reach.sh          # READ-ONLY: from inside the AAP controller-task pod, learn the
#                                   # cluster's egress IP and try tcp/22 on each host (reads the SSH
#                                   # banner). Says whether the security group allows that IP.
#   bash rhdp/aap-reach.sh allow    # CHANGES AWS: adds tcp/22 from that egress IP (/32) to the
#                                   # hosts' security group, then tests again.
#
# The test runs with `oc exec` in the existing pod: no AAP objects, no new pods, no keys copied.
# AAP's job pods run on the same cluster, so they leave through the same egress IP. The egress IP
# can change with the cluster, so run this again if AAP jobs start timing out on SSH.
# Output: $QDAY_STATE/out/aap-reach-<time>.txt (holds public IPs).
set -uo pipefail
. "$(dirname "$0")/lib.sh"

MODE="${1:-check}"
NS="${NS:-aap}"
need_oc
need_aws
[[ -f "$INV" ]] || die "no $INV: run aws-up.sh or inventory-refresh.sh"
mkdir -p "$OUTDIR"
exec > >(tee "$OUTDIR/aap-reach-$(date +%Y%m%d-%H%M%S).txt") 2>&1
echo "aap-reach ($MODE)  $(date -u +%Y-%m-%dT%H:%M:%SZ)"

POD=$(ocq get pods -n "$NS" --no-headers -o custom-columns=N:.metadata.name,S:.status.phase | awk '/controller-task/ && $2=="Running" {print $1; exit}')
[[ -n "$POD" ]] || die "no running controller-task pod in namespace $NS"
CTR=$(ocq get pod -n "$NS" "$POD" -o jsonpath='{range .spec.containers[*]}{.name}{"\n"}{end}' | grep -m1 -- '-task$' || true)
[[ -n "$CTR" ]] || CTR=$(ocq get pod -n "$NS" "$POD" -o jsonpath='{.spec.containers[0].name}')
echo "pod $POD  container $CTR"

PROBE='
import socket, sys, urllib.request
try:
    print("egress_ip=" + urllib.request.urlopen("https://checkip.amazonaws.com", timeout=8).read().decode().strip())
except Exception as e:
    print("egress_ip=UNKNOWN (" + type(e).__name__ + ")")
for arg in sys.argv[1:]:
    name, ip = arg.split("=")
    try:
        s = socket.create_connection((ip, 22), timeout=5)
        s.settimeout(5)
        banner = s.recv(64).decode(errors="replace").strip()
        s.close()
        print(f"{name:14} tcp/22 OPEN    {banner}")
    except Exception as e:
        print(f"{name:14} tcp/22 BLOCKED ({type(e).__name__})")
'
ARGS=$(sed -nE 's/^ *(qday-[a-z-]+): \{ ansible_host: ([0-9.]+),.*/\1=\2/p' "$INV" | tr '\n' ' ')

probe() { ocq exec -n "$NS" "$POD" -c "$CTR" -- python3 -c "$PROBE" $ARGS; }

printf '\n===== from the AAP pod =====\n'
R=$(probe); echo "$R"
EGRESS=$(sed -n 's/^egress_ip=\([0-9.]*\)$/\1/p' <<<"$R")

printf '\n===== security group =====\n'
SG=$(aws ec2 describe-security-groups "${A[@]}" "${F[@]}" --query 'SecurityGroups[0].GroupId' --output text)
ALLOWED=$(aws ec2 describe-security-groups "${A[@]}" --group-ids "$SG" \
  --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`].IpRanges[].CidrIp' --output text)
[[ -n "$EGRESS" ]] || die "could not learn the cluster's egress IP from the pod; nothing changed"
if grep -qw "$EGRESS/32" <<<"$ALLOWED"; then
  echo "egress IP already allowed on tcp/22"
  exit 0
fi
echo "egress IP NOT allowed on tcp/22 (aws-up.sh allows only your laptop)"
[[ "$MODE" == allow ]] || { echo "check only: run with 'allow' to add it"; exit 0; }

aws ec2 authorize-security-group-ingress "${A[@]}" --group-id "$SG" \
  --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$EGRESS/32,Description=qday-cluster-egress}]" >/dev/null
echo "added tcp/22 from the cluster egress IP"
printf '\n===== test again from the AAP pod =====\n'
probe
