#!/usr/bin/env bash
# Run the Q-Day lab setup inside the cluster: the command of the Field Sourced Content Job
# (rhdp/fsc/templates/job.yaml). The Job has already cloned this repo and cd'd into it.
#
#   1. wait for the AWS keys: the Secret qday-aws in this namespace (keys accessKeyId,
#      secretAccessKey, region). The chart creates it when the catalog passes aws.* values;
#      otherwise the guide's first step has the user create it from the order page.
#   2. restore what earlier runs made (SSH key, AWS resource IDs, inventory, route cert) from the
#      Secret qday-state, so a re-run reuses the same hosts instead of building new ones
#   3. bash rhdp/setup.sh all   (the same stages as on a laptop; playbooks run as AAP jobs)
#   4. save the state back to qday-state, even when a stage failed
#   5. publish the AAP address and the next step on the RHDP order page (userinfo ConfigMap)
#
# Needs: bash, oc (in-cluster, via the Job's ServiceAccount), jq, curl, git, openssl, and unzip or
# python3 for the aws CLI, which setup.sh installs into $HOME/.local.
set -uo pipefail

NS="${POD_NAMESPACE:?POD_NAMESPACE not set (the Job sets it from the downward API)}"
export QDAY_STATE="${QDAY_STATE:-$HOME/qday-state}"
export PROFILE="${PROFILE:-qday-fsc}"
export KC=""   # no kubeconfig file: oc uses the pod's ServiceAccount
WAIT_S="${QDAY_AWS_WAIT_S:-86400}"
STATE_FILES=(qday-rhdp.pem aws-state.env inventory.yml qbank-route.crt qbank-route.key)

log() { printf '%s fsc-run: %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

# ---- 0. tools
missing=()
for t in bash oc jq curl git openssl; do command -v "$t" >/dev/null || missing+=("$t"); done
command -v unzip >/dev/null || command -v python3 >/dev/null || missing+=("unzip-or-python3")
[[ ${#missing[@]} -eq 0 ]] || die "the image lacks: ${missing[*]} (set image in the chart's values)"
oc whoami >/dev/null 2>&1 || die "oc can't reach the cluster with the pod's ServiceAccount"
log "running as $(oc whoami) in namespace $NS, repo $(git rev-parse --abbrev-ref HEAD)@$(git rev-parse --short HEAD)"

mkdir -p "$QDAY_STATE/out" && chmod 700 "$QDAY_STATE"
# A private repo (tests before the public export): AAP needs the same read-only token the Job cloned with.
[[ -n "${GIT_TOKEN:-}" ]] && { printf '%s' "$GIT_TOKEN" > "$QDAY_STATE/github-token"; chmod 600 "$QDAY_STATE/github-token"; }

# ---- 1. AWS keys
secret_key() { oc get secret qday-aws -n "$NS" -o jsonpath="{.data.$1}" 2>/dev/null | base64 -d; }
waited=0
until oc get secret qday-aws -n "$NS" >/dev/null 2>&1; do
  (( waited % 300 == 0 )) && log "waiting for the AWS keys: Secret qday-aws in namespace $NS (the guide's first step creates it)"
  (( waited >= WAIT_S )) && die "no Secret qday-aws after ${WAIT_S}s"
  sleep 15; waited=$((waited + 15))
done
AWS_ACCESS_KEY_ID=$(secret_key accessKeyId)
AWS_SECRET_ACCESS_KEY=$(secret_key secretAccessKey)
AWS_REGION=$(secret_key region)
[[ -n "$AWS_ACCESS_KEY_ID" && -n "$AWS_SECRET_ACCESS_KEY" ]] || die "Secret qday-aws needs the keys accessKeyId and secretAccessKey"
# No region given: the cluster's own region (the hosts go next to it), else us-east-2.
[[ -n "$AWS_REGION" ]] || AWS_REGION=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.aws.region}' 2>/dev/null || true)
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION="${AWS_REGION:-us-east-2}"
log "AWS keys found (region $AWS_REGION)"

# ---- 2. state from earlier runs
if oc get secret qday-state -n "$NS" >/dev/null 2>&1; then
  saved=$(oc get secret qday-state -n "$NS" -o json)
  for f in "${STATE_FILES[@]}"; do
    v=$(jq -r --arg k "$f" '.data[$k] // empty' <<<"$saved")
    [[ -n "$v" ]] && { base64 -d <<<"$v" > "$QDAY_STATE/$f"; chmod 600 "$QDAY_STATE/$f"; }
  done
  log "restored the state of an earlier run (same hosts, same SSH key)"
fi

save_state() {
  local args=() f
  for f in "${STATE_FILES[@]}"; do [[ -s "$QDAY_STATE/$f" ]] && args+=(--from-file="$f=$QDAY_STATE/$f"); done
  [[ ${#args[@]} -gt 0 ]] || return 0
  oc create secret generic qday-state -n "$NS" "${args[@]}" --dry-run=client -o yaml | oc apply -f - >/dev/null \
    && log "state saved to Secret qday-state" || log "WARNING: could not save the state"
}
trap save_state EXIT

# ---- 3. the lab
bash rhdp/setup.sh all
rc=$?
save_state; trap - EXIT

# ---- 4. the order page
aap_name=$(oc get ansibleautomationplatform -n "${AAP_NS:-aap}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
aap_host=$(oc get route -n "${AAP_NS:-aap}" "${aap_name:-aap}" -o jsonpath='{.spec.host}' 2>/dev/null)
if [[ $rc -eq 0 ]]; then status="ready"; else status="setup failed: see the logs of Job qday-setup in namespace $NS"; fi
oc create configmap qday-userinfo -n "$NS" \
  --from-literal=qday_status="$status" \
  --from-literal=qday_aap_url="https://$aap_host" \
  --from-literal=qday_next_step="In AAP, filter Templates by the label 'Q-Day demo': Discover, Remediate, Check, Revert." \
  --dry-run=client -o yaml | oc label --local -f - demo.redhat.com/userinfo= -o yaml | oc apply -f - >/dev/null \
  || log "WARNING: could not write the userinfo ConfigMap"

[[ $rc -eq 0 ]] || die "setup.sh all failed (rc $rc); fix and re-sync the Application, or re-run: the stages are safe to repeat"
log "done: the lab is ready"
