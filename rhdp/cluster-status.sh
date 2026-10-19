#!/usr/bin/env bash
# Snapshot of the RHDP cluster during (or after) an upgrade: what's progressing, what's stuck.
# READ-ONLY (get, describe, top). Runs on your laptop.
#
#   bash rhdp/cluster-status.sh
#
# On single-node OpenShift the API drops during the node reboot; if it doesn't answer, retry in
# 10 minutes. Output: $QDAY_STATE/out/cluster-status-<time>.txt
set -uo pipefail
. "$(dirname "$0")/lib.sh"

OUT="$OUTDIR/cluster-status-$(date +%Y%m%d-%H%M%S).txt"
command -v oc >/dev/null || die "oc not found"
ocq whoami >/dev/null 2>&1 || die "API not answering, or login expired. During a node reboot that's normal: retry in 10 min"
mkdir -p "$OUTDIR"
exec > >(tee "$OUT") 2>&1

sec() { printf '\n===== %s =====\n' "$*"; }

sec "date"; date -u
sec "adm upgrade"; ocq adm upgrade 2>&1 | head -8
sec "clusterversion conditions"
ocq get clusterversion version -o jsonpath='{range .status.conditions[*]}{.type}{"\t"}{.status}{"\t"}{.lastTransitionTime}{"\t"}{.message}{"\n"}{end}'
sec "update history (started / completed)"
ocq get clusterversion version -o jsonpath='{range .status.history[*]}{.version}{"\t"}{.state}{"\t"}{.startedTime}{"\t"}{.completionTime}{"\n"}{end}'
sec "clusteroperators: not Available, Progressing, or Degraded"
ocq get co | awk 'NR==1 || $3!="True" || $4!="False" || $5!="False"'
sec "etcd and kube-apiserver operator conditions"
for c in etcd kube-apiserver; do
  echo "-- $c"
  ocq get co "$c" -o jsonpath='{range .status.conditions[*]}{.type}{"\t"}{.status}{"\t"}{.lastTransitionTime}{"\t"}{.message}{"\n"}{end}'
done
sec "node and machine config pool"
ocq get nodes -o wide; ocq get mcp
sec "node load"; ocq adm top node 2>&1
sec "pods not Running/Completed in etcd, kube-apiserver and their operators"
for ns in openshift-etcd openshift-etcd-operator openshift-kube-apiserver openshift-kube-apiserver-operator; do
  ocq get pods -n "$ns" --no-headers 2>/dev/null | awk -v ns="$ns" '$3!="Running" && $3!="Completed" {print ns"\t"$0}'
done; echo "(end)"
sec "installer / revision pods (latest 6 per namespace)"
for ns in openshift-etcd openshift-kube-apiserver; do
  echo "-- $ns"; ocq get pods -n "$ns" --sort-by=.metadata.creationTimestamp --no-headers 2>/dev/null | grep -E 'installer|revision-pruner' | tail -6
done
sec "pending CSRs (a pending CSR can stall SNO)"
ocq get csr --no-headers 2>/dev/null | grep -i pending || echo "none pending"
sec "recent warning events (last 25)"
ocq get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -25
sec "done"; echo "Output saved to $OUT"
