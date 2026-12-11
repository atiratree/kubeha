#!/usr/bin/env bash
# Tests the failover of the DNS servers (BIND), one DNS server at a time:
#   1. checks that all DNS servers answer (never stops a second DNS server)
#   2. shuts down the DNS server VM (virsh shutdown)
#   3. checks with the DNS server down:
#      - the other DNS servers answer the API server endpoint and an external name (recursion to the internet)
#      - every Ready node resolves the API server endpoint and the external name with its resolver (the time of the lookup
#        is printed, the resolver tries the DNS servers in the order of /etc/resolv.conf and waits for a timeout)
#      - a test pod resolves the cluster DNS (kubernetes.default), the external name and a random nonexistent kubeha.knet name,
#        which are forwarded by CoreDNS to the DNS servers (a random name is not answered from the CoreDNS cache)
#      - the API server is ready
#   4. starts the VM again, waits until the DNS server answers and checks again
#
# kubectl uses the cluster from the environment (KUBECONFIG or ~/.kube/config).
# The DNS servers are the VMs of the [dns] group in the hosts file.
#
# usage: scripts/tests/test-dns-failover.sh [<DNS server VM>...]   (default: all VMs of the [dns] group in the hosts file)
# environment variables:
#   IMAGE          test pod image providing nslookup (default: docker.io/library/busybox:latest)
#   EXTERNAL_NAME  external name resolved through the DNS servers (default: www.rfc-editor.org)
set -uo pipefail

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

IMAGE="${IMAGE:-docker.io/library/busybox:latest}"
EXTERNAL_NAME="${EXTERNAL_NAME:-www.rfc-editor.org}"
DOMAIN=kubeha.knet
LOG_DIR=$(mktemp -d -t kubeha-dns-failover-XXXXX)
NAMESPACE=""
declare -A dns_ip

cleanup() {
  if [[ -n "$NAMESPACE" ]]; then
    kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    NAMESPACE=""
  fi
}

# the name resolved by the nodes, the API server endpoint of the kubeconfig (api-kube.kubeha.knet)
api_host() {
  local server
  server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  server="${server#https://}"
  echo "${server%%[:/]*}"
}

# usage: dns_answers <DNS server IP> <name>
dns_answers() {
  [[ -n "$(dig +short +time=2 +tries=1 "@$1" "$2" A)" ]]
}

# checks that every DNS server except the given one answers the API server endpoint and the external name directly
# usage: check_dns_servers [<DNS server VM to skip>]
check_dns_servers() {
  local dns name
  for dns in "${dns_servers[@]}"; do
    [[ "$dns" == "${1:-}" ]] && continue
    for name in "$API_HOST" "$EXTERNAL_NAME"; do
      if dns_answers "${dns_ip[$dns]}" "$name"; then
        log "PASS: ${dns} (${dns_ip[$dns]}) answers ${name}"
      else
        fail "${dns} (${dns_ip[$dns]}) does not answer ${name}"
      fi
    done
  done
}

# checks that every Ready node resolves the API server endpoint and the external name with its resolver
# and prints the time of each lookup
# usage: check_node_resolvers
check_node_resolvers() {
  local node ip ready output rc status name address ms
  # getent ahosts uses the resolver of the node (/etc/resolv.conf) like most programs (IPv4 and IPv6 lookups),
  # it prints: ok|fail <name> <first address> <milliseconds>
  local script="for name in ${API_HOST} ${EXTERNAL_NAME}; do start=\$(date +%s%N);
    if address=\$(getent ahosts \$name | awk 'NR == 1 { print \$1 }') && [ -n \"\$address\" ]; then status=ok; else status=fail; address=-; fi;
    echo \$status \$name \$address \$(( (\$(date +%s%N) - start) / 1000000 )); done"
  while read -r node ip ready; do
    if [[ "$ready" != "True" ]]; then
      fail "${node} is not Ready, skipped"
      continue
    fi
    output=$(host_ssh "$ip" "$script" 2>&1)
    rc=$?
    # ssh exits with 255 when it cannot connect, the script on the node always exits with 0
    if [[ "$rc" -ne 0 ]]; then
      fail "${node}: cannot connect over ssh: $(echo "$output" | tail -1)"
      continue
    fi
    while read -r status name address ms; do
      if [[ "$status" == "ok" ]]; then
        log "PASS: ${node} resolves ${name} -> ${address} in ${ms}ms"
      else
        fail "${node} cannot resolve ${name} (after ${ms}ms)"
      fi
    done <<<"$output"
  done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')
}

# checks the DNS resolution in the test pod: the cluster DNS and a name forwarded by CoreDNS to the DNS servers
# usage: check_pod_dns
check_pod_dns() {
  local output random_name="nonexistent-${RANDOM}${RANDOM}.${DOMAIN}"
  if output=$(kubectl -n "$NAMESPACE" exec dns-test -- nslookup -timeout=5 kubernetes.default.svc.cluster.local 2>&1); then
    log "PASS: test pod resolves kubernetes.default.svc.cluster.local (CoreDNS)"
  else
    fail "test pod cannot resolve kubernetes.default.svc.cluster.local: $(echo "$output" | tail -1)"
  fi
  if output=$(kubectl -n "$NAMESPACE" exec dns-test -- nslookup -timeout=5 "$EXTERNAL_NAME" 2>&1); then
    log "PASS: test pod resolves ${EXTERNAL_NAME} -> $(echo "$output" | awk '/^Address: / { print $2; exit }') (forwarded by CoreDNS)"
  else
    fail "test pod cannot resolve ${EXTERNAL_NAME}: $(echo "$output" | grep -v '^$' | tail -1)"
  fi
  # NXDOMAIN is an answer of the authoritative DNS servers, an unreachable upstream results in SERVFAIL or a timeout
  output=$(kubectl -n "$NAMESPACE" exec dns-test -- nslookup -timeout=5 "$random_name" 2>&1) || true
  if echo "$output" | grep -q NXDOMAIN; then
    log "PASS: test pod gets NXDOMAIN for ${random_name} from the DNS servers (forwarded by CoreDNS)"
  else
    fail "test pod gets no answer for ${random_name} from the DNS servers: $(echo "$output" | grep -v '^$' | tail -1)"
  fi
}

check_api_server() {
  if [[ "$(kubectl get --raw /readyz 2>&1)" == "ok" ]]; then
    log "PASS: API server ${API_HOST} is ready"
  else
    fail "API server ${API_HOST} is not ready"
  fi
}

# usage: check_all [<DNS server VM which is down>]
check_all() {
  check_dns_servers "${1:-}"
  check_node_resolvers
  check_pod_dns
  check_api_server
}

# usage: test_dns_server <DNS server VM>
test_dns_server() {
  local dns="$1" dns_server
  log "=== ${dns} (${dns_ip[$dns]})"

  # pre-checks, losing all DNS servers would break the name resolution
  for dns_server in "${dns_servers[@]}"; do
    if ! dns_answers "${dns_ip[$dns_server]}" "$API_HOST"; then
      fail "${dns_server} does not answer, skipping ${dns}"
      return 1
    fi
  done
  if ! virsh domstate "$dns" >/dev/null 2>&1; then
    fail "VM ${dns} not found, skipping it"
    return 1
  fi

  log "--- shutting down ${dns}"
  virsh shutdown "$dns" >/dev/null
  if ! wait_for 180 "${dns} shut off" bash -c "[[ \$(command virsh -c '$LIBVIRT_URI' domstate '$dns') == 'shut off' ]]"; then
    log "graceful shutdown did not finish, destroying ${dns}"
    virsh destroy "$dns" >/dev/null
  fi

  log "--- DNS with ${dns} down"
  # process substitution instead of a pipe, so that check_all runs in this shell and its failures are counted
  check_all "$dns" > >(tee "${LOG_DIR}/${dns}-down.log") 2>&1

  log "--- starting ${dns}"
  virsh start "$dns" >/dev/null
  wait_for 300 "${dns} answers" dns_answers "${dns_ip[$dns]}" "$API_HOST"

  log "--- DNS after ${dns} is back"
  check_all > >(tee "${LOG_DIR}/${dns}-up.log") 2>&1
}

mapfile -t dns_servers < <(inventory_hosts dns)
if [[ ${#dns_servers[@]} -lt 2 ]]; then
  echo "At least 2 DNS servers are needed in ${REPO_DIR}/hosts for the failover test" >&2
  exit 1
fi
for dns in "${dns_servers[@]}"; do
  dns_ip[$dns]=$(inventory_host_ip "$dns")
done
if [[ $# -gt 0 ]]; then
  targets=("$@")
else
  targets=("${dns_servers[@]}")
fi
API_HOST=$(api_host)

trap cleanup EXIT
trap 'exit 130' INT TERM
NAMESPACE=$(kubectl create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  generateName: kubeha-dns-failover-test-
EOF
)
kubectl -n "$NAMESPACE" run dns-test --image="$IMAGE" --restart=Never -- sleep infinity >/dev/null
kubectl -n "$NAMESPACE" wait --for=condition=Ready pod dns-test --timeout=180s >/dev/null || {
  echo "Test pod did not become ready" >&2
  exit 1
}

log "Testing failover of: ${targets[*]} (namespace ${NAMESPACE}, logs in ${LOG_DIR})"
for dns in "${targets[@]}"; do
  if [[ -z "${dns_ip[$dns]:-}" ]]; then
    fail "${dns} is not in the [dns] group of the hosts file, skipping it"
    continue
  fi
  test_dns_server "$dns"
done
finish "DNS failover" "$LOG_DIR"
