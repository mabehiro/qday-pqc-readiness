#!/usr/bin/env bash
# Build the four RHEL hosts of the Q-Day demo in the RHDP order's AWS sandbox. Runs on your laptop.
#
#   bash rhdp/aws-up.sh plan     # READ-ONLY: the AMIs, sizes and network it would create
#   bash rhdp/aws-up.sh apply    # CREATES them: VPC, subnet, IGW, security group, key pair, 4 instances
#
# Every resource is tagged $TAG_KEY=$TAG; aws-down.sh removes exactly those and nothing else.
# Hosts (m6i because VPC Traffic Mirroring needs Nitro, and the tap depends on it):
#   qday-legacy-a  RHEL 9.8   m6i.large  40 GB    TLS client
#   qday-legacy-b  RHEL 9.8   m6i.large  40 GB    TLS server, the mirror source
#   qday-modern-a  RHEL 10.2  m6i.large  40 GB    already hybrid post-quantum; the discovery scanner
#   qday-tap       RHEL 10.2  m6i.large  100 GB   capture host, the mirror target
# AAP is not built here: the RHDP order runs AAP 2.7 on its cluster.
#
# Writes, in $QDAY_STATE (see lib.sh): the SSH key for ec2-user, aws-state.env (resource IDs) and
# inventory.yml (the playbooks' groups, public IPs).
set -euo pipefail
. "$(dirname "$0")/lib.sh"

MODE="${1:-}"
AZ="${AZ:-${REGION}a}"
TYPE="${TYPE:-m6i.large}"
RH_OWNER=309956199498   # Red Hat's public AMI account

[[ "$MODE" == plan || "$MODE" == apply ]] || die "usage: $0 plan|apply"
need_aws

ami() {  # newest official AMI for an exact minor, e.g. 9.8.0
  aws ec2 describe-images "${A[@]}" --owners "$RH_OWNER" \
    --filters "Name=name,Values=RHEL-$1_HVM-*-x86_64-*-Hourly2-GP3" 'Name=state,Values=available' \
    --query 'reverse(sort_by(Images,&CreationDate))[0].[ImageId,Name]' --output text
}
read -r AMI9 AMI9_NAME   < <(ami 9.8.0)
read -r AMI10 AMI10_NAME < <(ami 10.2.0)
[[ "$AMI9"  == ami-* ]] || die "no RHEL 9.8 AMI in $REGION"
[[ "$AMI10" == ami-* ]] || die "no RHEL 10.2 AMI in $REGION"

# SSH is allowed from this laptop's public IP only. Add more with SSH_CIDRS="<cidr> <cidr>".
MYIP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')" || die "could not find this laptop's public IP"
SSH_CIDRS="${SSH_CIDRS:-$MYIP/32}"

HOSTS=( "qday-legacy-a $AMI9 40" "qday-legacy-b $AMI9 40" "qday-modern-a $AMI10 40" "qday-tap $AMI10 100" )

echo "region     $REGION ($AZ)"
echo "tag        $TAG_KEY=$TAG"
echo "network    VPC $VPC_CIDR, subnet $SUBNET_CIDR, public IPs, IGW"
echo "ssh from   $SSH_CIDRS   (all traffic allowed between the four hosts)"
echo "RHEL 9.8   $AMI9   $AMI9_NAME"
echo "RHEL 10.2  $AMI10  $AMI10_NAME"
for h in "${HOSTS[@]}"; do set -- $h; printf '  %-14s %-22s %-10s %s GB\n' "$1" "$2" "$TYPE" "$3"; done
[[ "$MODE" == plan ]] && { echo "plan only: nothing created"; exit 0; }

# ---------------- apply ----------------
EXISTING="$(aws ec2 describe-vpcs "${A[@]}" "${F[@]}" --query 'Vpcs[].VpcId' --output text)"
[[ -z "$EXISTING" ]] || die "a $TAG VPC already exists ($EXISTING): run aws-down.sh first"
mkdir -p "$QDAY_STATE"; chmod 700 "$QDAY_STATE"
: > "$STATE"
save() { echo "$1=$2" >> "$STATE"; echo "  $1=$2"; }

echo "== network"
VPC=$(aws ec2 create-vpc "${A[@]}" --cidr-block "$VPC_CIDR" --tag-specifications "$(TAGSPEC vpc "$TAG")" --query Vpc.VpcId --output text); save VPC "$VPC"
aws ec2 wait vpc-available "${A[@]}" --vpc-ids "$VPC"
aws ec2 modify-vpc-attribute "${A[@]}" --vpc-id "$VPC" --enable-dns-hostnames '{"Value":true}'
IGW=$(aws ec2 create-internet-gateway "${A[@]}" --tag-specifications "$(TAGSPEC internet-gateway "$TAG")" --query InternetGateway.InternetGatewayId --output text); save IGW "$IGW"
aws ec2 attach-internet-gateway "${A[@]}" --vpc-id "$VPC" --internet-gateway-id "$IGW"
SUBNET=$(aws ec2 create-subnet "${A[@]}" --vpc-id "$VPC" --cidr-block "$SUBNET_CIDR" --availability-zone "$AZ" --tag-specifications "$(TAGSPEC subnet "$TAG")" --query Subnet.SubnetId --output text); save SUBNET "$SUBNET"
aws ec2 modify-subnet-attribute "${A[@]}" --subnet-id "$SUBNET" --map-public-ip-on-launch
RTB=$(aws ec2 create-route-table "${A[@]}" --vpc-id "$VPC" --tag-specifications "$(TAGSPEC route-table "$TAG")" --query RouteTable.RouteTableId --output text); save RTB "$RTB"
aws ec2 create-route "${A[@]}" --route-table-id "$RTB" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW" >/dev/null
aws ec2 associate-route-table "${A[@]}" --route-table-id "$RTB" --subnet-id "$SUBNET" >/dev/null

echo "== security group"
SG=$(aws ec2 create-security-group "${A[@]}" --vpc-id "$VPC" --group-name "$TAG" --description "Q-Day demo hosts" --tag-specifications "$(TAGSPEC security-group "$TAG")" --query GroupId --output text); save SG "$SG"
aws ec2 authorize-security-group-ingress "${A[@]}" --group-id "$SG" --ip-permissions "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$SG}]" >/dev/null
for c in $SSH_CIDRS; do
  aws ec2 authorize-security-group-ingress "${A[@]}" --group-id "$SG" --protocol tcp --port 22 --cidr "$c" >/dev/null
done

echo "== key pair"
aws ec2 create-key-pair "${A[@]}" --key-name "$TAG" --key-type ed25519 --tag-specifications "$(TAGSPEC key-pair "$TAG")" --query KeyMaterial --output text > "$KEY"
chmod 600 "$KEY"; save KEY "$TAG"

echo "== instances"
IDS=()
for h in "${HOSTS[@]}"; do set -- $h
  id=$(aws ec2 run-instances "${A[@]}" --image-id "$2" --instance-type "$TYPE" --key-name "$TAG" \
        --subnet-id "$SUBNET" --security-group-ids "$SG" \
        --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=$3,VolumeType=gp3,DeleteOnTermination=true}" \
        --tag-specifications "$(TAGSPEC instance "$1")" "$(TAGSPEC volume "$1")" \
        --query 'Instances[0].InstanceId' --output text)
  save "ID_${1//-/_}" "$id"; IDS+=("$id")
done
echo "waiting for running..."
aws ec2 wait instance-running "${A[@]}" --instance-ids "${IDS[@]}"

echo "== inventory"
aws ec2 describe-instances "${A[@]}" --instance-ids "${IDS[@]}" --output text \
  --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,PublicIpAddress,PrivateIpAddress]' | sort | write_inventory
echo "  $INV"
echo
echo "Done. Allow ~1 min for sshd. Next: ansible -i $INV all -m ping"
echo "Remove everything: bash rhdp/aws-down.sh"
