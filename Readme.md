# kubeha

Simple opinionated high availability Kubernetes cluster deployed in libvirt.

APIServer connections can be made highly available for kube-controller-manager and scheduler as well and can be toggled with the `kcm_scheduler_with_ha_apiserver_connection` variable in `vars.yaml` (WARNING: setting to true can cause problems with upgrades).

Common commands are available as `make` targets, run `make help` to list them with the active profile: `profile` in `vars.yaml`, overridden for the make targets by the file `profile` (not in git, only the name of the profile, e.g. `echo advanced > profile`) and for a single run by `PROFILE=<name>`. `ansible-playbook` run directly uses `profile` in `vars.yaml` (or `-e profile=<name>`). Targets marked `[basic]` or `[advanced]` only work with that profile and stop with another one, the others work with every profile. Extra ansible arguments can be passed with `ANSIBLE_ARGS`, e.g. `make install-cluster ANSIBLE_ARGS="-v"`.

# Creating the Cluster

$\color{RedOrange}{Tested\ with\ Fedora\ 45\ guest\ VMs.}$

1. Install the requirements of the lab host (Fedora packages with `sudo dnf`, e.g. Ansible, age, Helm and the `kubectl` of the cluster version, the Ansible collections and ansible-lint): `make requirements`
2. Copy the `hosts.example` file into the `hosts` file.
3. Create `kubeha` network with `make create-libvirt-network`
4. Prepare the base VM
   1. Install fedora or fedora rawhide and name it fedora-base. Select `kubeha` network as the source of the VM's NIC.
   2. Input the base VM name into `hosts` file and fill in its IP address with `make base-update-hosts`
   3. Start the base VM and create ssh keys: `make base-start`
   4. Enable sshd and permit root ssh access to the VM.
   5. Copy the public key into the VM: `ssh-copy-id -o "StrictHostKeyChecking=no" -o "UserKnownHostsFile=/dev/null" -i auth/id_rsa root@${BASE_VM_IP}`
   6. Prepare the base VM and turn it off: `make base-prepare`
5. Clone fedora-base into as many masters and workers as desired via `virt-manager`.
6. Insert the VM names into the `hosts` file.
7. Start all the VMs and fill in their generated IP addresses into the `hosts` file with `make update-hosts`
8. Optionally regenerate ssh host keys in all the VMs: `make regenerate-host-keys`. Then remove the stale entries from `~/.ssh/known_hosts` (`ssh-keygen -R ${VM_IP}`) and run the next command with `ANSIBLE_HOST_KEY_CHECKING=False` (e.g. `make install-dns ANSIBLE_HOST_KEY_CHECKING=False`) to add the new host keys and avoid `Host key verification failed.`
9. Create the secrets of the cluster (encrypted with SOPS and age, see [Secrets](docs/secrets.md)):
   1. `make init-secrets` creates the age key and the secrets file with the VRRP password of keepalived.
   2. Only for the advanced profile with a private workloads repository (`workloads_repo_url` in `profiles/advanced.yaml`): create a fine-grained GitHub token with read-only access to its contents (see [Workloads Repository](docs/gitops.md#workloads-repository)) and add it with `make edit-secrets` as the line `workloads_repo_token: <token>`. `make validate` (next step) stops when the repository cannot be read without it, Argo CD reads the repository with it.
10. Inspect vars.yaml (variables of all clusters, e.g. `k8s_install_minor_version`, and `profile`, the profile of the cluster: `basic` with Flannel or `advanced` with Cilium) and the selected profile in `profiles/` for any customization and check them together with the `hosts` file: `make validate`. The install and upgrade playbooks also run these checks first.
11. Install the DNS servers: `make install-dns`
12. Install the cluster: `make install-cluster`. This also installs the pod network (see [Pod Network](docs/pod-network.md)) and, with the advanced profile, Argo CD (see [GitOps](docs/gitops.md): the revision in `gitops_revision` must be pushed).
13. Either add `dns` group IPs from the `./hosts` file as your DNS server, or add the following entry to your hosts file: `echo '192.168.150.2 api-kube.kubeha.knet' >> /etc/hosts`
14. Add the cluster kubeconfig to your `~/.bashrc` (run in the repository directory) and reload it: `echo "export KUBECONFIG=$(pwd)/auth/kubeconfig" >> ~/.bashrc && source ~/.bashrc`
15. Run the tests (the Testing section of `make help`), they use `kubectl` with the `KUBECONFIG` from the previous step (default: `auth/kubeconfig`):
    - Verify the pod network with `make verify-pod-network`, and with the advanced profile `make verify-cilium`.
    - Check the control plane with `make check-control-plane` (read-only).
    - Optionally test the failovers, they shut down one VM at a time and start it again: `make test-master-failover`, `make test-dns-failover` and with the advanced profile `make test-lb-failover`.
16. Manage the cluster with `make start-cluster`, `make shutdown-cluster` and the other targets listed by `make help`.

# Upgrading the Cluster

Run `make upgrade-cluster` to upgrade the cluster, the system and its packages to the latest version.
The pod network plugin is upgraded as well (see [Pod Network Upgrades](docs/pod-network.md#upgrades)).


### Upgrading or Downgrading the Cluster to a Specific Version

This option will only upgrade or downgrade the kubernetes packages, not the whole system.
There is no guarantee that this will work.

1. Set a `k8s_upgrade_version` variable in `vars.yaml` to the desired Kubernetes version.
2. Run `make upgrade-cluster-to-version` to upgrade or downgrade the cluster.
3. The `force_upgrade_downgrade` variable can be set to `true` in `vars.yaml` if you encounter errors (e.g. when downgrading).

Upgrade versions and validations can be checked by sshing into a master node and running `kubeadm upgrade plan`.

# Record of Versions

Where nothing is pinned, the installation uses the latest versions. Its last step (also of `make upgrade-cluster`, alone: `make record-versions`) writes what it resolved to `versions/<cluster_name>.yaml` on the lab host (not in git) and to the ConfigMap `installed-versions` in `kube-system` ([cluster/record-versions.yml](cluster/record-versions.yml)), e.g. `kubectl -n kube-system get configmap installed-versions -o jsonpath='{.data.versions\.yaml}'`:

- At the top level, the variables of `vars.yaml` and the profile that can be repeated: `k8s_install_minor_version`, the chart versions of Cilium and Argo CD (`cilium_version`, `argocd_chart_version`) or `flannel_version`.
  `make install-cluster VERSIONS=versions/<cluster_name>.yaml` passes them as extra variables, they take precedence over `vars.yaml` and the profile.
- Under `resolved`, information only: the kubeha commit (and whether the working copy had uncommitted changes), Fedora, the kernel, the Kubernetes version, the Helm charts, the Argo CD applications with their commits, the packages of the nodes and every image that runs in the cluster with its digest.
  Packages cannot be repeated: the Fedora repositories only keep the newest build. The commits are recorded, not fixed: check out the recorded kubeha commit and set `gitops_revision` to it to repeat the playbooks and the platform content together.

Both hold the record of the last installation or upgrade. To repeat it after the cluster is gone, keep a copy of the file.

# Renewing Certificates

Certificates generated by kubeadm expire after 1 year. They are renewed automatically during cluster upgrades.

Run `make renew-cluster-certificates` to start the cluster and renew all control-plane certificates (also when they are already expired).
This also restarts the control-plane components, refreshes the local `auth/kubeconfig` and recreates expired kubelet client certificates.

The API server certificates also contain the API server VIP address (`apiServer.certSANs` in `cluster/kubeadm/templates/kubeadm-init-config.yaml.j2`), so that clients can connect to the VIP without DNS.

# Development

- `make syntax-check` checks the syntax of all playbooks.
- `make lint` lints the playbooks and YAML files with [ansible-lint](https://ansible.readthedocs.io/projects/lint/) (configuration in `.ansible-lint`).
  ansible-lint is not packaged in Fedora, `make requirements` installs it with `pip install --user`.
  The shell scripts are checked with [ShellCheck](https://www.shellcheck.net) (configuration in `.shellcheckrc`).
