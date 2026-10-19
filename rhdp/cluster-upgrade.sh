#!/usr/bin/env bash
# Take the RHDP order's single-node OpenShift cluster to 4.22, which the demo needs: 4.22 is where
# the ingress negotiates X25519MLKEM768. Runs on your laptop. A fresh order arrives on 4.20, with
# ODF 4.20, which caps the cluster at 4.21. So the path is two hops with an ODF move in between:
#
#   bash rhdp/cluster-upgrade.sh check                     # READ-ONLY: versions, channels, blockers
#   TARGET=4.21.34 bash rhdp/cluster-upgrade.sh upgrade    # CHANGE: hop 1 (~70 min)
#   bash rhdp/cluster-upgrade.sh odf                       # CHANGE: odf-operator channel to stable-4.21
#   TARGET=4.22.15 bash rhdp/cluster-upgrade.sh upgrade    # CHANGE: hop 2
#
# Run 'check' before each change, and let each step settle before the next: watch it with
# cluster-status.sh. 'odf' and 'upgrade' refuse to run unless their preconditions hold.
# 'upgrade' sets the channel to stable-<target minor> (override with CHANNEL) if it isn't already.
# A target that is offered only as "not recommended" needs ALLOW_NOT_RECOMMENDED=1, and is refused
# outright on a multi-arch payload.
# Output: $QDAY_STATE/out/cluster-upgrade-<stage>-<time>.txt
set -uo pipefail
. "$(dirname "$0")/lib.sh"

STAGE="${1:-}"
NS=openshift-storage
ODF_CHANNEL="${ODF_CHANNEL:-stable-4.21}"
TARGET="${TARGET:-4.22.15}"
MINOR="${TARGET%.*}"
CHANNEL="${CHANNEL:-stable-$MINOR}"

[[ "$STAGE" =~ ^(check|odf|upgrade)$ ]] || die "usage: $0 check|odf|upgrade"
need_oc
mkdir -p "$OUTDIR"
exec > >(tee "$OUTDIR/cluster-upgrade-$STAGE-$(date +%Y%m%d-%H%M%S).txt") 2>&1

sec() { printf '\n===== %s =====\n' "$*"; }
odf_sub()      { ocq get sub -n "$NS" -o jsonpath='{range .items[?(@.spec.name=="odf-operator")]}{.metadata.name}{end}'; }
# CSVs whose olm.maxOpenShiftVersion is below the target minor (e.g. 4.21 < 4.22). Prints "name max".
max_ocp_csvs() {
  # awk, not sed: macOS sed reads [^\t] as "not backslash or t" and misses names containing a t
  ocq get csv -A -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.annotations.olm\.properties}{"\n"}{end}' \
    | awk -F'\t' -v want="$MINOR" '
        match($2, /"olm\.maxOpenShiftVersion", *"value": *"[0-9.]+"/) {
          v = substr($2, RSTART, RLENGTH); sub(/.*"value": *"/, "", v); sub(/"$/, "", v)
          split(v, m, "."); split(want, w, ".")
          if (m[1]+0 < w[1]+0 || (m[1]+0 == w[1]+0 && m[2]+0 < w[2]+0)) print $1, v
        }' \
    | sort -u
}
payload_arch() { ocq get clusterversion version -o jsonpath='{.status.desired.architecture}'; }
upgradeable()  { ocq get clusterversion version -o jsonpath='{range .status.conditions[?(@.type=="Upgradeable")]}{.status}{" "}{.reason}{end}'; }
channel()      { ocq get clusterversion version -o jsonpath='{.spec.channel}'; }
csvs_bad()     { ocq get csv -n "$NS" --no-headers -o custom-columns=N:.metadata.name,P:.status.phase | awk '$2!="Succeeded"'; }

sec "date"; date -u
sec "cluster"; echo "version $(ocq get clusterversion version -o jsonpath='{.status.desired.version}')  channel=$(channel)  target=$TARGET"
echo "payload architecture: '$(payload_arch)'   (empty or amd64 = single-arch; 'Multi' = stop)"
echo "Upgradeable: $(upgradeable)"

if [[ "$STAGE" == check ]]; then
  sec "updates offered on the current channel"; ocq adm upgrade 2>&1 | head -20
  sec "ODF subscriptions (name, package, channel, source, approval, installed CSV)"
  ocq get sub -n "$NS" -o custom-columns=NAME:.metadata.name,PKG:.spec.name,CHANNEL:.spec.channel,SOURCE:.spec.source,APPROVAL:.spec.installPlanApproval,CSV:.status.installedCSV
  sec "channels the catalog offers for odf-operator"
  ocq get packagemanifest odf-operator -n openshift-marketplace -o jsonpath='{range .status.channels[*]}{.name}{"\t"}{.currentCSV}{"\n"}{end}' 2>&1
  sec "pending install plans"
  ocq get installplan -n "$NS" -o custom-columns=NAME:.metadata.name,CSV:.spec.clusterServiceVersionNames,APPROVED:.spec.approved,PHASE:.status.phase
  sec "CSVs capping the OCP version below $MINOR"; max_ocp_csvs; echo "(end)"
  sec "ODF CSVs not Succeeded"; csvs_bad; echo "(end)"
  sec "Upgradeable message"
  ocq get clusterversion version -o jsonpath='{range .status.conditions[?(@.type=="Upgradeable")]}{.message}{end}{"\n"}'
  sec "PVCs (what an ODF hiccup would touch)"
  ocq get pvc -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
  sec "done"; exit 0
fi

if [[ "$STAGE" == odf ]]; then
  SUB="$(odf_sub)"; [[ -n "$SUB" ]] || die "no odf-operator subscription in $NS"
  ocq get packagemanifest odf-operator -n openshift-marketplace -o jsonpath='{.status.channels[*].name}' | tr ' ' '\n' | grep -qx "$ODF_CHANNEL" \
    || die "the catalog does not offer $ODF_CHANNEL for odf-operator"
  [[ -z "$(csvs_bad)" ]] || die "an ODF CSV is not Succeeded: fix that before moving the channel"
  sec "patching subscription $SUB to channel $ODF_CHANNEL"
  ocq patch sub "$SUB" -n "$NS" --type merge -p "{\"spec\":{\"channel\":\"$ODF_CHANNEL\"}}"
  echo "Done. OLM now moves odf-operator and its dependencies. Watch with:"
  echo "  oc ${KC:+--kubeconfig=$KC }get csv -n $NS -w"
  echo "If approval is Manual, an install plan waits for approval: run 'check'."
  exit 0
fi

# upgrade
ARCH="$(payload_arch)"
[[ -z "$ARCH" || "$ARCH" == amd64 ]] || die "payload architecture is '$ARCH': not upgrading a multi-arch payload"
CAPS="$(max_ocp_csvs)"; [[ -z "$CAPS" ]] || die "operators still cap the cluster below $MINOR: $CAPS (run 'odf' first?)"
[[ -z "$(csvs_bad)" ]] || die "an ODF CSV is not Succeeded"
U="$(upgradeable)"; [[ "$U" != False* ]] || die "the cluster reports Upgradeable=$U: run 'check'"
if [[ "$(channel)" != "$CHANNEL" ]]; then
  sec "setting the update channel to $CHANNEL"
  ocq adm upgrade channel "$CHANNEL"
  sleep 20   # let the cluster version operator fetch the new graph
fi
if ocq adm upgrade 2>&1 | grep -qw -- "$TARGET"; then
  sec "upgrading to $TARGET (recommended)"
  ocq adm upgrade --to="$TARGET"
elif ocq adm upgrade --include-not-recommended 2>&1 | grep -qw -- "$TARGET"; then
  [[ "${ALLOW_NOT_RECOMMENDED:-0}" == 1 ]] || {
    ocq adm upgrade --include-not-recommended 2>&1 | grep -A6 -w -- "$TARGET"
    die "$TARGET is offered only as not recommended (reason above). Re-run with ALLOW_NOT_RECOMMENDED=1 to accept it."
  }
  sec "upgrading to $TARGET (not recommended, accepted; payload is single-arch '${ARCH:-amd64}')"
  ocq adm upgrade --to="$TARGET" --allow-not-recommended
else
  die "$TARGET is not offered on channel $CHANNEL"
fi
echo "Started. Watch it with: bash rhdp/cluster-status.sh"
