# Common kubeha commands, see Readme.md for the full procedure.
#
# Extra ansible arguments can be passed with ANSIBLE_ARGS, e.g.:
#   make install-cluster ANSIBLE_ARGS="-v"
# Environment variables can be passed on the command line, e.g.:
#   make install-cluster ANSIBLE_HOST_KEY_CHECKING=False
# A profile (profiles/<name>.yaml, passed as extra variables) has the variables that differ between the clusters,
# vars.yaml the variables of all clusters: basic (default, Flannel) or advanced (Cilium), e.g.:
#   make install-cluster PROFILE=advanced
# Use the same profile for every target of a cluster.

ANSIBLE_PLAYBOOK ?= ansible-playbook
ANSIBLE_ARGS ?=
# VMs for update-hosts (host pattern from the hosts file)
VMS ?= dns:masters:workers
# profile of the cluster (profiles/<name>.yaml)
PROFILE ?= basic

ifneq ($(PROFILE),)
PROFILE_FILE := profiles/$(PROFILE).yaml
ifeq ($(wildcard $(PROFILE_FILE)),)
$(error PROFILE=$(PROFILE): $(PROFILE_FILE) does not exist)
endif
# the profile comes first, so that extra variables in ANSIBLE_ARGS (-e name=value) take precedence over it
override ANSIBLE_ARGS := -e @$(PROFILE_FILE) $(ANSIBLE_ARGS)
endif

.DEFAULT_GOAL := help

# asks for a confirmation before a destructive target, CONFIRM=yes skips it
# usage: $(call confirm,<what is deleted>) (the text must not contain commas)
define confirm
	@if [ "$(CONFIRM)" != "yes" ]; then \
		read -r -p "$(1) Type 'yes' to continue: " answer; \
		[ "$$answer" = "yes" ] || { echo "Aborted."; exit 1; }; \
	fi
endef

##@ Setup

.PHONY: requirements
requirements: ## Install ansible requirements
	ansible-galaxy collection install -r requirements.yml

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
validate: ## Check the hosts file and vars.yaml (also done at the start of the install and upgrade playbooks)
	$(ANSIBLE_PLAYBOOK) cluster/validate.yml $(ANSIBLE_ARGS)

##@ Installation

.PHONY: install-dns
install-dns: ## Install the DNS servers
	$(ANSIBLE_PLAYBOOK) install-dns.yml $(ANSIBLE_ARGS)

.PHONY: install-cluster
install-cluster: ## Install the cluster (including the pod network)
	$(ANSIBLE_PLAYBOOK) install-cluster.yml $(ANSIBLE_ARGS)

.PHONY: uninstall-cluster
uninstall-cluster: ## DESTRUCTIVE: uninstall Kubernetes from the nodes, VMs are kept (CONFIRM=yes skips the prompt)
	$(call confirm,This uninstalls Kubernetes from all masters and workers: the cluster and its workloads and etcd data are deleted. The VMs are kept.)
	$(ANSIBLE_PLAYBOOK) cluster/uninstall.yml $(ANSIBLE_ARGS)

.PHONY: reinstall-cluster
reinstall-cluster: uninstall-cluster install-cluster ## DESTRUCTIVE: uninstall and install the cluster again (CONFIRM=yes skips the prompt)

.PHONY: install-flannel
install-flannel: ## Install/upgrade the flannel pod network
	$(ANSIBLE_PLAYBOOK) cluster/network/install-flannel.yml $(ANSIBLE_ARGS)

.PHONY: install-cilium
install-cilium: ## Install/upgrade the Cilium pod network (cni_plugin: cilium, e.g. PROFILE=advanced)
	$(ANSIBLE_PLAYBOOK) cluster/network/install-cilium.yml $(ANSIBLE_ARGS)

.PHONY: install-cilium-lb
install-cilium-lb: ## Apply the LoadBalancer address pool and ARP announcements of Cilium (gitops/platform/cilium-lb)
	$(ANSIBLE_PLAYBOOK) cluster/network/install-cilium-lb.yml $(ANSIBLE_ARGS)

.PHONY: verify-cilium
verify-cilium: ## Run the Cilium connectivity tests (cni_plugin: cilium, e.g. PROFILE=advanced)
	$(ANSIBLE_PLAYBOOK) cluster/network/verify-cilium.yml $(ANSIBLE_ARGS)

.PHONY: verify-pod-network
verify-pod-network: ## Verify the pod network with kubectl
	scripts/verify-pod-network.sh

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
	@for playbook in install-dns.yml install-cluster.yml base/*.yml cluster/*.yml cluster/network/*.yml lifecycle/*.yml; do \
		grep -q '^  hosts:' "$$playbook" || continue; \
		$(ANSIBLE_PLAYBOOK) -i hosts.example --syntax-check "$$playbook" >/dev/null || exit 1; \
		echo "ok: $$playbook"; \
	done

.PHONY: lint
lint: ## Lint the playbooks and YAML files with ansible-lint (install it first, see Readme)
	@command -v ansible-lint >/dev/null || { echo "ansible-lint is not installed, e.g.: pip install --user ansible-lint"; exit 1; }
	ansible-lint

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "Usage: make \033[36m<target>\033[0m [ANSIBLE_ARGS=...] [VMS=...] [PROFILE=...]\n"} \
		/^[a-zA-Z0-9_-]+:.*##/ { printf "  \033[36m%-28s\033[0m %s\n", $$1, $$2 } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)
