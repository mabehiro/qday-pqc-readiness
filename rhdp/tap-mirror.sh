#!/usr/bin/env bash
# AWS VPC Traffic Mirroring from qday-legacy-b to qday-tap: the tap's copy of the bank traffic,
# which the demo archives as "harvested". Runs on your laptop.
#
#   bash rhdp/tap-mirror.sh plan     # READ-ONLY: the two ENIs and any existing mirror objects
#   bash rhdp/tap-mirror.sh apply    # CREATES a mirror target, a filter (2 rules) and a session
#
# Mirrors TCP inside the VPC only ($VPC_CIDR, both directions) from legacy-b's ENI to the tap's.
# SSH from your laptop and the cluster traffic are not mirrored. Frames reach the tap wrapped in
# VXLAN (UDP 4789); the security group already allows all traffic between the four hosts.
# Every object is tagged $TAG_KEY=$TAG, so aws-down.sh removes them with the rest.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

MODE="${1:-plan}"
need_aws

eni() {
  aws ec2 describe-instances "${A[@]}" "${F[@]}" "Name=tag:Name,Values=$1" 'Name=instance-state-name,Values=running' \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' --output text
}
SRC=$(eni qday-legacy-b); DST=$(eni qday-tap)
[[ "$SRC" == eni-* && "$DST" == eni-* ]] || die "legacy-b or tap not running (got '$SRC' '$DST')"

echo "source  qday-legacy-b  $SRC"
echo "target  qday-tap       $DST"
echo "filter  TCP, $VPC_CIDR <-> $VPC_CIDR, ingress + egress"
EXISTING=$(aws ec2 describe-traffic-mirror-sessions "${A[@]}" "${F[@]}" --query 'length(TrafficMirrorSessions)' --output text)
echo "existing sessions: $EXISTING"
[[ "$MODE" == apply ]] || { echo "plan only: run with 'apply' to create"; exit 0; }
[[ "$EXISTING" == 0 ]] || die "a tagged mirror session already exists; not creating another"

TGT=$(aws ec2 create-traffic-mirror-target "${A[@]}" --network-interface-id "$DST" \
  --description "qday-tap" --tag-specifications "$(TAGSPEC traffic-mirror-target qday-tap)" \
  --query 'TrafficMirrorTarget.TrafficMirrorTargetId' --output text)
FLT=$(aws ec2 create-traffic-mirror-filter "${A[@]}" --description "qday tcp in vpc" \
  --tag-specifications "$(TAGSPEC traffic-mirror-filter qday-tcp)" \
  --query 'TrafficMirrorFilter.TrafficMirrorFilterId' --output text)
for dir in ingress egress; do
  aws ec2 create-traffic-mirror-filter-rule "${A[@]}" --traffic-mirror-filter-id "$FLT" \
    --traffic-direction "$dir" --rule-number 100 --rule-action accept --protocol 6 \
    --source-cidr-block "$VPC_CIDR" --destination-cidr-block "$VPC_CIDR" >/dev/null
done
SES=$(aws ec2 create-traffic-mirror-session "${A[@]}" --network-interface-id "$SRC" \
  --traffic-mirror-target-id "$TGT" --traffic-mirror-filter-id "$FLT" --session-number 1 \
  --tag-specifications "$(TAGSPEC traffic-mirror-session qday-legacy-b-to-tap)" \
  --query 'TrafficMirrorSession.TrafficMirrorSessionId' --output text)

mkdir -p "$QDAY_STATE"
{ echo "MIRROR_TARGET=$TGT"; echo "MIRROR_FILTER=$FLT"; echo "MIRROR_SESSION=$SES"; } >> "$STATE"
echo "created  target $TGT  filter $FLT  session $SES"
