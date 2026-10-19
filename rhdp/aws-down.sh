#!/usr/bin/env bash
# Remove everything aws-up.sh and tap-mirror.sh created, found by the tag $TAG_KEY=$TAG.
# Nothing without that tag is touched (the RHDP order's own resources stay).
#
#   bash rhdp/aws-down.sh          # READ-ONLY: lists what it would delete
#   bash rhdp/aws-down.sh delete   # deletes it, and the generated files in $QDAY_STATE
set -uo pipefail
. "$(dirname "$0")/lib.sh"

MODE="${1:-list}"
need_aws

INST=$(aws ec2 describe-instances "${A[@]}" "${F[@]}" 'Name=instance-state-name,Values=pending,running,stopping,stopped' --query 'Reservations[].Instances[].InstanceId' --output text)
VPCS=$(aws ec2 describe-vpcs "${A[@]}" "${F[@]}" --query 'Vpcs[].VpcId' --output text)
KEYS=$(aws ec2 describe-key-pairs "${A[@]}" "${F[@]}" --query 'KeyPairs[].KeyName' --output text)
SESS=$(aws ec2 describe-traffic-mirror-sessions "${A[@]}" "${F[@]}" --query 'TrafficMirrorSessions[].TrafficMirrorSessionId' --output text 2>/dev/null)
TGTS=$(aws ec2 describe-traffic-mirror-targets  "${A[@]}" "${F[@]}" --query 'TrafficMirrorTargets[].TrafficMirrorTargetId' --output text 2>/dev/null)
FLTS=$(aws ec2 describe-traffic-mirror-filters  "${A[@]}" "${F[@]}" --query 'TrafficMirrorFilters[].TrafficMirrorFilterId' --output text 2>/dev/null)

echo "tag:            $TAG_KEY=$TAG"
echo "instances:      ${INST:-none}"
echo "VPCs:           ${VPCS:-none}"
echo "key pairs:      ${KEYS:-none}"
echo "mirror objects: ${SESS:-} ${TGTS:-} ${FLTS:-}"
[[ "$MODE" == delete ]] || { echo "list only: run with 'delete' to remove"; exit 0; }

set -e
for s in $SESS; do aws ec2 delete-traffic-mirror-session "${A[@]}" --traffic-mirror-session-id "$s" >/dev/null; done
for t in $TGTS; do aws ec2 delete-traffic-mirror-target  "${A[@]}" --traffic-mirror-target-id  "$t" >/dev/null; done
for f in $FLTS; do aws ec2 delete-traffic-mirror-filter  "${A[@]}" --traffic-mirror-filter-id  "$f" >/dev/null; done
if [[ -n "$INST" ]]; then
  aws ec2 terminate-instances "${A[@]}" --instance-ids $INST >/dev/null
  echo "waiting for termination..."; aws ec2 wait instance-terminated "${A[@]}" --instance-ids $INST
fi
for v in $VPCS; do
  for sg in $(aws ec2 describe-security-groups "${A[@]}" --filters "Name=vpc-id,Values=$v" --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text); do
    aws ec2 delete-security-group "${A[@]}" --group-id "$sg"; done
  for sn in $(aws ec2 describe-subnets "${A[@]}" --filters "Name=vpc-id,Values=$v" --query 'Subnets[].SubnetId' --output text); do
    aws ec2 delete-subnet "${A[@]}" --subnet-id "$sn"; done
  for rt in $(aws ec2 describe-route-tables "${A[@]}" --filters "Name=vpc-id,Values=$v" --query 'RouteTables[?!(Associations[?Main==`true`])].RouteTableId' --output text); do
    aws ec2 delete-route-table "${A[@]}" --route-table-id "$rt"; done
  for gw in $(aws ec2 describe-internet-gateways "${A[@]}" --filters "Name=attachment.vpc-id,Values=$v" --query 'InternetGateways[].InternetGatewayId' --output text); do
    aws ec2 detach-internet-gateway "${A[@]}" --internet-gateway-id "$gw" --vpc-id "$v"
    aws ec2 delete-internet-gateway "${A[@]}" --internet-gateway-id "$gw"; done
  aws ec2 delete-vpc "${A[@]}" --vpc-id "$v"
done
for k in $KEYS; do aws ec2 delete-key-pair "${A[@]}" --key-name "$k"; done
rm -f "$KEY" "$STATE" "$INV"
echo "Removed."
