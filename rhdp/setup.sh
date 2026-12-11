#!/usr/bin/env bash
# Set up the Q-Day lab on an RHDP order (OpenShift 4.22 + AAP + an AWS account). Run it from a clone
# of this repo wherever oc is logged in to the cluster: a laptop (KC=kubeconfig), the order's bastion,
# or a pod on the cluster (rhdp/fsc-run.sh, the Field Sourced Content Job). Stages run in this order,
# and each is safe to run again:
#
#   bash rhdp/setup.sh aws-cli     # install the AWS CLI in ~/.local (no sudo)
#   bash rhdp/setup.sh aws-login   # store the sandbox keys from the RHDP order page (prompts), or from
#                                  # AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_REGION when set
#   bash rhdp/setup.sh vms         # the 4 RHEL hosts and the tap mirror (or refresh their IPs);
#                                  # lets this machine's current IP SSH to them
#   bash rhdp/setup.sh aap         # the order's AAP: project, SSH credential, inventory, setup and demo templates
#   bash rhdp/setup.sh configure   # AAP jobs: bootstrap, bank workload, baseline check
#   bash rhdp/setup.sh tap         # AAP job: unwrap the traffic mirror on the tap; check it sees the bank
#   bash rhdp/setup.sh bank-app    # the bank on OpenShift, behind a film-safe edge route
#   bash rhdp/setup.sh check       # AAP jobs: baseline, tap, route (ready for the demo?)
#
#   bash rhdp/setup.sh refresh     # after RHDP's scheduled stop/start: new IPs into AAP, then check
#
#   bash rhdp/setup.sh all         # all of the above, in order
#
# Nothing here installs Ansible: the playbooks run as jobs in the AAP the order already has.
# Generated files (SSH key, IPs, job output) go to ~/.qday-rhdp, outside the repo.
#
# While the repo is private, put a read-only GitHub token in ~/.qday-rhdp/github-token before the
# 'aap' stage: AAP gets it as a Source Control credential. A public clone needs none.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/aap-lib.sh"

STAGES=(aws-cli aws-login vms aap configure tap bank-app check)
REPO="$(cd "$RHDP/.." && pwd)"
ORG="${AAP_ORG:-Default}"   # an existing organization (AAP's gateway owns organizations)
PROJECT="Q-Day PQC demo"
INVENTORY="Q-Day fleet"
MACHINE_CRED="Q-Day lab SSH"
SCM_CRED="Q-Day repo token"
TOKEN_FILE="$QDAY_STATE/github-token"
T_BOOTSTRAP="Setup — bootstrap the hosts"
T_WORKLOAD="Setup — bank workload"
T_BASELINE="Setup — baseline check (before)"
T_TAP="Setup — tap"
T_ROUTE="Setup — route check (hybrid)"
T_ROUTE_CLIENT="Setup — route check from the legacy client"
T_DISCOVER="Discover — post-quantum exposure"
T_REMEDIATE="Remediate — legacy tier to DEFAULT:PQ"
T_REVERT="Revert — legacy tier to DEFAULT (rehearsal)"
T_CHECK="Check — crypto policy"
L_DEMO="Q-Day demo"     # filter Templates by this label to show only the four demo templates
L_SETUP="Q-Day setup"

banner() { printf '\n######## setup: %s\n' "$*"; }

# ---------------------------------------------------------------- aws-cli
stage_aws-cli() {
  if command -v aws >/dev/null; then echo "aws CLI present: $(aws --version 2>&1)"; return 0; fi
  local tmp; tmp=$(mktemp -d)
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$tmp/awscli.zip" || die "download failed"
  if command -v unzip >/dev/null; then
    unzip -q "$tmp/awscli.zip" -d "$tmp"
  else  # python's zipfile, keeping the executable bits the installer needs
    python3 - "$tmp/awscli.zip" "$tmp" <<'EOF'
import os, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
for i in z.infolist():
    p = z.extract(i, sys.argv[2])
    mode = i.external_attr >> 16
    if mode: os.chmod(p, mode)
EOF
  fi
  "$tmp/aws/install" -i "$HOME/.local/aws-cli" -b "$HOME/.local/bin" --update >/dev/null || die "aws CLI install failed"
  rm -rf "$tmp"
  echo "installed: $(aws --version 2>&1)  ($HOME/.local/bin/aws)"
}

# ---------------------------------------------------------------- aws-login
stage_aws-login() {
  command -v aws >/dev/null || die "no aws CLI: run 'setup.sh aws-cli' first"
  if aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1; then
    echo "profile '$PROFILE' works (region $(aws configure get region --profile "$PROFILE"))"; return 0
  fi
  if [[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
    # Unattended (the FSC Job): write the profile from the environment. The CLI prefers --profile
    # over these variables, so every later call goes through the profile, as on a laptop.
    aws configure set aws_access_key_id "$AWS_ACCESS_KEY_ID" --profile "$PROFILE"
    aws configure set aws_secret_access_key "$AWS_SECRET_ACCESS_KEY" --profile "$PROFILE"
    aws configure set region "$REGION" --profile "$PROFILE"
    aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1 || die "the AWS keys in the environment don't work"
    echo "profile '$PROFILE' written from the environment (region $REGION)"; return 0
  fi
  [[ -t 0 ]] || die "no working profile '$PROFILE', no AWS_ACCESS_KEY_ID in the environment, and no terminal to ask"
  echo "Enter the AWS sandbox credentials from your RHDP order page."
  echo "Region: the sandbox's region from the same page (us-east-2 if it names none)."
  aws configure --profile "$PROFILE"
  aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1 || die "those credentials don't work"
  echo "profile '$PROFILE' works"
}

# ---------------------------------------------------------------- vms
# allow_this_machine (lib.sh): this machine SSHes to the hosts too (live-wireshark.sh).

stage_vms() {
  need_aws
  local vpc sess
  vpc=$(aws ec2 describe-vpcs "${A[@]}" "${F[@]}" --query 'Vpcs[0].VpcId' --output text)
  if [[ "$vpc" == vpc-* ]]; then
    echo "hosts already built ($vpc): refreshing their IPs"
    bash "$RHDP/inventory-refresh.sh" || return 1
  else
    bash "$RHDP/aws-up.sh" apply || return 1
  fi
  allow_this_machine || return 1
  sess=$(aws ec2 describe-traffic-mirror-sessions "${A[@]}" "${F[@]}" --query 'length(TrafficMirrorSessions)' --output text)
  if [[ "$sess" == 0 ]]; then
    echo "waiting 60s for the hosts' network interfaces before the mirror..."; sleep 60
    bash "$RHDP/tap-mirror.sh" apply || return 1
  else
    echo "tap mirror session present"
  fi
}

# ---------------------------------------------------------------- aap
repo_url() {  # the clone's origin as an https URL, without any credentials in it
  git -C "$REPO" remote get-url origin | sed -E 's#^git@([^:]+):#https://\1/#; s#^ssh://git@([^/]+)/#https://\1/#; s#https://[^@/]+@#https://#'
}

stage_aap() {
  need_aws
  [[ -f "$INV" && -f "$KEY" ]] || die "no inventory or SSH key in $QDAY_STATE: run 'setup.sh vms' first"
  aap_connect || return 1
  local org scm_type mach_type scm_cred=null cred inv url branch proj upd gid hid h g t tid

  org=$(aap_id organizations "$ORG"); [[ -n "$org" ]] || die "no organization '$ORG' in AAP (set AAP_ORG)"
  echo "organization $ORG ($org)"

  if [[ -s "$TOKEN_FILE" ]]; then
    scm_type=$(aap_id credential_types "Source Control")
    scm_cred=$(aap_upsert credentials "$SCM_CRED" "$(jq -n --arg n "$SCM_CRED" --argjson o "$org" --argjson t "$scm_type" \
      --rawfile tok "$TOKEN_FILE" '{name:$n, organization:$o, credential_type:$t, inputs:{username:"git", password:($tok|rtrimstr("\n"))}}')")
    echo "credential $SCM_CRED ($scm_cred)"
  fi

  mach_type=$(aap_id credential_types "Machine")
  cred=$(aap_upsert credentials "$MACHINE_CRED" "$(jq -n --arg n "$MACHINE_CRED" --argjson o "$org" --argjson t "$mach_type" \
    --rawfile key "$KEY" '{name:$n, organization:$o, credential_type:$t, inputs:{username:"ec2-user", ssh_key_data:$key, become_method:"sudo"}}')")
  echo "credential $MACHINE_CRED ($cred)"

  url=$(repo_url); branch=$(git -C "$REPO" branch --show-current); branch=${branch:-$(git -C "$REPO" rev-parse HEAD)}
  proj=$(aap_upsert projects "$PROJECT" "$(jq -n --arg n "$PROJECT" --argjson o "$org" --arg u "$url" --arg b "$branch" --argjson c "$scm_cred" \
    '{name:$n, organization:$o, scm_type:"git", scm_url:$u, scm_branch:$b, credential:$c, scm_update_on_launch:false}')")
  echo "project $PROJECT ($proj): $url @ $branch; syncing"
  upd=$(aap_raw POST "/projects/$proj/update/" '{}' | jq -r '.project_update // .id')
  aap_wait project_updates "$upd" 600 || die "project sync failed (a private repo needs $TOKEN_FILE)"

  inv=$(aap_upsert inventories "$INVENTORY" "$(jq -n --arg n "$INVENTORY" --argjson o "$org" '{name:$n, organization:$o}')")
  echo "inventory $INVENTORY ($inv)"
  for h in qday-legacy-a qday-legacy-b qday-modern-a qday-tap; do
    hid=$(aap_upsert hosts "$h" "$(jq -n --arg n "$h" --argjson i "$inv" --arg pub "$(inv_field "$h" 1)" --arg priv "$(inv_field "$h" 2)" \
      '{name:$n, inventory:$i, variables:({ansible_host:$pub, private_ip:$priv}|tojson)}')" "inventory=$inv" "/inventories/$inv/hosts/")
    echo "  host $h ($hid)"
  done
  # groups, the ones the playbooks target
  for g in "qday_targets:qday-legacy-a qday-legacy-b qday-modern-a" "servers:qday-legacy-b qday-modern-a" \
           "clients:qday-legacy-a" "scanner:qday-modern-a" "capture:qday-tap"; do
    gid=$(aap_upsert groups "${g%%:*}" "$(jq -n --arg n "${g%%:*}" --argjson i "$inv" '{name:$n, inventory:$i}')" "inventory=$inv" "/inventories/$inv/groups/")
    for h in ${g#*:}; do
      aap_raw POST "/groups/$gid/hosts/" "$(jq -n --argjson id "$(aap_id hosts "$h" "inventory=$inv")" '{id:$id}')" >/dev/null 2>&1 || true
    done
    echo "  group ${g%%:*}: ${g#*:}"
  done

  for t in "$T_BOOTSTRAP|pqc-demo/playbooks/00-bootstrap.yml" "$T_WORKLOAD|pqc-demo/playbooks/20-bank-workload.yml" \
           "$T_BASELINE|pqc-demo/playbooks/10-baseline-check.yml" "$T_TAP|pqc-demo/playbooks/05-tap.yml" \
           "$T_ROUTE|pqc-demo/playbooks/06-route-check.yml" \
           "$T_ROUTE_CLIENT|pqc-demo/playbooks/07-route-check-client.yml"; do
    tid=$(aap_upsert job_templates "${t%%|*}" "$(jq -n --arg n "${t%%|*}" --arg p "${t#*|}" --argjson i "$inv" --argjson pr "$proj" \
      '{name:$n, job_type:"run", inventory:$i, project:$pr, playbook:$p, verbosity:0, become_enabled:true, allow_simultaneous:false}')")
    aap_raw POST "/job_templates/$tid/credentials/" "$(jq -n --argjson id "$cred" '{id:$id}')" >/dev/null 2>&1 || true
    label_on "$tid" "$L_SETUP" "$org"
    echo "template ${t%%|*} ($tid)"
  done

  demo_templates "$org" "$inv" "$proj" "$cred" || return 1

  echo "== SSH from AAP to the hosts"
  bash "$RHDP/aap-reach.sh" allow
}

# The four templates the demo launches on camera. Verbosity 0 (above it, discovery prints the
# cluster's API IP), no limit (rows would vanish from the table), no concurrent runs, nothing
# prompted. Discover gets the API IP as the default of a Password survey: AAP stores it encrypted,
# the launch dialog shows dots and the job shows $encrypted$, so the address stays off screen.
demo_template() {  # NAME PLAYBOOK INVENTORY PROJECT CREDENTIAL [EXTRA_VARS_JSON]: prints the id
  local tid ev="${6:-}"
  tid=$(aap_upsert job_templates "$1" "$(jq -n --arg n "$1" --arg p "$2" --argjson i "$3" --argjson pr "$4" --argjson ev "${ev:-null}" \
    '{name:$n, job_type:"run", inventory:$i, project:$pr, playbook:$p, verbosity:0, become_enabled:true,
      allow_simultaneous:false, limit:"", job_slice_count:1, extra_vars:(($ev // {})|tojson)}')") || return 1
  aap_raw POST "/job_templates/$tid/credentials/" "$(jq -n --argjson id "$5" '{id:$id}')" >/dev/null 2>&1 || true
  echo "$tid"
}

label_on() {  # TEMPLATE_ID LABEL ORGANIZATION_ID
  local lid
  lid=$(aap_upsert labels "$2" "$(jq -n --arg n "$2" --argjson o "$3" '{name:$n, organization:$o}')" "organization=$3") || return 0
  aap_raw POST "/job_templates/$1/labels/" "$(jq -n --argjson id "$lid" '{id:$id}')" >/dev/null 2>&1 || true
}

survey_on() {  # TEMPLATE_ID QUESTION_JSON: a one-question survey, switched on
  aap_raw POST "/job_templates/$1/survey_spec/" "$(jq -n --argjson q "$2" '{name:"", description:"", spec:[$q]}')" >/dev/null || return 1
  aap_raw PATCH "/job_templates/$1/" '{"survey_enabled":true}' >/dev/null
}

demo_templates() {  # ORGANIZATION INVENTORY PROJECT CREDENTIAL
  local org="$1" api_ip ing_ip tid t
  shift
  cluster_ips

  tid=$(demo_template "$T_DISCOVER" pqc-demo/playbooks/30-discover.yml "$@") || return 1
  survey_on "$tid" "$(jq -n --arg d "$api_ip" '{question_name:"OpenShift API address", question_description:"",
    variable:"qday_sno_a_api_ip", type:"password", required:true, default:$d, min:0, max:64}')" || return 1
  echo "template $T_DISCOVER ($tid): survey set (address hidden)"

  tid=$(demo_template "$T_REMEDIATE" pqc-demo/playbooks/40-remediate.yml "$@") || return 1
  echo "template $T_REMEDIATE ($tid)"

  tid=$(demo_template "$T_REVERT" pqc-demo/playbooks/40-remediate.yml "$@" '{"qday_legacy_policy":"DEFAULT"}') || return 1
  echo "template $T_REVERT ($tid)"

  tid=$(demo_template "$T_CHECK" pqc-demo/playbooks/10-baseline-check.yml "$@") || return 1
  survey_on "$tid" '{"question_name":"Expected policy state","question_description":"","variable":"qday_expect",
    "type":"multiplechoice","choices":"before\nafter","required":true,"default":"before"}' || return 1
  echo "template $T_CHECK ($tid): survey before/after"

  for t in "$T_DISCOVER" "$T_REMEDIATE" "$T_REVERT" "$T_CHECK"; do
    label_on "$(aap_id job_templates "$t")" "$L_DEMO" "$org"
  done
  echo "labels: '$L_DEMO' on the four demo templates, '$L_SETUP' on the setup templates"
}

# ---------------------------------------------------------------- configure
cluster_ips() {  # sets api_ip and ing_ip: what the cluster's real API and *.apps names resolve to
  local api_host domain
  need_oc
  # The API's public name, from the cluster itself: in a pod, oc talks to the in-cluster service
  # address instead, which the RHEL hosts can't reach.
  api_host=$(ocq get infrastructure cluster -o jsonpath='{.status.apiServerURL}' | sed -E 's#https?://([^:/]+).*#\1#')
  domain=$(ocq get ingresses.config cluster -o jsonpath='{.spec.domain}')
  api_ip=$(resolve4_public "$api_host")
  ing_ip=$(resolve4_public "qday-probe.$domain")
  [[ -n "$api_ip" && -n "$ing_ip" ]] || die "could not resolve the cluster's API or ingress IP"
}

stage_configure() {
  aap_connect || return 1
  local api_ip ing_ip tid
  cluster_ips
  tid=$(aap_id job_templates "$T_BOOTSTRAP"); [[ -n "$tid" ]] || die "run 'setup.sh aap' first"
  aap_raw PATCH "/job_templates/$tid/" "$(jq -n --arg a "$api_ip" --arg i "$ing_ip" \
    '{extra_vars:({qday_sno_a_api_ip:$a, qday_sno_a_ingress_ip:$i}|tojson)}')" >/dev/null
  echo "bootstrap gets the cluster's API and ingress IPs (kept in the setup template only)"
  aap_launch "$T_BOOTSTRAP" || return 1
  aap_launch "$T_WORKLOAD" || return 1
  aap_launch "$T_BASELINE" || return 1
  echo "VMs configured: hostnames, /etc/hosts, openssl, bank workload; baseline 'before' passes"
}

# ---------------------------------------------------------------- tap
# The mirror arrives at the tap wrapped in VXLAN; 05-tap.yml unwraps it onto qday-mirror and checks
# the tap sees the bank's handshakes. The VNI is the mirror session's, looked up here.
stage_tap() {
  need_aws
  aap_connect || return 1
  local vni tid
  vni=$(aws ec2 describe-traffic-mirror-sessions "${A[@]}" "${F[@]}" --query 'TrafficMirrorSessions[0].VirtualNetworkId' --output text)
  [[ "$vni" =~ ^[0-9]+$ ]] || die "no mirror session found: run 'setup.sh vms'"
  tid=$(aap_id job_templates "$T_TAP"); [[ -n "$tid" ]] || die "no template '$T_TAP': run 'setup.sh aap'"
  aap_raw PATCH "/job_templates/$tid/" "$(jq -n --arg v "$vni" '{extra_vars:({qday_mirror_vni:$v}|tojson)}')" >/dev/null
  echo "mirror session VNI $vni"
  aap_launch "$T_TAP" || return 1
  echo "the tap sees the bank's traffic on qday-mirror"
}

# ---------------------------------------------------------------- bank-app
# The bank's settlement service on OpenShift, behind an edge route with a film-safe hostname and
# its own certificate: the SNI on the wire and the certificate a client sees must never carry the
# cluster's real name. The ingress terminates TLS, so this tests the ingress's key exchange.
stage_bank-app() {
  need_oc
  local api_ip ing_ip host="qbank.apps.sno-a.qday.lab" ns=qbank crt="$QDAY_STATE/qbank-route.crt" key="$QDAY_STATE/qbank-route.key" got body
  command -v openssl >/dev/null || die "openssl not found"
  if [[ ! -s "$crt" ]]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 365 -keyout "$key" -out "$crt" \
      -subj "/O=Q-Day Bank (fictional)/CN=$host" -addext "subjectAltName=DNS:$host" 2>/dev/null || die "certificate failed"
    chmod 600 "$key"
    echo "route certificate made ($crt)"
  fi
  ocq get project "$ns" >/dev/null 2>&1 || ocq new-project "$ns" >/dev/null || die "cannot create project $ns"
  ocq apply -n "$ns" -f "$REPO/pqc-demo/openshift/qbank.yaml" || return 1
  ocq rollout status -n "$ns" deploy/qbank --timeout=300s || return 1
  got=$(ocq get route -n "$ns" qbank -o jsonpath='{.spec.host}' 2>/dev/null)
  if [[ -z "$got" ]]; then
    ocq create route edge qbank -n "$ns" --service=qbank --hostname="$host" --cert="$crt" --key="$key" >/dev/null || return 1
    got=$(ocq get route -n "$ns" qbank -o jsonpath='{.spec.host}')
  fi
  [[ "$got" == "$host" ]] || die "route host is '$got', not $host: delete the route and re-run"
  echo "route: $got"
  cluster_ips
  body=$(curl -sS --max-time 15 --cacert "$crt" --resolve "$host:443:$ing_ip" "https://$host/api/transfer.json") || die "the route doesn't answer"
  grep -q '"status": "accepted"' <<<"$body" || die "unexpected answer from the route: $body"
  echo "the route answers: \"status\": \"accepted\""
}

# ---------------------------------------------------------------- check
# The lab is ready for the demo: every host on its "before" policy, the tap sees the bank's
# classical handshakes, and the cluster's ingress selects hybrid key exchange on its own.
stage_check() {
  aap_connect || return 1
  aap_launch "$T_BASELINE" || return 1
  stage_tap || return 1
  aap_launch "$T_ROUTE" || return 1
  echo "ready: hosts on their 'before' policy; tap sees the bank (classical); ingress selects X25519MLKEM768"
}

# ---------------------------------------------------------------- refresh
# After RHDP's scheduled stop/start the hosts have new public IPs, and this machine may have one
# too (vms allows it on tcp/22). Hostnames, /etc/hosts, the
# bank's timer and the tap's qday-mirror interface survive a reboot, so only AWS and AAP need
# updating; then the checks prove it.
stage_refresh() {
  stage_vms && stage_aap && stage_check
}

# ---------------------------------------------------------------- main
STAGE="${1:-}"
mkdir -p "$OUTDIR"
case "$STAGE" in
  all) for s in "${STAGES[@]}"; do banner "$s"; "stage_$s" || die "stage '$s' failed"; done ;;
  aws-cli|aws-login|vms|aap|configure|tap|bank-app|check|refresh) banner "$STAGE"; "stage_$STAGE" || die "stage '$STAGE' failed" ;;
  *) die "usage: $0 aws-cli|aws-login|vms|aap|configure|tap|bank-app|check|refresh|all" ;;
esac
echo; echo "setup: $STAGE done"
