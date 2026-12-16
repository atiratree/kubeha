# Common kubeha commands, see Readme.md for the full procedure.
#
# Extra ansible arguments can be passed with ANSIBLE_ARGS, e.g.:
#   make install-cluster ANSIBLE_ARGS="-v"
# Environment variables can be passed on the command line, e.g.:
#   make install-cluster ANSIBLE_HOST_KEY_CHECKING=False
# The profile of the cluster (profiles/<name>.yaml, the variables that differ between the clusters) is set by
# profile in vars.yaml. For the make targets it can be overridden (passed as -e profile=<name>):
# - locally with the file profile (not in git), which contains only the name of the profile, e.g.:
#     echo advanced > profile
# - for a single run with PROFILE, which also takes precedence over the file profile, e.g.:
#     make install-cluster PROFILE=advanced
# ansible-playbook run directly always uses profile in vars.yaml (or -e profile=<name>).
# Use the same profile for every target of a cluster.

ANSIBLE_PLAYBOOK ?= ansible-playbook
ANSIBLE_ARGS ?=
# VMs for update-hosts (host pattern from the hosts file)
VMS ?= dns:masters:workers
# local profile of the make targets: the content of the file profile (not in git), not validated
LOCAL_PROFILE_FILE := profile
LOCAL_PROFILE := $(if $(wildcard $(LOCAL_PROFILE_FILE)),$(strip $(file < $(LOCAL_PROFILE_FILE))))
# profile for a single run (profiles/<name>.yaml), by default the local profile, empty for the profile in vars.yaml
PROFILE ?= $(LOCAL_PROFILE)

ifneq ($(PROFILE),)
ifeq ($(wildcard profiles/$(PROFILE).yaml),)
$(error profile $(PROFILE) (PROFILE or the file profile): profiles/$(PROFILE).yaml does not exist)
endif
override ANSIBLE_ARGS := -e profile=$(PROFILE) $(ANSIBLE_ARGS)
endif
# record of versions of an earlier installation (versions/<cluster_name>.yaml, written by cluster/record-versions.yml) as
# input, its variables take precedence over vars.yaml and the profile, e.g.:
#   make install-cluster VERSIONS=versions/on-prem-a.yaml
VERSIONS ?=
ifneq ($(VERSIONS),)
ifeq ($(wildcard $(VERSIONS)),)
$(error VERSIONS=$(VERSIONS) does not exist)
endif
override ANSIBLE_ARGS := -e @$(VERSIONS) $(ANSIBLE_ARGS)
endif
# active profile: PROFILE, the file profile or profile in vars.yaml
ACTIVE_PROFILE := $(or $(PROFILE),$(shell sed -n 's/^profile:[[:space:]]*["'"'"']\{0,1\}\([a-zA-Z0-9_-]*\).*/\1/p' vars.yaml))
# packages of the lab host (Fedora), installed by make requirements:
# - ansible, age (secrets, SOPS itself is downloaded by make init-secrets), helm (advanced profile)
# - kubectl of the Kubernetes minor version of the cluster (k8s_install_minor_version in vars.yaml). The versioned package
#   replaces kubernetes-client or the package of another minor version (--allowerasing, dnf shows the swap)
# - libvirt-client and python3-libvirt (VMs, community.libvirt), git-core, bind-utils and openssh-clients (scripts)
# - ShellCheck (make lint, ansible-lint is installed with pip, it is not packaged in Fedora)
K8S_MINOR_VERSION := $(shell sed -n 's/^k8s_install_minor_version:[[:space:]]*["'"'"']\{0,1\}\([0-9.]*\).*/\1/p' vars.yaml)
LAB_PACKAGES := ansible age helm kubernetes$(K8S_MINOR_VERSION)-client libvirt-client python3-libvirt git-core bind-utils \
	openssh-clients ShellCheck
# name of the cluster (cluster_name in the active profile or in vars.yaml), names its secrets file
CLUSTER_NAME := $(or $(shell sed -n 's/^cluster_name:[[:space:]]*["'"'"']\{0,1\}\([a-z0-9-]*\).*/\1/p' profiles/$(ACTIVE_PROFILE).yaml 2>/dev/null),$(shell sed -n 's/^cluster_name:[[:space:]]*["'"'"']\{0,1\}\([a-z0-9-]*\).*/\1/p' vars.yaml))

.DEFAULT_GOAL := help

# asks for a confirmation before a destructive target, CONFIRM=yes skips it
# usage: $(call confirm,<what is deleted>) (the text must not contain commas)
define confirm
	@if [ "$(CONFIRM)" != "yes" ]; then \
		read -r -p "$(1) Type 'yes' to continue: " answer; \
		[ "$$answer" = "yes" ] || { echo "Aborted."; exit 1; }; \
	fi
endef

# Targets marked [basic] or [advanced] in their help text only work with that profile, they stop with another one.
# Unmarked targets work with every profile.
# usage: $(call require_profile,<profile>)
define require_profile
	@if [ "$(ACTIVE_PROFILE)" != "$(1)" ]; then \
		echo "This target needs the $(1) profile, the active profile is $(ACTIVE_PROFILE) (PROFILE, the file profile or profile in vars.yaml)." >&2; \
		exit 1; \
	fi
endef

##@ Setup

.PHONY: requirements
requirements: ## Install the requirements of the lab host: Fedora packages (sudo dnf), ansible collections, ansible-lint
	sudo dnf install --allowerasing $(LAB_PACKAGES)
	ansible-galaxy collection install -r requirements.yml
	python3 -m pip install --user ansible-lint

.PHONY: create-libvirt-network
create-libvirt-network: ## Create the kubeha libvirt network
	$(ANSIBLE_PLAYBOOK) base/network-init.yml $(ANSIBLE_ARGS)

.PHONY: base-update-hosts
base-update-hosts: ## Start the base VM and fill its IP address into the hosts file
	$(ANSIBLE_PLAYBOOK) base/update-hosts.yml -e vms=base $(ANSIBLE_ARGS)

.PHONY: base-start
base-start: ## Start the base VM and create ssh keys
	$(ANSIBLE_PLAYBOOK) base/base-vm-start.yml $(ANSIBLE_ARGS)

.PHONY: base-prepare
base-prepare: ## Prepare the base VM and turn it off
	$(ANSIBLE_PLAYBOOK) base/base-vm-prepare.yml $(ANSIBLE_ARGS)

.PHONY: update-hosts
update-hosts: ## Start the VMs and fill their IP addresses into the hosts file (VMS=dns:masters:workers)
	$(ANSIBLE_PLAYBOOK) base/update-hosts.yml -e vms=$(VMS) $(ANSIBLE_ARGS)

.PHONY: regenerate-host-keys
regenerate-host-keys: ## Regenerate ssh host keys in the dns, master and worker VMs
	ansible dns:masters:workers -m shell -a 'rm -f /etc/ssh/ssh_host_* && ssh-keygen -A && systemctl restart sshd' $(ANSIBLE_ARGS)

.PHONY: validate
validate: ## Check the hosts file, vars.yaml and the profile (also done at the start of the install and upgrade playbooks)
	$(ANSIBLE_PLAYBOOK) cluster/validate.yml $(ANSIBLE_ARGS)

.PHONY: init-secrets
init-secrets: ## Create or complete the encrypted secrets of the cluster (SOPS with age), see docs/secrets.md
	$(ANSIBLE_PLAYBOOK) cluster/sops/init-secrets.yml $(ANSIBLE_ARGS)

.PHONY: edit-secrets
edit-secrets: ## Edit the encrypted secrets of the cluster with $$EDITOR (make init-secrets first)
	@test -x .bin/sops || { echo "SOPS is missing: run make init-secrets" >&2; exit 1; }
	SOPS_AGE_KEY_FILE=auth/age.key .bin/sops --config .sops.yaml edit secrets/$(CLUSTER_NAME).sops.yaml

##@ Installation

.PHONY: install-dns
install-dns: ## Install the DNS servers
	$(ANSIBLE_PLAYBOOK) install-dns.yml $(ANSIBLE_ARGS)

.PHONY: install-cluster
install-cluster: ## Install the cluster (including the pod network)
	$(ANSIBLE_PLAYBOOK) install-cluster.yml $(ANSIBLE_ARGS)

.PHONY: record-versions
record-versions: ## Write the versions that run in the cluster to versions/<cluster_name>.yaml (also the last step of the install and upgrade)
	$(ANSIBLE_PLAYBOOK) cluster/record-versions.yml $(ANSIBLE_ARGS)

.PHONY: uninstall-cluster
uninstall-cluster: ## DESTRUCTIVE: uninstall Kubernetes from the nodes, VMs are kept (CONFIRM=yes skips the prompt)
	$(call confirm,This uninstalls Kubernetes from all masters and workers: the cluster and its workloads and etcd data are deleted. The VMs are kept.)
	$(ANSIBLE_PLAYBOOK) cluster/uninstall.yml $(ANSIBLE_ARGS)

.PHONY: reinstall-cluster
reinstall-cluster: uninstall-cluster install-cluster ## DESTRUCTIVE: uninstall and install the cluster again (CONFIRM=yes skips the prompt)

.PHONY: install-flannel
install-flannel: ## [basic] Install/upgrade the flannel pod network
	$(call require_profile,basic)
	$(ANSIBLE_PLAYBOOK) cluster/network/flannel/install-flannel.yml $(ANSIBLE_ARGS)

.PHONY: install-cilium
install-cilium: ## [advanced] Install/upgrade the Cilium pod network
	$(call require_profile,advanced)
	$(ANSIBLE_PLAYBOOK) cluster/network/cilium/install-cilium.yml $(ANSIBLE_ARGS)

.PHONY: install-cilium-lb
install-cilium-lb: ## [advanced] Apply the LoadBalancer address pool and ARP announcements of Cilium (gitops/platform/cilium-lb)
	$(call require_profile,advanced)
	$(ANSIBLE_PLAYBOOK) cluster/network/cilium/install-cilium-lb.yml $(ANSIBLE_ARGS)

.PHONY: install-argocd
install-argocd: ## [advanced] Install/upgrade Argo CD, its root application and the workloads repository credential
	$(call require_profile,advanced)
	$(ANSIBLE_PLAYBOOK) cluster/gitops/install-argocd.yml $(ANSIBLE_ARGS)

.PHONY: argocd-ui
argocd-ui: ## [advanced] Forward the Argo CD UI to https://localhost:8080 (user admin, password in auth/argocd-admin-password)
	$(call require_profile,advanced)
	KUBECONFIG=auth/kubeconfig kubectl -n argocd port-forward service/argocd-server 8080:443

##@ Testing

# The test scripts use kubectl with KUBECONFIG, by default auth/kubeconfig of this repository (an exported KUBECONFIG
# takes precedence). The failover tests shut down VMs one at a time and start them again.
TEST_TARGETS := verify-pod-network check-control-plane test-master-failover test-dns-failover test-lb-failover
$(TEST_TARGETS): export KUBECONFIG ?= $(CURDIR)/auth/kubeconfig

.PHONY: verify-pod-network
verify-pod-network: ## Verify the pod network: a pod on every node, pod addresses, CNI configuration and routes
	scripts/verify-pod-network.sh

.PHONY: verify-cilium
verify-cilium: ## [advanced] Run the Cilium connectivity tests (several minutes)
	$(call require_profile,advanced)
	$(ANSIBLE_PLAYBOOK) cluster/network/cilium/verify-cilium.yml $(ANSIBLE_ARGS)

.PHONY: check-control-plane
check-control-plane: ## Show the state of the control plane, read-only (SINCE=<RFC3339 time> adds the controller manager leader log)
	scripts/tests/check-control-plane.sh $(if $(SINCE),--since $(SINCE))

.PHONY: test-master-failover
test-master-failover: ## Shut down one master VM at a time and check the control plane and the pod network (MASTERS=<VMs>, default all)
	scripts/tests/test-master-failover.sh $(MASTERS)

.PHONY: test-dns-failover
test-dns-failover: ## Shut down one DNS server VM at a time and check name resolution (DNS_SERVERS=<VMs>, default all)
	scripts/tests/test-dns-failover.sh $(DNS_SERVERS)

.PHONY: test-lb-failover
test-lb-failover: ## [advanced] Shut down the node that announces a LoadBalancer address and measure the failover
	$(call require_profile,advanced)
	scripts/tests/test-lb-failover.sh

##@ Upgrades

.PHONY: upgrade-cluster
upgrade-cluster: ## Upgrade the cluster, the system, its packages and the pod network to the latest version
	$(ANSIBLE_PLAYBOOK) cluster/upgrade-to-latest.yml $(ANSIBLE_ARGS)

.PHONY: upgrade-cluster-to-version
upgrade-cluster-to-version: ## Upgrade/downgrade Kubernetes packages to k8s_upgrade_version from vars.yaml
	$(ANSIBLE_PLAYBOOK) cluster/upgrade-downgrade-to-version.yml $(ANSIBLE_ARGS)

.PHONY: renew-cluster-certificates
renew-cluster-certificates: ## Start the cluster and renew all control-plane certificates
	$(ANSIBLE_PLAYBOOK) lifecycle/renew-certificates.yml $(ANSIBLE_ARGS)

##@ Lifecycle

.PHONY: start-cluster
start-cluster: ## Start the DNS servers, masters and workers
	$(ANSIBLE_PLAYBOOK) lifecycle/start.yml $(ANSIBLE_ARGS)

.PHONY: shutdown-cluster
shutdown-cluster: ## Stop Kubernetes and shut down the VMs
	$(ANSIBLE_PLAYBOOK) lifecycle/shutdown.yml $(ANSIBLE_ARGS)

.PHONY: delete-cluster-vms
delete-cluster-vms: ## DESTRUCTIVE: delete the dns, master and worker VMs with their storage and the ssh keys (CONFIRM=yes skips the prompt)
	$(call confirm,This deletes all dns and master and worker VMs including their disks.)
	$(ANSIBLE_PLAYBOOK) lifecycle/cleanup.yml $(ANSIBLE_ARGS)

##@ Development

.PHONY: syntax-check
syntax-check: ## Check the syntax of all playbooks
	@for playbook in install-dns.yml install-cluster.yml base/*.yml cluster/*.yml cluster/*/*.yml cluster/*/*/*.yml lifecycle/*.yml; do \
		grep -q '^  hosts:' "$$playbook" || continue; \
		$(ANSIBLE_PLAYBOOK) -i hosts.example --syntax-check "$$playbook" >/dev/null || exit 1; \
		echo "ok: $$playbook"; \
	done

.PHONY: lint
lint: ## Lint the playbooks and YAML files with ansible-lint and the scripts with shellcheck (install them first, see Readme)
	@command -v ansible-lint >/dev/null || { echo "ansible-lint is not installed: make requirements"; exit 1; }
	@command -v shellcheck >/dev/null || { echo "shellcheck is not installed: make requirements"; exit 1; }
	ansible-lint
	shellcheck $$(git ls-files '*.sh')

.PHONY: help
help: ## Show this help
	@awk -v profile="$(ACTIVE_PROFILE)" 'BEGIN {FS = ":.*## *"; \
			printf "Usage: make \033[36m<target>\033[0m [ANSIBLE_ARGS=...] [PROFILE=...] [VMS=...] [SINCE=...] [MASTERS=...] [DNS_SERVERS=...]\n"; \
			printf "Active profile: \033[1m%s\033[0m (precedence: PROFILE, the file profile, profile in vars.yaml).\n", profile; \
			printf "Targets marked [basic] or [advanced] need that profile, the others work with every profile.\n"} \
		/^[a-zA-Z0-9_-]+:.*##/ { desc = $$2; tag = ""; \
			if (match(desc, /^\[[a-z]+\] /)) { tag = substr(desc, 2, RLENGTH - 3); desc = substr(desc, RLENGTH + 1) } \
			color = (tag == "" ? "" : (tag == profile ? "\033[32m" : "\033[2m")); \
			printf "  \033[36m%-28s\033[0m %s%-10s\033[0m %s\n", $$1, color, (tag == "" ? "" : "[" tag "]"), desc } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)
