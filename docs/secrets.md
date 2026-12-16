# Secrets

The secrets of a cluster are in one file per cluster, `secrets/<cluster_name>.sops.yaml`, encrypted with [SOPS](https://getsops.io) and an [age](https://age-encryption.org) key. The keys of the file stay readable, the values are encrypted.

| Secret | Used by |
|---|---|
| `vrrp_instance_password` | keepalived on the masters (VRRP authentication of the API server VIP), both profiles. Only the first 8 characters count |
| `workloads_repo_token` | Argo CD, credential of a private workloads repository (see [GitOps](gitops.md#workloads-repository)), optional |

None of these files is in Git (`.gitignore`), kubeha is a public repository:

| File | Content |
|---|---|
| `auth/age.key` | the private age key, mode 0600 |
| `.sops.yaml` | which key encrypts the files in `secrets/` (the public age key) |
| `secrets/<cluster_name>.sops.yaml` | the encrypted secrets, mode 0600 |
| `.bin/sops` | SOPS, downloaded from its GitHub release (`sops_version` in `vars.yaml`, checksum verified) |

## Setup

1. age is installed on the lab host by `make requirements` (SOPS is not packaged in Fedora, `make init-secrets` downloads it).
2. `make init-secrets` ([cluster/sops/init-secrets.yml](../cluster/sops/init-secrets.yml)) creates the age key, `.sops.yaml` and the secrets file with a generated VRRP password.
   It can run again at any time: values in the file are kept. Other secrets (e.g. `workloads_repo_token`) are added with `make edit-secrets`.

`make validate` and the install playbooks stop when the key, SOPS or the secrets file is missing.

## Use

The playbooks that need a secret decrypt the file on the lab host with `community.sops.load_vars` ([cluster/sops/load-secrets.yml](../cluster/sops/load-secrets.yml)), the values only exist in memory.

- **Edit**: `make edit-secrets` opens the decrypted file in `$EDITOR` and encrypts it again on save. A change is applied by the playbook that uses it, e.g. `make install-argocd` for a new `workloads_repo_token`.
- **Read**: `SOPS_AGE_KEY_FILE=auth/age.key .bin/sops --config .sops.yaml decrypt secrets/<cluster_name>.sops.yaml`
- **Without the age key** the secrets cannot be decrypted. Keep a copy of `auth/age.key` outside the lab host as soon as a secret cannot be created again (the CA keys of the [advanced plan](scaleup-multicluster/advanced-cluster-plan.md), stage 2). Until then a lost key only means `make init-secrets` with a new key and a new VRRP password (then `make install-cluster` again, or the masters keep the old password).

Argo CD cannot read SOPS files by itself: no secret comes from Git. Secrets that the platform or applications need inside the cluster are a later step (the External Secrets Operator of the advanced plan).
