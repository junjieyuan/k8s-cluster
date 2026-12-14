# AGENTS.md

## Project nature

This repo is responsible for two things:

1. **Cluster provisioning** — VM creation, kubeadm init/join, OS config
   (see `bootstrap/`).
2. **Cluster-level infrastructure** — services that the cluster itself depends
   on to function: CNI (Cilium), CSI (NFS), GPU operator, cert-manager,
   external-dns, metrics-server. These live under `infrastructure/`.

**This repo does NOT manage application workloads.** User-facing services
(llama-server, web apps, etc.) belong in the
[`k8s-apps`](https://github.com/junjieyuan/k8s-apps) repo. Do not place
application manifests here.

**The repo must be in full sync with the cluster** — every cluster-level
resource must be reflected in code here. No manual changes on the cluster
without corresponding updates to manifests or configs. All deployments must
be idempotent — re-running them should result in no-op.

## Drift prevention

The repo is the source of truth for every cluster-level resource. Runtime
state must never be changed with one-off commands:

- **Never use `kubectl scale`, `kubectl edit`, `kubectl patch`, or
  `kubectl delete` to mutate manifest-managed resources** (deployments,
  services, PVCs/PVs, namespaces, Cilium CRs, ...). These change the cluster
  without a manifest, and the next `kubectl apply` silently reverts them —
  the repo and cluster drift apart.
- **Pods are exempt: they are controller-managed and never live in the
  repo.** Deleting a pod is remediation, not drift — the
  Deployment/ReplicaSet recreates it. Safe targets: stale `Unknown` pods
  after a node reboot (they still count toward replicas and block the
  replacement until removed), stuck `Terminating`, CrashLoopBackOff. Verify
  node/workload state first, and only delete pods owned by a controller with
  a manifest — mind pods with node-local/RWO volumes whose replacement may
  not start elsewhere.
- **Read-only inspection is always allowed** — `get`, `describe`, `logs`,
  `events`, `top`, `port-forward`. `exec` is for inspection only: never
  modify files under mounted volumes (that would be unreflected state).
- **Rollout operations are exempt** — `kubectl rollout restart|status|undo`
  do not change the declared spec (restart only stamps an annotation) and
  are the approved way to force a reload after config/secret changes.
- **Node maintenance is not drift** — `cordon`/`uncordon`/`drain` change
  scheduling, not manifests.
- **Replica counts live in the manifests.** To scale a component, edit
  `replicas:` in its `values.yaml` (or manifest), commit, then re-apply.
  Re-running the apply is the idempotency check.
- **Decommissioning** — to remove a component, run
  `kubectl kustomize --enable-helm <dir>/ | kubectl delete -f -` first
  (while the manifests are still in the repo), then delete the manifests and
  commit. Plain `kubectl apply` never deletes resources that disappear from
  manifests. Never `kubectl delete` PVCs/PVs ad-hoc — that is data loss,
  not drift.
- **No ad-hoc test resources** — throwaway namespaces/pods/CRs outside the
  repo violate the sync invariant; if temporary resources are unavoidable,
  clean them up before finishing.

## Tool constraints

- **Bash only** — `#!/usr/bin/env bash` + `set -euo pipefail` on every script.
  Never introduce Python, Node, or other languages.
- **No package managers** — no `npm`, `pip`, `cargo`, etc. Runtime deps
  (`butane`, `envsubst`, `helm`, `jq`, `virsh`, `virt-install`, `kubeadm`) are
  system-level tools assumed pre-installed.
- **Helm** is used **only** via the Kustomize `helmCharts` generator
  (`kubectl kustomize --enable-helm <dir>/ | kubectl apply -f -`), never
  `helm install` directly.

## YAML is KYAML

Every `*.yaml` in this repo is written in **KYAML**, the flow-style YAML
dialect from KEP 5295: `---` document headers, `{}` maps, `[]` lists,
double-quoted strings, trailing commas. KYAML is valid YAML, so `kubectl`,
Kustomize, and Helm consume it unchanged. Format with Google's `yamlfmt`
using the repo-root `.yamlfmt` config (`formatter.type: kyaml`):

```bash
yamlfmt -dry <file>   # preview without modifying
yamlfmt <file>        # format in place
yamlfmt -lint <dir>/  # enforce
```

- **No redundant defaults** — omit fields that match Kubernetes or the
  pinned chart version's defaults (e.g. `volumeBindingMode: Immediate`,
  chart default `logLevel`), and keep only intentional overrides. Verify
  chart defaults against the cached chart (`infrastructure/*/charts/`)
  before dropping a value.
- **Comments explain why, not what** — the manifest itself is the what; a
  comment should capture the decision or constraint that isn't visible in
  the YAML (e.g. why `reclaimPolicy: Retain`, why a pinned size).
- **Validate chart value keys** — misspelled or wrongly nested values are
  silently ignored by Helm. Check keys against the pinned chart version
  (cached under `infrastructure/*/charts/`) before changing values files.
- **Not YAML** — `.env*` files are dotenv input for Kustomize
  `secretGenerator`, `*.ign` are generated Ignition configs, and vendored
  Helm chart sources under gitignored `charts/` are third-party; none are
  reformatted.

Exception: kubeadm configs under `bootstrap/kubeadm/` are KYAML-formatted
but keep their `${VARIABLE}` placeholders — they are envsubst sources, and
KYAML's double-quoted strings preserve substitution. Multi-document configs
also need a comment line as the first line of every document after the first
— kubeadm would otherwise parse it as JSON (see `kubeadm-init.yaml`).

## Component versions

- **Always target latest stable** — pin explicit versions, check upstream
  before deployment or upgrade.
- **Source of truth** — version defaults live in each script's `usage()`,
  `.env.example`, or `kustomization.yaml` (infrastructure components).
  This file does not duplicate them — they drift.
- **Kubernetes** — `kubeadm` pins versions via `.env` or `--kubernetes-version`.
  **CRI-O** — version matches Kubernetes minor. Never use `stable`/`latest` markers.
- **升级顺序** — 就地升级仅适用于同 minor 内的补丁更新；跨 minor 升级走
  `docs/control-plane-upgrade.md` / `docs/worker-upgrade.md` / `docs/gpu-worker-upgrade.md`
  的 VM 替换流程。rpm-ostree 更新 kubelet/kubeadm 后，**必须**在 control-plane 节点上运行
  `sudo kubeadm upgrade plan` 查看可升级版本，确认后运行
  `sudo kubeadm upgrade apply <version>` 升级控制面静态 pod
  （apiserver/controller-manager/scheduler），否则 kubelet 与控制面版本会不一致。
  worker 节点上运行 `sudo kubeadm upgrade node` 升级本地 kubelet 配置。
- **Container images** — pin `images.newTag` as `tag@digest` (tag for
  humans, digest authoritative for pulls).
- **Digest maintenance** — on a tag bump update BOTH halves of `newTag`.
  The digest is the `Docker-Content-Digest` the registry returns for the
  tag (`crane digest`, or the registry API header). A tag-only bump keeps
  pulling the old artifact — digest wins.
- **Gateway API CRDs** — install from upstream release URL; version must match
  what Cilium supports. Do not copy CRD YAML into the repo.

## Infrastructure best practices

See `docs/cilium-gateway.md` for detailed setup and known issues.

- **Gateway API over Ingress** — use `Gateway` + `HTTPRoute`, never Ingress or
  Cilium Ingress CRDs. This repo provides the CRDs, the LB pool, and L2
  plumbing; the `Gateway`/`HTTPRoute` objects themselves live in `k8s-apps`.
- **LB-IPAM** — always create a `CiliumLoadBalancerIPPool` for bare-metal.
- **L2 announcements** — enable in bare-metal environments (needs `leases` RBAC).
- **kube-proxy replacement** — mandatory for Gateway API. kube-proxy is never
  installed: `kubeadm-init.yaml` skips `addon/kube-proxy`, and kubeadm records
  `proxy.disabled: true` so upgrades skip the addon as well.

## Naming conventions

- **Environment variables** — all `.env` variables use the `K8S_` prefix,
  whether shared across bootstrap types or type-specific (e.g.
  `K8S_GPU_DEVICES` for GPU pass-through PCI addresses).
- **Helm release names** — match the directory name.

## Cross-repo references

This repo and `k8s-apps` share one cluster. Reference the other repo by
**name**, never by where its checkout lives — the two are not guaranteed to
sit in the same parent directory.

- **Markdown docs** — first mention in a file is a full link,
  [`k8s-apps`](https://github.com/junjieyuan/k8s-apps); later mentions use the
  bare name in backticks (`k8s-apps`).
- **YAML comments, scripts, `.env` templates** — bare repo name only, no
  link; those files are never rendered.
- **Name the path inside the other repo**, never a local directory: write
  `k8s-apps/gateway/`, not `~/Projects/k8s-apps/gateway/`.
- **Never** write machine-local paths (`~/Projects/...`, `/var/home/...`) in
  committed files — they break for everyone else, and go stale on rename.

## Directory structure

```
bootstrap/<type>/
│   ├── .env.example           # Environment variable template
│   ├── <type>.bu.tmpl         # Butane template (FCOS config)
│   └── deploy.sh              # Optional type-specific overrides (e.g. GPU)
├── build-ignition.sh            # Shared: compile .bu.tmpl → .ign (all types)
├── vm-deploy.sh                 # VM provisioning orchestrator (auto-discovers types)
├── vm-image-upload.sh           # Upload FCOS image to libvirt
└── kubeadm/                     # kubeadm init/join scripts and templates

infrastructure/<component>/
│   ├── kustomization.yaml      # helmCharts (preferred) or resources + secretGenerator
│   ├── values.yaml             # Helm chart values (helmCharts components)
│   ├── namespace.yaml          # Namespace definition (unless using kube-system)
│   ├── *.yaml                  # K8s resource manifests (no ${VAR} placeholders)
│   └── .env.example            # Secret template (components needing credentials)

docs/                           # Detailed reference: upgrade guides, known issues,
│                               # checklists, component setup notes
```

## Shell scripts (bootstrap + infrastructure)

The only shell scripts in this repo are the bootstrap scripts plus two
kubectl-based CRD bootstrap helpers: `infrastructure/cilium/pre-apply.sh`
and `infrastructure/external-dns/deploy.sh`. Infrastructure components use
`kubectl kustomize`.

- `SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"` to locate
  sibling resources. All scripts can be run from any directory.
- **Runtime deps** — check with `command -v` early in the script, before any
  work begins.
- **Emoji** — avoid decorative emoji. Use only when it genuinely aids
  readability of diagnostic output (e.g. `[OK]` / `[FAIL]` markers).
- **Comments** — concise and factual. Describe *why*, not *what*.
- **Privilege** — scripts that need root auto-escalate via
  `exec sudo "$0" "$@"` when `$EUID -ne 0`. Exceptions:
  `bootstrap/build-ignition.sh` (butane/envsubst as normal user) and
  `bootstrap/vm-image-upload.sh` (per-command `sudo` via a `SUDO` array —
  empty when already root; only virsh, volume verification, and chown
  need root).

## Execution split: host vs VM

```
[host]  bootstrap/vm-image-upload.sh, bootstrap/build-ignition.sh,
        bootstrap/vm-deploy.sh (discovers types under bootstrap/)
[vm]    bootstrap/kubeadm/init-node.sh, bootstrap/kubeadm/init-control-plane.sh,
        bootstrap/kubeadm/join-worker.sh, bootstrap/kubeadm/join-control-plane.sh
[host]  infrastructure/cilium/pre-apply.sh, external-dns/deploy.sh
        (CRD bootstrap — any machine with kubectl admin access)
[host]  infrastructure/*/ (kubectl kustomize --enable-helm <dir>/ | kubectl apply -f -)
```

Host scripts provision VMs; VM scripts run inside the guest. Infrastructure
components are kubectl-based and run from any machine with cluster admin
access — the README deploy flow uses the control-plane node.

## Infrastructure deployment

All infrastructure components use Kustomize. Cilium's chart is also
`helmCharts`; its `pre-apply.sh` only bootstraps Gateway API CRDs (upstream
URL), and the LB-IPAM pool + L2 policy are kustomize resources. No
`helm install` directly — Helm charts are declared in `kustomization.yaml`.

```bash
# All helmCharts components (all use --enable-helm)
kubectl kustomize --enable-helm infrastructure/cert-manager/ | kubectl apply -f -
kubectl kustomize --enable-helm infrastructure/external-dns/ | kubectl apply -f -
kubectl kustomize --enable-helm infrastructure/gpu-operator/ | kubectl apply -f -
kubectl kustomize --enable-helm infrastructure/metrics-server/ | kubectl apply -f -
kubectl kustomize --enable-helm infrastructure/csi-driver-nfs/ | kubectl apply -f -

# cilium: pre-apply Gateway API CRDs, then the standard kustomize apply
bash infrastructure/cilium/pre-apply.sh
kubectl kustomize --enable-helm infrastructure/cilium/ | kubectl apply -f -
# fresh cluster: run the apply twice (operator registers Cilium CRDs between runs)
```

Secrets use `secretGenerator` with `.env` files (real values gitignored,
`.env.example` committed as template). For CRD custom fields that reference
secret names (e.g. `apiTokenSecretRef.name`), use
`generatorOptions.disableNameSuffixHash: true` since kustomize cannot
auto-rewrite CRD-level secret references.

Version pinning:
- `helmCharts`: `helmCharts[].version` in `kustomization.yaml`
- Plain YAML: `images.newTag` in `kustomization.yaml`

## Butane/Ignition flow

All types follow the same pattern:
1. Copy `.env.example` → `.env`, fill in required variables.
2. `build-ignition.sh` compiles the `.bu.tmpl` via envsubst + butane → `.ign`.
3. `vm-deploy.sh` injects the Ignition config into the VM.
4. `vm-deploy.sh` removes fwcfg Ignition from domain XML and enables
   autostart after provisioning (security — the Ignition config contains
   the password hash).

`build-ignition.sh` uses `set -a; source .env; set +a` to load variables. `envsubst`
substitutes only the variables the template needs — not everything in `.env`.

**GPU workers** additionally: uCore autorebase (2 reboots), k8s package
install (1 reboot). GPU PCI devices, virtiofs, `cpu=host-passthrough`, and
`memoryBacking` are configured in the domain XML before first boot via
`deploy_prepare_domain_xml` — no post-boot reconfiguration needed.

## kubeadm configs are templates

`kubeadm-init.yaml`, `kubeadm-join-worker.yaml`, `kubeadm-join-control-plane.yaml`
contain `${VARIABLE}` placeholders. They are NOT directly usable — scripts
pipe them through `envsubst` into temp files (cleaned up via `trap`). They are
KYAML-formatted (see "YAML is KYAML") — re-run `yamlfmt` after editing.

## Hardcoded that shouldn't be changed

- `unix:///var/run/crio/crio.sock` — CRI-O standard socket
- `/etc/kubernetes/admin.conf` — kubeadm standard path
- Kernel modules (`overlay`, `br_netfilter`) and sysctl params — k8s requirements

## Hardcoded that IS configurable

- `control-plane.k8s.junjie.pro:6443` — override with `--endpoint`
- `172.16.0.0/12` — kubeadm `--pod-cidr`; Cilium pod CIDR via
  `ipam.operator.clusterPoolIPv4PodCIDRList` in `cilium/values.yaml`
- `10.96.0.0/12` — kubeadm service subnet
- `192.168.200.0/24` — LB-IPAM pool CIDR, set in
  `cilium/loadbalancer-ippool.yaml`
- Package versions via `.env` vars or CLI flags
- `K8S_PREINSTALLED_PACKAGES`, `K8S_HOSTNAME` — set in `.env`
- `K8S_CPUS`, `K8S_MEMORY`, `K8S_DISK_SIZE` — set in `.env`, override with
  `--cpus`/`--memory`/`--disk-size`
- `--no-blockpull` — skip backing file pull after `virt-install`
- `--dry-run` — available on most scripts

## Secrets

**Separate secrets from code.** Real values live in gitignored files
(`.env`, `*.ign`, credentials). Committed files use `.example` variants
with placeholder values only.

**`values-secret.yaml` for `helmCharts` components** — sensitive Helm values
(passwords, tokens) go in a gitignored `values-secret.yaml` loaded via
`additionalValuesFiles`. Commit `values-secret.yaml.example` with
placeholder values as a template.

**Absolute prohibition:** never commit any secret, key, password, token,
certificate, or credential to this repository. This includes SSH private keys,
API keys, kubeconfig files, password hashes (except in `.env.example`
placeholders), and TLS certificates.

## Debugging deployments

- **Check logs immediately** after deploying any component:
  `kubectl logs -n <ns> deployment/<name>`. Investigate CrashLoop/BackOff
  before moving on.
- **Always use kustomize for infrastructure** — plain-YAML components:
  `kubectl apply -k <dir>/`; helmCharts components:
  `kubectl kustomize --enable-helm <dir>/ | kubectl apply -f -`. Never
  `kubectl apply -f` directly on infrastructure YAML files.
  Bootstrap kubeadm configs contain `${VAR}` placeholders; those are
  piped through `envsubst` by their scripts.
- **Verify RBAC against upstream docs** — controllers like external-dns often
  need `get/list/watch` on `namespaces` beyond their primary resources.

## Documentation

- **Keep docs in sync with code.** When changing deployment commands, secret
  management, directory structure, or conventions, update these files in the
  same commit or a follow-up:
  - `AGENTS.md` — if conventions change
  - `README.md` — if deploy commands, component list, or architecture change
  - `docs/` — the detailed references (upgrade guides, checklists, component
    notes) when procedures or known issues change
  - `.gitignore` — if new ignored file patterns are introduced

## Commit conventions

- Atomic commits following [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/).
- Each commit changes one logical concern.
- Subject: the concise *what*, imperative mood.
- Body: the *why* — motivation, constraints, and decisions the diff cannot
  show (related issue/PR refs, `BREAKING CHANGE` notes). Omit the body
  entirely when the diff is self-explanatory.
- Wrap the commit message subject at ~50 chars and body lines at ~72 chars.

## Image provisioning order

1. `bootstrap/vm-image-upload.sh` → FCOS image into the libvirt storage pool
2. `bootstrap/build-ignition.sh --template bootstrap/<type>/<type>.bu.tmpl`
   → Ignition config (also auto-built by `vm-deploy.sh` in step 3)
3. `bootstrap/vm-deploy.sh --type <type>` → provision and boot the VM

## Reference docs

- `docs/cilium-gateway.md` — Gateway API setup, LB-IPAM, L2 announcements, known issues
- `docs/deployment-checklist.md` — pre-deploy verification checklist
- `docs/control-plane-upgrade.md` — control-plane node upgrade procedure
- `docs/worker-upgrade.md` — worker node upgrade procedure
- `docs/gpu-worker-upgrade.md` — GPU worker node upgrade procedure
