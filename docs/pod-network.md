# Pod Network

Pods get their IP addresses and cross-node connectivity from a CNI plugin selected by `cni_plugin` in the profile of the cluster (`profile` in [vars.yaml](../vars.yaml): [profiles/basic.yaml](../profiles/basic.yaml) or [profiles/advanced.yaml](../profiles/advanced.yaml)), the default, or [profiles/advanced.yaml](../profiles/advanced.yaml) with `PROFILE=advanced`), installed at the end of [cluster/install.yml](../cluster/install.yml):

- `flannel` (default): [Flannel](https://github.com/flannel-io/flannel) with kube-proxy, see below.
- `cilium`: [Cilium](https://cilium.io) with the kube-proxy replacement, see [Cilium](#cilium). `profiles/advanced.yaml` selects it (`profile: advanced` in `vars.yaml`).

The plugin cannot be changed in a running cluster, the install playbooks stop when the cluster runs the other plugin. To change it, reinstall the cluster.

The Flannel installation ([cluster/network/flannel/install-flannel.yml](../cluster/network/flannel/install-flannel.yml)):

- `pod_network_cidr` (default `10.244.0.0/16`) is passed to `kubeadm init --pod-network-cidr` and to the Flannel config. Each node gets its own `/24` from this range.
  It must not overlap with the service range (`service_cidr`, `10.96.0.0/12` in the basic profile, `10.96.0.0/16` in the advanced one) or the libvirt network of the nodes (`192.168.150.0/24`, [base/kubeha-network.xml](../base/kubeha-network.xml)). `make validate` checks it.
- `flannel_version`: `latest` (default) installs the newest [Flannel release](https://github.com/flannel-io/flannel/releases) at install time, a specific release (e.g. `v0.28.11`) can be set to pin it.
- Flannel uses the node IP (`status.hostIP`, set as `FLANNELD_IFACE`) for the traffic between the nodes.
  Otherwise, it can pick the keepalived VIP on a master node and the other nodes would route the pod CIDR of that node via the VIP, which breaks when the VIP moves to another master node.
- `flannel_backend`: `host-gw` (default) routes pod traffic directly between nodes and requires all nodes in the same L2 network (true for the `kubeha` network). `vxlan` is an overlay that works on any network, e.g. when nodes are in different L2 networks.

CRI-O uses the first CNI config found in `/etc/cni/net.d` by default. The cri-o package ships a bridge config (`100-crio-bridge.conflist`) that gives every node the same pod IP range (`10.85.0.0/16`) without routes between the nodes, and a loopback config.
Therefore, [cluster/network/configure-crio-cni.yml](../cluster/network/configure-crio-cni.yml):

- sets `cni_default_network` to the network of the CNI plugin (Flannel: `cbr0`, Cilium: `cilium`) in `/etc/crio/crio.conf.d/99-kubeha-cni.conf`.
  CRI-O then ignores other configs and the nodes stay `NotReady` until the CNI plugin writes its config.
  Drop-ins are applied in lexical order and later files override earlier ones, so the file name sorts last. It is kept on cri-o package updates.
- removes the CNI configs shipped by cri-o (`*crio*`, `*loopback*`) from `/etc/cni/net.d`, so only the config of the CNI plugin is left.
  The pod loopback interface is set up by CRI-O itself. Since cri-o package updates can restore these files, `cluster/upgrade-to-latest.yml` removes them again.

The pod network range cannot be changed in an existing cluster. To change it, reinstall the cluster:
`make reinstall-cluster`

## Cilium

[cluster/network/cilium/install-cilium.yml](../cluster/network/cilium/install-cilium.yml) installs Cilium with Helm (chart `oci://quay.io/cilium/charts/cilium`) from the lab host
with the values of [cluster/network/cilium/templates/cilium-values.yaml.j2](../cluster/network/cilium/templates/cilium-values.yaml.j2).
Its variables (`cilium_*`) are only in [profiles/advanced.yaml](../profiles/advanced.yaml) (`profile: advanced` in `vars.yaml`), `make validate` fails when `cni_plugin` is `cilium` without them.

- **kube-proxy replacement**: Cilium handles services, NodePorts, externalIPs and hostPorts with eBPF. kubeadm does not install kube-proxy (`proxy.disabled` in the kubeadm configuration, also kept by `kubeadm upgrade`).
  The agents connect to the API server through the keepalived VIP and the haproxy port, because without kube-proxy they cannot use the service address of the API server.
- **Pod network**: VXLAN between the nodes (`routingMode: tunnel`), the pod CIDR of a node comes from kube-controller-manager (`ipam.mode: kubernetes`), like with Flannel. The MTU is detected (1450 in the pods).
- **Istio**: `socketLB.hostNamespaceOnly` and `cni.exclusive: false` are the settings the Cilium and Istio documentation give for Istio with the kube-proxy replacement. eBPF masquerading stays off (not supported by Istio ambient).
- **Hubble**: relay and UI are installed, e.g. `kubectl -n kube-system port-forward service/hubble-ui 12000:80`.
- **Cluster name and ID** (`cluster_name`, `cilium_cluster_id`): only used by Cluster Mesh, but set now, because changing them on a running cluster is disruptive.
- `cilium_version` is pinned (`1.20.5`), because Cilium is the dataplane of the whole cluster and its minor versions come with [upgrade notes](https://docs.cilium.io/en/stable/operations/upgrade/). `latest` installs the newest release, the playbook resolves it and installs that version.
- After the first installation CRI-O is restarted on every node, as the [Cilium documentation](https://docs.cilium.io/en/stable/network/kubernetes/configuration/#crio) asks for.
- **Lab host, not the nodes**: Helm and kubectl run on the lab host, so the nodes only get what they need to run Kubernetes. `helm` and `kubectl` must be installed there (`sudo dnf install helm`, `make validate` checks both). The values are rendered in memory, no file is left behind.
  They use `auth/kubeconfig`. During `make install-cluster` the lab host may not resolve `api-kube.kubeha.knet` yet, so [cluster/install.yml](../cluster/install.yml) gives them a temporary copy (`auth/kubeconfig-install.tmp`) that connects to the address of the API server VIP (in the API server certificate) and deletes it at the end. `auth/kubeconfig` stays as kubeadm wrote it.
- The [Cilium CLI](https://github.com/cilium/cilium-cli) (`cilium_cli_version`, checksum verified) is downloaded by `make verify-cilium` to `.bin/` of the working copy (not in git) for `cilium status` and `cilium connectivity test`. It does not install or upgrade Cilium, the Helm release is managed by the playbook.
- **Kernel**: Cilium (up to at least 1.20.5) cannot load its eBPF programs on kernels built with `CONFIG_DEBUG_INFO_BTF_INLINE` (Linux 7.4, the Fedora rawhide kernels): the agents report `load BTF for kmod vmlinux.inline: invalid module name` and no pod gets a network ([cilium/ebpf#2152](https://github.com/cilium/ebpf/issues/2152)).
  The advanced profile pins the nodes to a Fedora 45 kernel (`node_kernel_version`, [cluster/configure-kernel.yml](../cluster/configure-kernel.yml)), installed and booted during `make install-cluster`. Remove the pin once a Cilium release contains the fix; the nodes boot the newest kernel again after `grubby --set-default` of it, or after new VMs.

### LoadBalancer Addresses

With Cilium and `cilium_l2_announcements: true` (default), `LoadBalancer` services get an address in the libvirt network of the nodes ([LB IPAM](https://docs.cilium.io/en/stable/network/lb-ipam/)), which a worker announces with ARP ([L2 announcements](https://docs.cilium.io/en/stable/network/l2-announcements/)), so they are reachable from the libvirt host:

- The address pool (`CiliumLoadBalancerIPPool`, `192.168.150.3-192.168.150.9`) and the announcement policy (`CiliumL2AnnouncementPolicy`, workers, interfaces `^en.*`) are in [gitops/platform/cilium-lb](../gitops/platform/cilium-lb), the pool in the overlay of the cluster (`overlays/<cluster_name>`). `make validate` checks that the pool is in the libvirt network, outside of its DHCP range and not an address of a host or the API server VIP.
- [cluster/network/cilium/install-cilium-lb.yml](../cluster/network/cilium/install-cilium-lb.yml) applies them with `kubectl apply -k` (`make install-cilium-lb`, also part of the installation). Objects removed from the files are not deleted. With `gitops_enabled` Argo CD takes them over (application `cilium-lb`, see [GitOps](gitops.md)).
- Address plan of the libvirt network: `.1` libvirt host, `.2` API server VIP, `.3-.9` LoadBalancer pool, `.10-.19` infrastructure VMs with a fixed address (DHCP reservation, e.g. the VPN gateway to AWS of the advanced plan), `.20-.254` DHCP range of the VMs ([base/kubeha-network.xml](../base/kubeha-network.xml)).
  The pool must stay outside the DHCP range, otherwise a new VM could get an address that a worker announces. When 7 addresses are not enough, shrink the DHCP range and add a block at its end (e.g. `.200-.254`) to the pool, so that `.10-.19` stays free.
- A service gets the next free address, or a fixed one with the annotation `lbipam.cilium.io/ips`.
- For each service one worker holds a lease (`cilium-l2announce-<namespace>-<service>` in `kube-system`) and answers ARP requests, so all traffic of the address enters through that worker (Cilium forwards it to the pods on any node). Another worker takes over 10 to 20 s after it fails.
  `externalTrafficPolicy: Local` is not supported with L2 announcements.
- [scripts/tests/test-lb-failover.sh](../scripts/tests/test-lb-failover.sh) shuts down the announcing worker and measures how long the address does not answer.

`make install-cilium` installs or upgrades Cilium (and `make upgrade-cluster` after the nodes), `make verify-cilium` runs `cilium connectivity test` (several minutes, its namespaces are deleted afterwards).
`cluster/uninstall.yml` removes the files Cilium leaves on the nodes and reboots the nodes that ran Cilium, which clears its eBPF programs, interfaces and iptables chains.

## Cluster DNS

kubeadm deploys CoreDNS, but its pods stay `Pending` until the pod network is ready and are then scheduled to the first Ready node.
The CoreDNS pod anti-affinity is only preferred, so all replicas can end up on the same node and losing that node breaks the cluster DNS
until the pods are evicted (5 minutes after the node becomes `NotReady` by default).
Therefore, [cluster/network/spread-coredns.yml](../cluster/network/spread-coredns.yml) restarts CoreDNS after the pod network is installed when its replicas share a node, which spreads them over the Ready nodes.

## Upgrades

Cilium supports a range of Kubernetes versions per release, see the [Kubernetes compatibility](https://docs.cilium.io/en/stable/network/kubernetes/compatibility/) before upgrading Kubernetes or Cilium.

Flannel is not tied to Kubernetes releases. It only uses stable Kubernetes APIs (nodes, config maps, daemon sets, RBAC) and supports Kubernetes v1.17+.

- Kubernetes upgrades and downgrades (`cluster/upgrade-to-latest.yml`, `cluster/upgrade-downgrade-to-version.yml`) do not change the pod network configuration. kubeadm only manages its own addons (CoreDNS, kube-proxy).
- `cluster/upgrade-to-latest.yml` upgrades Flannel after all nodes are upgraded by running `cluster/network/flannel/install-flannel.yml`. With `flannel_version: latest` it applies the newest release, with a pinned version the manifest stays unchanged.
- Flannel can be upgraded or downgraded separately by changing `flannel_version` and running `make install-flannel`.
  The manifest is applied in place and the Flannel pods are replaced one node at a time. The applied manifests are kept in `/root/kube-flannel-<version>.yml` on the first master.
- In place downgrades or changes of `flannel_backend` may require cleanup. See the [Flannel upgrade documentation](https://github.com/flannel-io/flannel/blob/master/Documentation/upgrade.md) for removing Flannel and installing it again, followed by a reboot of the nodes.

## Verifying the Pod Network

Run `make verify-pod-network` to verify the pod network with [scripts/verify-pod-network.sh](../scripts/verify-pod-network.sh).
It uses `kubectl` with the cluster from the environment, see steps 12 and 13 of the [Readme](../Readme.md#creating-the-cluster) for the `KUBECONFIG` setup.

The plugin is detected from its DaemonSet. The script creates a test pod on every Ready node (control-plane nodes included, nodes that are not Ready are reported as failures) in a randomly named namespace (`kubeha-pod-network-test-*`) and checks that:

1. every pod IP is from the pod CIDR of its node and the pod IPs are unique,
2. the CNI configuration on every node, inspected by a privileged host network pod that runs the node tools (similar to `kubectl debug node/...`):
   - `/etc/cni/net.d` contains only the configs of the pod network plugin (no cri-o default configs),
   - CRI-O selects the CNI network (`cni_default_network`),
   - there is a route to the pod CIDR of every other node. Flannel: its gateway is the IP of that node (with `host-gw`: `10.244.X.0/24 via <node IP>`, not the keepalived VIP). Cilium: through `cilium_host`,
   - Flannel: the `cni0` bridge has the gateway address of the node pod CIDR (e.g. `10.244.1.1/24`). It is created with the first pod on a node, so this is checked after the test pods are running,
   - Cilium: `cilium_vxlan` exists, `cilium_host` has an address of the node pod CIDR, the agent of the node reports the kube-proxy replacement as active, there are no kube-proxy rules on the node and no kube-proxy DaemonSet,
3. every pod can reach every other pod (pod-to-pod across nodes),
4. every pod can resolve the cluster DNS (`kubernetes.default`),
5. every pod can reach the test pods through a ClusterIP service by its DNS name,
6. there is a Ready CoreDNS pod and the CoreDNS replicas run on different nodes.

For each node, it also prints the CNI configs, the `cni0` address with the number of attached pod interfaces, the Flannel subnet (`/run/flannel/subnet.env`) and the routes.

It prints `PASS`/`FAIL` for each check and exits with a non-zero code when a check fails. The namespace is always deleted at the end.
