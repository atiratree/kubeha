#!/usr/bin/env bash
# Tests the failover of master nodes, one master at a time:
#   1. checks that all nodes are Ready and all etcd members are ready (never stops a second master)
#   2. shuts down the master VM (virsh shutdown) and waits until the node is NotReady
#   3. checks the control plane (scripts/tests/check-control-plane.sh) and the pod network (scripts/verify-pod-network.sh)
#   4. starts the VM again and waits until the node and all its pods are Ready and all etcd members are ready
#   5. checks the control plane again
#
# kubectl uses the cluster from the environment (KUBECONFIG or ~/.kube/config).
# The masters are the VMs of the [masters] group in the hosts file, the node of a VM is the node named <VM> or <VM>.<domain>.
# The output of each step is also stored in a log directory, which is printed at the start.
#
# usage: scripts/tests/test-master-failover.sh [<master VM>...]   (default: all VMs of the [masters] group in the hosts file)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$TESTS_DIR")"
REPO_DIR="$(dirname "$SCRIPTS_DIR")"
LIBVIRT_URI="${LIBVIRT_URI:-qemu:///system}"
LOG_DIR=$(mktemp -d -t kubeha-master-failover-XXXXX)

failures=0
log() { echo "[$(date +%H:%M:%S)] $*"; }
fail() { log "FAIL: $*"; failures=$((failures + 1)); }
virsh() { command virsh -c "$LIBVIRT_URI" "$@"; }
node_ready() { kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
# the pod Ready condition is set to False when the node is not Ready (the container status would be stale)
ready_etcd_members() {
  kubectl -n kube-system get pods -l component=etcd \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True
}

# usage: wait_for <timeout seconds> <description> <command...>
wait_for() {
  local timeout="$1" description="$2"
  shift 2
  local start=$SECONDS
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS - start > timeout)); then
      fail "timed out after ${timeout}s waiting for: ${description}"
      return 1
    fi
    sleep 5
  done
  log "${description} after $((SECONDS - start))s"
}

# prints the node of a VM (the node named <VM> or <VM>.<domain>)
# usage: vm_node <VM>
vm_node() {
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | awk -v vm="$1" '$1 == vm || index($1, vm ".") == 1 { print; exit }'
}

# usage: test_master <VM>
test_master() {
  local vm="$1"
  local node etcd_members not_ready since verify_log
  node=$(vm_node "$vm")
  if [[ -z "$node" ]]; then
    fail "no node found for VM ${vm}, skipping it"
    return 1
  fi
  log "=== ${node} (VM ${vm})"

  # pre-checks, losing a second master at the same time would lose the etcd quorum
  not_ready=$(kubectl get nodes --no-headers | awk '$2 != "Ready" { print $1 }')
  etcd_members=$(kubectl -n kube-system get pods -l component=etcd --no-headers 2>/dev/null | wc -l)
  if [[ -n "$not_ready" ]]; then
    fail "not all nodes are Ready ($(echo "$not_ready" | paste -sd ' ')), skipping ${node}"
    return 1
  fi
  if [[ "$(ready_etcd_members)" -ne "$etcd_members" ]]; then
    fail "not all ${etcd_members} etcd members are ready, skipping ${node}"
    return 1
  fi
  if ! virsh domstate "$vm" >/dev/null 2>&1; then
    fail "VM ${vm} not found, skipping ${node}"
    return 1
  fi

  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  log "--- shutting down ${vm}"
  virsh shutdown "$vm" >/dev/null
  if ! wait_for 180 "${vm} shut off" bash -c "[[ \$(command virsh -c '$LIBVIRT_URI' domstate '$vm') == 'shut off' ]]"; then
    log "graceful shutdown did not finish, destroying ${vm}"
    virsh destroy "$vm" >/dev/null
  fi
  wait_for 180 "${node} NotReady" bash -c "[[ \$(kubectl get node '$node' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}') != True ]]"

  log "--- control plane with ${node} down"
  "${TESTS_DIR}/check-control-plane.sh" --since "$since" 2>&1 | tee "${LOG_DIR}/${vm}-down-control-plane.log"
  if [[ "$(kubectl get --raw /readyz 2>&1)" != "ok" ]]; then
    fail "API server is not ready with ${node} down"
  fi

  log "--- pod network with ${node} down"
  verify_log="${LOG_DIR}/${vm}-down-pod-network.log"
  "${SCRIPTS_DIR}/verify-pod-network.sh" >"$verify_log" 2>&1
  # the stopped node itself is expected to be reported as not Ready
  log "pod network: $(grep -c '^PASS' "$verify_log") PASS, $(grep -c '^FAIL' "$verify_log") FAIL (full output: ${verify_log})"
  grep '^FAIL' "$verify_log" | cut -c1-250 | sed 's/^/    /'
  if grep '^FAIL' "$verify_log" | grep -vq "${node} is not Ready"; then
    fail "pod network checks failed with ${node} down (besides the stopped node)"
  fi

  log "--- starting ${vm}"
  virsh start "$vm" >/dev/null
  wait_for 300 "${node} Ready" bash -c "[[ \$(kubectl get node '$node' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}') == True ]]"
  wait_for 300 "all pods on ${node} Ready" \
    kubectl wait --for=condition=Ready pods --all -A --field-selector "spec.nodeName=${node}" --timeout=10s
  wait_for 180 "all ${etcd_members} etcd members ready" bash -c "[[ \$(kubectl -n kube-system get pods -l component=etcd -o jsonpath='{range .items[*]}{.status.conditions[?(@.type==\"Ready\")].status}{\"\\n\"}{end}' | grep -c True) -eq ${etcd_members} ]]"

  log "--- control plane after ${node} is back"
  "${TESTS_DIR}/check-control-plane.sh" 2>&1 | tee "${LOG_DIR}/${vm}-up-control-plane.log"
}

if [[ $# -gt 0 ]]; then
  masters=("$@")
else
  # the VMs of the [masters] group in the hosts file
  mapfile -t masters < <(ansible -i "${REPO_DIR}/hosts" masters --list-hosts 2>/dev/null | awk 'NR > 1 { print $1 }')
fi
if [[ ${#masters[@]} -eq 0 ]]; then
  echo "No masters found in ${REPO_DIR}/hosts" >&2
  exit 1
fi
log "Testing failover of: ${masters[*]} (logs in ${LOG_DIR})"
for master in "${masters[@]}"; do
  test_master "$master"
done

echo
if [[ "$failures" -eq 0 ]]; then
  log "Master failover OK (logs in ${LOG_DIR})"
else
  log "Master failover test failed: ${failures} failure(s) (logs in ${LOG_DIR})"
  exit 1
fi
