# Pod Network

Pods get their IP addresses and cross-node connectivity from a CNI plugin selected by `cni_plugin` in [vars.yaml](../vars.yaml).
The cluster uses [Flannel](https://github.com/flannel-io/flannel) ([cluster/network/install-flannel.yml](../cluster/network/install-flannel.yml)), installed at the end of [cluster/install.yml](../cluster/install.yml):

- `pod_network_cidr` (default `10.244.0.0/16`) is passed to `kubeadm init --pod-network-cidr` and to the Flannel config. Each node gets its own `/24` from this range.
  It must not overlap with the service range (`service_cidr`, default `10.96.0.0/12`) or the libvirt network of the nodes (`192.168.150.0/24`, [base/kubeha-network.xml](../base/kubeha-network.xml)). `make validate` checks it.
- `flannel_version`: `latest` (default) installs the newest [Flannel release](https://github.com/flannel-io/flannel/releases) at install time, a specific release (e.g. `v0.28.11`) can be set to pin it.
- Flannel uses the node IP (`status.hostIP`, set as `FLANNELD_IFACE`) for the traffic between the nodes.
  Otherwise, it can pick the keepalived VIP on a master node and the other nodes would route the pod CIDR of that node via the VIP, which breaks when the VIP moves to another master node.
- `flannel_backend`: `host-gw` (default) routes pod traffic directly between nodes and requires all nodes in the same L2 network (true for the `kubeha` network). `vxlan` is an overlay that works on any network, e.g. when nodes are in different L2 networks.

CRI-O uses the first CNI config found in `/etc/cni/net.d` by default. The cri-o package ships a bridge config (`100-crio-bridge.conflist`) that gives every node the same pod IP range (`10.85.0.0/16`) without routes between the nodes, and a loopback config.
Therefore, [cluster/network/configure-crio-cni.yml](../cluster/network/configure-crio-cni.yml):

- sets `cni_default_network` to the network of the CNI plugin (Flannel: `cbr0`) in `/etc/crio/crio.conf.d/99-kubeha-cni.conf`.
  CRI-O then ignores other configs and the nodes stay `NotReady` until the CNI plugin writes its config.
  Drop-ins are applied in lexical order and later files override earlier ones, so the file name sorts last. It is kept on cri-o package updates.
- removes the CNI configs shipped by cri-o (`*crio*`, `*loopback*`) from `/etc/cni/net.d`, so only the config of the CNI plugin is left.
  The pod loopback interface is set up by CRI-O itself. Since cri-o package updates can restore these files, `cluster/upgrade-to-latest.yml` removes them again.

The pod network range cannot be changed in an existing cluster. To change it, reinstall the cluster:
`make reinstall-cluster`

## Cluster DNS

kubeadm deploys CoreDNS, but its pods stay `Pending` until the pod network is ready and are then scheduled to the first Ready node.
The CoreDNS pod anti-affinity is only preferred, so all replicas can end up on the same node and losing that node breaks the cluster DNS
until the pods are evicted (5 minutes after the node becomes `NotReady` by default).
Therefore, [cluster/network/spread-coredns.yml](../cluster/network/spread-coredns.yml) restarts CoreDNS after the pod network is installed when its replicas share a node, which spreads them over the Ready nodes.

## Upgrades

Flannel is not tied to Kubernetes releases. It only uses stable Kubernetes APIs (nodes, config maps, daemon sets, RBAC) and supports Kubernetes v1.17+.

- Kubernetes upgrades and downgrades (`cluster/upgrade-to-latest.yml`, `cluster/upgrade-downgrade-to-version.yml`) do not change the pod network configuration. kubeadm only manages its own addons (CoreDNS, kube-proxy).
- `cluster/upgrade-to-latest.yml` upgrades Flannel after all nodes are upgraded by running `cluster/network/install-flannel.yml`. With `flannel_version: latest` it applies the newest release, with a pinned version the manifest stays unchanged.
- Flannel can be upgraded or downgraded separately by changing `flannel_version` and running `make install-flannel`.
  The manifest is applied in place and the Flannel pods are replaced one node at a time. The applied manifests are kept in `/root/kube-flannel-<version>.yml` on the first master.
- In place downgrades or changes of `flannel_backend` may require cleanup. See the [Flannel upgrade documentation](https://github.com/flannel-io/flannel/blob/master/Documentation/upgrade.md) for removing Flannel and installing it again, followed by a reboot of the nodes.

## Verifying the Pod Network

Run `make verify-pod-network` to verify the pod network with [scripts/verify-pod-network.sh](../scripts/verify-pod-network.sh).
It uses `kubectl` with the cluster from the environment, see steps 12 and 13 of the [Readme](../Readme.md#creating-the-cluster) for the `KUBECONFIG` setup.

The script creates a test pod on every Ready node (control-plane nodes included, nodes that are not Ready are reported as failures) in a randomly named namespace (`kubeha-pod-network-test-*`) and checks that:

1. every pod IP is from the pod CIDR of its node and the pod IPs are unique,
2. the CNI configuration on every node, inspected by a privileged host network pod that runs the node tools (similar to `kubectl debug node/...`):
   - `/etc/cni/net.d` contains only the configs of the pod network plugin (no cri-o default configs),
   - CRI-O selects the CNI network (`cni_default_network`),
   - there is a route to the pod CIDR of every other node and its gateway is the IP of that node (with `host-gw`: `10.244.X.0/24 via <node IP>`, not the keepalived VIP),
   - the `cni0` bridge has the gateway address of the node pod CIDR (e.g. `10.244.1.1/24`). It is created with the first pod on a node, so this is checked after the test pods are running,
3. every pod can reach every other pod (pod-to-pod across nodes),
4. every pod can resolve the cluster DNS (`kubernetes.default`),
5. every pod can reach the test pods through a ClusterIP service by its DNS name,
6. there is a Ready CoreDNS pod and the CoreDNS replicas run on different nodes.

For each node, it also prints the CNI configs, the `cni0` address with the number of attached pod interfaces, the Flannel subnet (`/run/flannel/subnet.env`) and the routes.

It prints `PASS`/`FAIL` for each check and exits with a non-zero code when a check fails. The namespace is always deleted at the end.
