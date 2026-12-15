#!/usr/bin/env bash
# Verifies the pod network of the cluster:
#   1. a test pod runs on every Ready node (control-plane nodes included), nodes that are not Ready are reported as failures
#   2. every pod IP is from the pod CIDR of its node and pod IPs are unique
#   3. the CNI configuration on every node (inspected by a privileged host network pod):
#      - /etc/cni/net.d contains only the configs of the pod network plugin (no cri-o default configs)
#      - CRI-O selects the CNI network (cni_default_network)
#      - there is a route to the pod CIDR of every other node:
#        Flannel: a gateway must be the IP of that node, Cilium (tunnel mode): through cilium_host
#      - Flannel: the cni0 bridge has the gateway address of the node pod CIDR (checked after the test pods are running)
#      - Cilium: the cilium_vxlan device exists, cilium_host has an address of the node pod CIDR, the agent of the node
#        reports the kube-proxy replacement as active, there are no kube-proxy rules and no kube-proxy DaemonSet
#   4. every pod can reach every other pod (pod-to-pod across nodes)
#   5. every pod can resolve the cluster DNS (kubernetes.default)
#   6. every pod can reach the test pods through a ClusterIP service by its DNS name
#   7. there is a Ready CoreDNS pod and the CoreDNS replicas run on different nodes
#
# The pod network plugin (flannel or cilium) is detected from its DaemonSet.
# The test resources are created in a randomly named namespace (kubeha-pod-network-test-*), which is always deleted at the end.
# kubectl uses the cluster from the environment (KUBECONFIG or ~/.kube/config).
#
# usage: scripts/verify-pod-network.sh
# environment variables:
#   IMAGE    test image providing httpd, wget and nslookup (default: docker.io/library/busybox:latest)
#   TIMEOUT  timeout in seconds for the test pods to become ready (default: 180)
set -euo pipefail

IMAGE="${IMAGE:-docker.io/library/busybox:latest}"
WAIT_TIMEOUT="${TIMEOUT:-180}"
CONNECT_TIMEOUT=5
LABEL="app=kubeha-pod-network-test"
NAMESPACE=""
PORT=8080

failures=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }

cleanup() {
  if [[ -n "$NAMESPACE" ]]; then
    echo "Deleting namespace ${NAMESPACE}"
    kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null || true
    NAMESPACE=""
  fi
}

# usage: ip_in_cidr 10.244.1.5 10.244.1.0/24
ip_in_cidr() {
  python3 -c 'import ipaddress, sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2"
}

# prints the gateway address (first address with prefix) of a CIDR, e.g. 10.244.1.0/24 -> 10.244.1.1/24
cidr_gateway() {
  python3 -c 'import ipaddress, sys; n = ipaddress.ip_network(sys.argv[1]); print(f"{n[1]}/{n.prefixlen}")' "$1"
}

# prints the lines of a "### <name>" section of the node inspection output
section() {
  awk -v start="### $1" '$0 == start { found = 1; next } /^### / { found = 0 } found' <<<"$2"
}

# creates a test pod on a node, it serves the node name over HTTP
# nodeName bypasses the scheduler, the toleration allows running on not-ready or tainted nodes
# usage: create_test_pod <pod> <node>
create_test_pod() {
  local pod="$1" node="$2"
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  labels:
    app: kubeha-pod-network-test
spec:
  nodeName: ${node}
  tolerations:
  - operator: Exists
  terminationGracePeriodSeconds: 1
  containers:
  - name: httpd
    image: ${IMAGE}
    command: ["sh", "-c", "echo ${node} > /tmp/index.html && httpd -f -p ${PORT} -h /tmp"]
    ports:
    - containerPort: ${PORT}
EOF
}

# creates the ClusterIP service "test" in front of all test pods
# usage: create_test_service
create_test_service() {
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: test
spec:
  selector:
    app: kubeha-pod-network-test
  ports:
  - port: ${PORT}
EOF
}

# reads the node and IP of each test pod from the pod itself into pod_node and pod_ips and checks
# that every pod IP is from the pod CIDR of its node and that the pod IPs are unique
# usage: check_pod_ips
check_pod_ips() {
  local pod node ip pod_cidr
  local -A seen_ips=()
  for pod in "${pods[@]}"; do
    # nodeName first, it is always set (podIP could be empty)
    # read returns non-zero at the end of input without a newline (jsonpath output), but sets the variables
    read -r node ip < <(kubectl -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.spec.nodeName} {.status.podIP}') || true
    pod_cidr="${node_cidr[$node]:-}"
    pod_ips[$pod]="$ip"
    pod_node[$pod]="$node"
    if [[ -z "$ip" ]]; then
      fail "${pod} on ${node} has no IP"
      continue
    fi
    if [[ -z "$pod_cidr" ]]; then
      fail "${pod} (${ip}) on ${node}: node has no podCIDR (is --pod-network-cidr set?)"
    elif ip_in_cidr "$ip" "$pod_cidr"; then
      pass "${pod} (${ip}) on ${node} is in the node pod CIDR ${pod_cidr}"
    else
      fail "${pod} (${ip}) on ${node} is not in the node pod CIDR ${pod_cidr}"
    fi
    if [[ -n "${seen_ips[$ip]:-}" ]]; then
      fail "${pod} (${ip}) has the same IP as ${seen_ips[$ip]}"
    fi
    seen_ips[$ip]="$pod"
  done
}

# checks that there is a Ready CoreDNS pod and that the CoreDNS replicas run on different nodes,
# otherwise losing a single node breaks the cluster DNS
# usage: check_coredns
check_coredns() {
  local pods duplicates
  # pods being deleted (deletionTimestamp is set, e.g. during a restart) are ignored
  pods=$(kubectl -n kube-system get pods -l k8s-app=kube-dns \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' |
    awk 'NF == 3')
  echo "$pods" | sed 's/^/   /'
  if ! awk '$3 == "True"' <<<"$pods" | grep -q .; then
    fail "no Ready CoreDNS pod"
  fi
  duplicates=$(awk '{ print $2 }' <<<"$pods" | sort | uniq -d)
  if [[ -n "$duplicates" && ${#nodes[@]} -gt 1 ]]; then
    fail "CoreDNS replicas share a node: $(paste -sd ' ' <<<"$duplicates")"
  else
    pass "CoreDNS replicas run on different nodes"
  fi
}

# runs shell commands on a node in a privileged host network pod with the node filesystem in /host
# (like kubectl debug node/...) and stores their output in inspect_output
# not meant to be called in a subshell, so that failures are counted
# usage: inspect_node <node> <name> <commands>
inspect_node() {
  local node="$1" name="$2" commands="$3"
  local pod
  pod="inspect-${name}-$(echo "$node" | cut -d. -f1)"
  inspect_output=""
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  labels:
    app: kubeha-pod-network-inspect
spec:
  nodeName: ${node}
  hostNetwork: true
  restartPolicy: Never
  tolerations:
  - operator: Exists
  terminationGracePeriodSeconds: 1
  containers:
  - name: inspect
    image: ${IMAGE}
    securityContext:
      privileged: true
    command: ["chroot", "/host", "sh", "-c"]
    args:
    - |
$(sed 's/^/      /' <<<"$commands")
    volumeMounts:
    - name: host
      mountPath: /host
      readOnly: true
  volumes:
  - name: host
    hostPath:
      path: /
EOF
  if ! kubectl -n "$NAMESPACE" wait --for=jsonpath='{.status.phase}'=Succeeded pod "$pod" --timeout="${WAIT_TIMEOUT}s" >/dev/null; then
    kubectl -n "$NAMESPACE" get pod "$pod" -o wide
    fail "${node}: node inspection pod ${pod} did not complete in ${WAIT_TIMEOUT}s"
    return 1
  fi
  inspect_output=$(kubectl -n "$NAMESPACE" logs "$pod" 2>&1) || true
}

# inspects the CNI configuration of a node that does not depend on running pods, prints it and checks it
# usage: check_node_cni <node>
check_node_cni() {
  local node="$1"
  local configs crio_cni routes flannel links kube_proxy_rules other route via
  inspect_node "$node" cni "$(cat <<'EOF'
echo '### cni-configs'; ls -1 /etc/cni/net.d
echo '### crio-cni'; grep -h cni_default_network /etc/crio/crio.conf.d/*.conf 2>/dev/null || true
echo '### routes'; ip -4 route show
echo '### flannel'; cat /run/flannel/subnet.env 2>/dev/null || true
echo '### links'; ip -br link show | awk '{ print $1 }' | cut -d@ -f1
echo '### kube-proxy-rules'; { iptables-save 2>/dev/null; ip6tables-save 2>/dev/null; } | grep -c '^:KUBE-SVC' || true
nft list tables 2>/dev/null | grep -w kube-proxy || true
EOF
)" || return 0
  configs=$(section cni-configs "$inspect_output")
  crio_cni=$(section crio-cni "$inspect_output")
  routes=$(section routes "$inspect_output")
  flannel=$(section flannel "$inspect_output")
  links=$(section links "$inspect_output")
  kube_proxy_rules=$(section kube-proxy-rules "$inspect_output")

  echo "-- ${node} (IP ${node_ip[$node]}, pod CIDR ${node_cidr[$node]:-none})"
  echo "   CNI configs: $(echo "$configs" | paste -sd ' ')"
  echo "   CRI-O: ${crio_cni:-cni_default_network not set}"
  if [[ -n "$flannel" ]]; then
    echo "   flannel: $(echo "$flannel" | paste -sd ' ')"
  fi
  echo "   routes:"
  echo "$routes" | sed 's/^/     /'

  # only the configs of the pod network plugin
  if [[ -z "$configs" ]]; then
    fail "${node}: no CNI configs in /etc/cni/net.d"
  elif echo "$configs" | grep -qE 'crio|loopback'; then
    fail "${node}: /etc/cni/net.d contains cri-o default configs: $(echo "$configs" | grep -E 'crio|loopback' | paste -sd ' ')"
  else
    pass "${node}: /etc/cni/net.d contains only $(echo "$configs" | paste -sd ' ')"
  fi

  # CRI-O CNI network selection
  if [[ -n "$crio_cni" ]]; then
    pass "${node}: CRI-O selects the CNI network (${crio_cni})"
  else
    fail "${node}: CRI-O cni_default_network is not set in /etc/crio/crio.conf.d"
  fi

  # routes to the pod CIDRs of the other nodes
  # Flannel: a gateway (via) must be the IP of that node (e.g. not the keepalived VIP, which can move to another master node)
  # Cilium in tunnel mode: through cilium_host, the agent encapsulates the traffic to the node IP of the destination
  for other in "${nodes[@]}"; do
    [[ "$other" == "$node" || -z "${node_cidr[$other]}" ]] && continue
    route=$(awk -v cidr="${node_cidr[$other]}" '$1 == cidr { print; exit }' <<<"$routes")
    via=$(awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }' <<<"$route")
    if [[ -z "$route" ]]; then
      fail "${node}: no route to ${node_cidr[$other]} (${other})"
    elif [[ "$CNI_PLUGIN" == "flannel" && -n "$via" && "$via" != "${node_ip[$other]}" ]]; then
      fail "${node}: route to ${node_cidr[$other]} (${other}) goes via ${via}, expected the node IP ${node_ip[$other]}: ${route}"
    elif [[ "$CNI_PLUGIN" == "cilium" && "$route" != *"dev cilium_host"* ]]; then
      fail "${node}: route to ${node_cidr[$other]} (${other}) does not use cilium_host: ${route}"
    else
      pass "${node}: route to ${node_cidr[$other]} (${other}): ${route}"
    fi
  done

  if [[ "$CNI_PLUGIN" == "cilium" ]]; then
    if grep -qx cilium_vxlan <<<"$links"; then
      pass "${node}: tunnel device cilium_vxlan exists"
    else
      fail "${node}: tunnel device cilium_vxlan does not exist"
    fi
    if [[ "$(head -1 <<<"$kube_proxy_rules")" == "0" && -z "$(tail -n +2 <<<"$kube_proxy_rules")" ]]; then
      pass "${node}: no kube-proxy rules (iptables KUBE-SVC chains, nftables kube-proxy table)"
    else
      fail "${node}: kube-proxy rules exist: $(paste -sd ' ' <<<"$kube_proxy_rules")"
    fi
    check_cilium_agent "$node"
  fi
}

# checks that the Cilium agent of a node reports the kube-proxy replacement as active
# usage: check_cilium_agent <node>
check_cilium_agent() {
  local node="$1"
  local agent status
  agent=$(kubectl -n kube-system get pods -l k8s-app=cilium --field-selector "spec.nodeName=${node}" -o name | head -1)
  if [[ -z "$agent" ]]; then
    fail "${node}: no Cilium agent pod"
    return 0
  fi
  status=$(kubectl -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg status 2>&1 | grep '^KubeProxyReplacement:') || true
  echo "   ${status:-KubeProxyReplacement: unknown}"
  if [[ "$status" == "KubeProxyReplacement:"*"True"* ]]; then
    pass "${node}: Cilium agent ${agent#pod/} reports the kube-proxy replacement as active"
  else
    fail "${node}: Cilium agent ${agent#pod/} does not report the kube-proxy replacement as active: ${status:-no status}"
  fi
}

# inspects the device of the pod network on a node, it needs running pods (Flannel creates cni0 with the first pod)
# Flannel: the cni0 bridge has the gateway address of the node pod CIDR
# Cilium: cilium_host has an address of the node pod CIDR (the router address of the node)
# usage: check_node_pod_device <node>
check_node_pod_device() {
  local node="$1"
  if [[ "$CNI_PLUGIN" == "cilium" ]]; then
    check_node_cilium_host "$node"
  else
    check_node_bridge "$node"
  fi
}

# usage: check_node_cilium_host <node>
check_node_cilium_host() {
  local node="$1"
  local cidr="${node_cidr[$node]}"
  local address
  inspect_node "$node" device "ip -4 -br addr show dev cilium_host 2>/dev/null || true" || return 0
  address=$(awk '{ print $3 }' <<<"$inspect_output")
  echo "-- ${node}: cilium_host ${address:-none}"
  if [[ -z "$address" ]]; then
    fail "${node}: cilium_host has no IPv4 address"
  elif [[ -n "$cidr" ]] && ip_in_cidr "${address%/*}" "$cidr"; then
    pass "${node}: cilium_host has ${address} from the node pod CIDR ${cidr}"
  else
    fail "${node}: cilium_host has ${address}, expected an address of the node pod CIDR ${cidr:-none}"
  fi
}

# usage: check_node_bridge <node>
check_node_bridge() {
  local node="$1"
  local cidr="${node_cidr[$node]}"
  local cni0_address bridge_ports gateway
  inspect_node "$node" bridge "$(cat <<'EOF'
echo '### cni0'; ip -4 -br addr show dev cni0 2>/dev/null || true
echo '### bridge-ports'; bridge link show master cni0 2>/dev/null || true
EOF
)" || return 0
  cni0_address=$(section cni0 "$inspect_output" | awk '{print $3}')
  bridge_ports=$(section bridge-ports "$inspect_output" | grep -c . || true)

  echo "-- ${node}: cni0 ${cni0_address:-none} (${bridge_ports} pod interfaces)"
  if [[ -n "$cidr" ]]; then
    gateway=$(cidr_gateway "$cidr")
    if [[ "$cni0_address" == "$gateway" ]]; then
      pass "${node}: cni0 has the gateway address ${gateway}"
    else
      fail "${node}: cni0 has '${cni0_address}', expected the gateway address ${gateway}"
    fi
  fi
}

# node name, internal IP, Ready condition and pod CIDR (the pod CIDR can be empty, so it is last)
# only Ready nodes are tested, the others are reported as failures
nodes=()
not_ready_nodes=()
declare -A node_ip node_cidr
while read -r name ip ready cidr; do
  node_ip[$name]="$ip"
  node_cidr[$name]="${cidr:-}"
  if [[ "$ready" == "True" ]]; then
    nodes+=("$name")
  else
    not_ready_nodes+=("$name")
  fi
done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.spec.podCIDR}{"\n"}{end}')
for node in "${not_ready_nodes[@]}"; do
  fail "${node} is not Ready, its checks are skipped"
done

# the pod network plugin, detected from its DaemonSet
if kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
  CNI_PLUGIN=cilium
elif kubectl -n kube-flannel get daemonset kube-flannel-ds >/dev/null 2>&1; then
  CNI_PLUGIN=flannel
else
  echo "No pod network plugin found (DaemonSet kube-system/cilium or kube-flannel/kube-flannel-ds)" >&2
  exit 1
fi
echo "Pod network plugin: ${CNI_PLUGIN}"
if [[ ${#nodes[@]} -eq 0 ]]; then
  echo "No Ready nodes found" >&2
  exit 1
fi

trap cleanup EXIT
trap 'exit 130' INT TERM
# the namespace name is generated by the API server
NAMESPACE=$(kubectl create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  generateName: kubeha-pod-network-test-
EOF
)
echo "Using namespace ${NAMESPACE}, image ${IMAGE}"

echo
echo "== CoreDNS"
check_coredns

echo
echo "== CNI configuration on the nodes"
if [[ "$CNI_PLUGIN" == "cilium" ]]; then
  if kubectl -n kube-system get daemonset kube-proxy >/dev/null 2>&1; then
    fail "the kube-proxy DaemonSet exists, the Cilium kube-proxy replacement should be used instead"
  else
    pass "no kube-proxy DaemonSet"
  fi
fi
for node in "${nodes[@]}"; do
  check_node_cni "$node"
done

echo
echo "== Creating a test pod on each of the ${#nodes[@]} nodes"
pods=()
for i in "${!nodes[@]}"; do
  pods+=("test-$i")
  create_test_pod "test-$i" "${nodes[$i]}"
done
create_test_service

if ! kubectl -n "$NAMESPACE" wait --for=condition=Ready pod -l "$LABEL" --timeout="${WAIT_TIMEOUT}s" >/dev/null; then
  kubectl -n "$NAMESPACE" get pods -o wide
  fail "test pods did not become ready in ${WAIT_TIMEOUT}s"
  exit 1
fi
kubectl -n "$NAMESPACE" get pods -o wide

echo
echo "== Pod network device on the nodes"
for node in "${nodes[@]}"; do
  check_node_pod_device "$node"
done

echo
echo "== Pod IPs"
# filled by check_pod_ips, used by the connectivity checks
declare -A pod_ips pod_node
check_pod_ips

echo
echo "== Pod-to-pod connectivity"
for src in "${pods[@]}"; do
  for dst in "${pods[@]}"; do
    [[ "$src" == "$dst" ]] && continue
    # the response contains the node name of the destination pod, which also detects duplicate IPs
    response=$(kubectl -n "$NAMESPACE" exec "$src" -- wget -qO- -T "$CONNECT_TIMEOUT" "http://${pod_ips[$dst]}:${PORT}/" 2>&1) || true
    if [[ "$response" == "${pod_node[$dst]}" ]]; then
      pass "${src} (${pod_node[$src]}) -> ${dst} (${pod_node[$dst]})"
    else
      fail "${src} (${pod_node[$src]}) -> ${dst} (${pod_node[$dst]}): ${response:-no response}"
    fi
  done
done

echo
echo "== Cluster DNS and service"
for pod in "${pods[@]}"; do
  if output=$(kubectl -n "$NAMESPACE" exec "$pod" -- nslookup -timeout="$CONNECT_TIMEOUT" kubernetes.default.svc.cluster.local 2>&1); then
    pass "${pod} (${pod_node[$pod]}) resolves kubernetes.default.svc.cluster.local"
  else
    fail "${pod} (${pod_node[$pod]}) cannot resolve kubernetes.default.svc.cluster.local: $(echo "$output" | tail -1)"
  fi
  response=$(kubectl -n "$NAMESPACE" exec "$pod" -- wget -qO- -T "$CONNECT_TIMEOUT" "http://test.${NAMESPACE}.svc.cluster.local:${PORT}/" 2>&1) || true
  if printf '%s\n' "${pod_node[@]}" | grep -qxF -- "$response"; then
    pass "${pod} (${pod_node[$pod]}) -> service test.${NAMESPACE} (answered by ${response})"
  else
    fail "${pod} (${pod_node[$pod]}) -> service test.${NAMESPACE}: ${response:-no response}"
  fi
done

echo
if [[ "$failures" -eq 0 ]]; then
  echo "Pod network OK"
else
  echo "Pod network verification failed: ${failures} check(s) failed"
  exit 1
fi
