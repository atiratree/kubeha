#!/usr/bin/env bash
# Prints the state of the control plane (read-only):
#   - API server readiness and response time through the API server endpoint of the kubeconfig (keepalived VIP + haproxy)
#   - nodes
#   - master node holding the VIP
#   - leader leases of kube-controller-manager and kube-scheduler
#   - etcd member health and the etcd leader
#   - optionally, leader election lines and errors of the current kube-controller-manager leader since a time
#
# kubectl uses the cluster from the environment (KUBECONFIG or ~/.kube/config).
# The master nodes are accessed over ssh with auth/id_rsa to find the VIP holder.
#
# usage: scripts/tests/check-control-plane.sh [--since <RFC3339 time, e.g. 2026-12-11T20:00:00Z>]
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SSH_KEY="${REPO_DIR}/auth/id_rsa"
SINCE=""
if [[ "${1:-}" == "--since" ]]; then
  SINCE="${2:?missing time for --since}"
fi

log() { echo "[$(date +%H:%M:%S)] $*"; }
indent() { sed 's/^/    /'; }

# the VIP is the address of the API server endpoint of the kubeconfig (api-kube.kubeha.knet)
server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
api_host="${server#https://}"
api_host="${api_host%%[:/]*}"
vip=$(getent ahostsv4 "$api_host" | awk 'NR == 1 { print $1 }')

log "--- API server ${server} (VIP ${vip:-unknown})"
start=$(date +%s.%N)
readyz=$(kubectl get --raw /readyz 2>&1)
end=$(date +%s.%N)
log "readyz: ${readyz} ($(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.2fs", e - s }'))"
# print only the failing checks of the verbose output
kubectl get --raw '/readyz?verbose' 2>&1 | grep -vE '^\[\+\]|readyz check passed' | indent

log "--- nodes"
kubectl get nodes 2>&1 | indent

log "--- VIP holder"
while read -r name ip ready; do
  if [[ "$ready" != "True" ]]; then
    echo "${name}: not Ready, skipped" | indent
    continue
  fi
  # -n: do not read stdin, it would consume the node list of the loop
  if ssh -n -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 \
    "root@${ip}" "ip -4 -o addr show" 2>/dev/null | grep -q " ${vip}/"; then
    echo "${name}: holds the VIP ${vip}" | indent
  fi
done < <(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')

log "--- leader leases"
kubectl -n kube-system get lease kube-controller-manager kube-scheduler \
  -o custom-columns='LEASE:.metadata.name,HOLDER:.spec.holderIdentity,RENEWED:.spec.renewTime,TRANSITIONS:.spec.leaseTransitions' 2>&1 | indent

log "--- etcd"
# the pod Ready condition is set to False when the node is not Ready (the container status would be stale)
kubectl -n kube-system get pods -l component=etcd \
  -o custom-columns='POD:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,NODE:.spec.nodeName' 2>&1 | indent
# etcdctl from a Ready etcd pod, reports all members of the cluster (unreachable members are reported as errors)
etcd_pod=$(kubectl -n kube-system get pods -l component=etcd \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
  awk '$2 == "True" { print $1; exit }')
if [[ -n "$etcd_pod" ]]; then
  etcdctl=(kubectl -n kube-system exec "$etcd_pod" -- etcdctl --endpoints=https://127.0.0.1:2379
    --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key)
  "${etcdctl[@]}" endpoint health --cluster --command-timeout=3s 2>&1 | indent
  "${etcdctl[@]}" endpoint status --cluster --command-timeout=3s -w table 2>&1 | grep -v '^{' | indent
else
  echo "no ready etcd pod" | indent
fi

if [[ -n "$SINCE" ]]; then
  holder=$(kubectl -n kube-system get lease kube-controller-manager -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)
  # the holder identity is <hostname>_<uuid>, the static pod is named kube-controller-manager-<node name>
  kcm_pod=$(kubectl -n kube-system get pods -l component=kube-controller-manager -o name 2>/dev/null | grep "${holder%%_*}" | head -1)
  log "--- kube-controller-manager leader ${holder:-unknown}: leader election and errors since ${SINCE} (${kcm_pod:-pod not found})"
  if [[ -n "$kcm_pod" ]]; then
    kubectl -n kube-system logs "$kcm_pod" --since-time="$SINCE" 2>&1 |
      grep -E 'leaderelection|LeaderElection|lease|^E[0-9]{4}' | cut -c1-250 | tail -25 | indent
  fi
fi
