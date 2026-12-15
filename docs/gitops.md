# GitOps (Argo CD)

With `gitops_enabled: true` (the advanced profile, needs `cni_plugin: cilium`) the installation ends with [Argo CD](https://argo-cd.readthedocs.io), which applies the content of the cluster from Git.

## Bootstrap

[cluster/gitops/install-argocd.yml](../cluster/gitops/install-argocd.yml) (`make install-argocd`, also part of `make install-cluster` and `make upgrade-cluster`) only does what cannot come from Git:

- installs Argo CD with Helm (chart `argo-cd` from `https://argoproj.github.io/argo-helm`, release `argocd`, namespace `argocd`) with the values of [cluster/gitops/templates/argocd-values.yaml.j2](../cluster/gitops/templates/argocd-values.yaml.j2).
  `argocd_chart_version` is pinned (`10.20.12`) like `cilium_version`, `latest` installs the newest release. One replica of each component: an outage of Argo CD stops the synchronization, not the workloads. Dex (OIDC login) and notifications are off.
- creates the credential of the workloads repository, if there is a token (see [Workloads Repository](#workloads-repository)).
- applies the `bootstrap` project and the root application `root` ([cluster/gitops/templates/argocd-bootstrap.yaml.j2](../cluster/gitops/templates/argocd-bootstrap.yaml.j2)), which applies `gitops/clusters/<cluster_name>` of `gitops_repo_url` at `gitops_revision`.
- waits until the root application and the applications of the `platform` project are synchronized and healthy.

Helm and kubectl run on the lab host, like for Cilium (see [Pod Network](pod-network.md#cilium)): the values and the objects are rendered in memory, no file is left on the lab host or the nodes.

Access: `make argocd-ui` forwards the UI to `https://localhost:8080`, user `admin`, password in `auth/argocd-admin-password` (not in git, mode 0600). Argo CD generates the password at its first start and it does not expire, only the login session (24 hours by default). The playbook copies it from the secret `argocd-initial-admin-secret`. After a password change, delete that secret (as Argo CD recommends) and update the file yourself, the playbook then keeps it. The name `argocd.<cluster_name>.kubeha.knet` (`global.domain`) gets a DNS record with the ingress gateway later.

## Boundary to Ansible

Ansible owns the nodes, kubeadm, Cilium, Argo CD itself, the root application and the credentials. Everything else is in Git: the projects, the platform applications and the ApplicationSet of the workloads repository.
Argo CD does not manage Cilium or itself: a wrong change from Git to either could cut Argo CD off from the cluster.

The root application is in its own `bootstrap` project, which only permits Argo CD objects (`AppProject`, `Application`, `ApplicationSet`) in the `argocd` namespace from the kubeha repository. The other projects come from Git, so the root application cannot depend on them.
The projects are in Git like the rest: the applications of the `platform` project come from the same repository and could change anything in the cluster anyway, so the review of `gitops/` protects them either way. Applications of the `workloads` project cannot reach the `argocd` namespace.

The LoadBalancer addresses (`gitops/platform/cilium-lb`) are applied by Ansible during the installation as well ([cluster/network/cilium/install-cilium-lb.yml](../cluster/network/cilium/install-cilium-lb.yml)), so that they work before Argo CD runs. Argo CD then takes the objects over, both use the same files.

## Layout

```
gitops/
├── clusters/
│   └── on-prem-a/                  # what runs in the cluster, applied by its root application
│       ├── kustomization.yaml      # the projects, the platform applications, the workloads ApplicationSet
│       ├── cilium-lb.yaml          # one Application per platform component
│       └── workloads.yaml          # ApplicationSet of the workloads repository
└── platform/
    ├── argocd-projects/            # the projects, the same in every cluster
    └── cilium-lb/
        ├── base/                   # same in every cluster that uses the component
        └── overlays/
            └── on-prem-a/          # values of one cluster
```

## Projects

[gitops/platform/argocd-projects/projects.yaml](../gitops/platform/argocd-projects/projects.yaml):

| | `platform` | `workloads` |
|---|---|---|
| Content | network configuration, later Istio, gateways, storage, monitoring, policies | deployments of applications |
| Repository | kubeha (`gitops_repo_url`), directory `gitops/` | a separate repository (`workloads_repo_url`) |
| May deploy into | every namespace | every namespace except the platform namespaces (`kube-system`, `kube-public`, `kube-node-lease`, `default`, `argocd`) |
| Cluster-scoped objects | all | only `Namespace`, for the namespace of the application (`CreateNamespace=true`), not the platform namespaces |
| Applications created by | files in `gitops/clusters/<cluster_name>` | the `workloads` ApplicationSet (one per directory of the repository) |

The `default` project permits nothing, an application without a project is refused. A component that adds a platform namespace (e.g. `istio-system`) adds it to the `workloads` project, to the destinations and to `clusterResourceBlacklist`: the destinations do not apply to the names of `Namespace` objects, without the blacklist a `Namespace` manifest in the workloads repository could take over a platform namespace.

## Repositories and Revisions

- **The revision must be pushed**: Argo CD reads `gitops_repo_url` at `gitops_revision` (default: `main` of kubeha), not the working copy. `make validate` (and the install and upgrade playbooks) stop when the revision does not exist on the remote or `gitops/` of the working copy differs from it (uncommitted, unpushed or untracked files).
- **Variables replace the defaults in Git**: the files in `gitops/` name the kubeha and the workloads repository and `main`. The root application replaces them (Kustomize patches) with `gitops_repo_url` and `gitops_revision` (applications with the label `kubeha.knet/source: kubeha`, the sources of the `platform` project) and with `workloads_repo_url` and `workloads_revision` (the ApplicationSet, the sources of the `workloads` project). A fork, a branch or another workloads repository only changes the variables, e.g. `make install-argocd ANSIBLE_ARGS="-e gitops_revision=my-branch"`. Applications that install a chart from another repository do not carry the label.
- **Public repository**: kubeha is public, Argo CD needs no credentials for it, and the values in `gitops/clusters/` are public too.

## Workloads Repository

`workloads_repo_url` (`https://github.com/atiratree/miranda.git`, empty for none) at `workloads_revision`. The ApplicationSet ([gitops/clusters/on-prem-a/workloads.yaml](../gitops/clusters/on-prem-a/workloads.yaml)) creates one application `workload-<namespace>` per directory `clusters/<cluster_name>/<namespace>` of the repository, in the `workloads` project, and creates the namespace:

```
clusters/
├── on-prem-a/
│   └── <namespace>/            # one directory = one application = one namespace
│       └── kustomization.yaml
└── aws-a/
base/                           # optional: manifests shared by the clusters
```

The repository contains only manifests, no `Application` objects, so it cannot choose its own project. With an empty `workloads_repo_url` the root application leaves the ApplicationSet out and the `workloads` project permits no source.

**Failed sync**: after the retries of a failed automatic sync, Argo CD only syncs the application again at a new revision of the workloads repository. A fix elsewhere (e.g. in the projects) needs a manual sync: *Sync* in the UI, or `kubectl -n argocd patch application workload-<namespace> --type merge -p '{"operation":{"sync":{"syncOptions":["CreateNamespace=true"]}}}'`.

**Private repository**: Argo CD reads it over HTTPS with a fine-grained personal access token.

1. GitHub, Settings → Developer settings → Fine-grained tokens: repository access only to the workloads repository, permission *Contents: Read-only*, an expiry date.
2. Put the token into `auth/workloads-repo-token` (not in git): `install -m 600 /dev/stdin auth/workloads-repo-token` and paste it, then Ctrl-D.
3. `make install-argocd` (or the installation) creates the repository credential ([cluster/gitops/templates/argocd-workloads-repository-secret.yaml.j2](../cluster/gitops/templates/argocd-workloads-repository-secret.yaml.j2)). A new token is applied the same way.

`make validate` stops when the repository cannot be read without credentials and `auth/workloads-repo-token` is missing. The token will move into the encrypted secrets file with the secrets of the cluster.
