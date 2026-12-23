---
name: Check Component Updates
description: Check k8s-cluster pinned component versions against upstream latest stable via check-updates.sh (检查各组件有没有更新 / 版本检查). Use for Cilium, cert-manager, external-dns, metrics-server, csi-driver-nfs, gpu-operator, Gateway API, Kubernetes, CRI-O, FCOS update questions.
---

# Check component updates

## Workflow

1. Run `check-updates.sh` (beside this SKILL.md; resolve it against the
   skill's base directory, provided on load). The script finds the repo
   from its own location, so cwd does not matter.

   ```bash
   check-updates.sh               # exit 0 = up to date, 1 = updates available
   check-updates.sh --no-cluster  # skip the checks that need kubectl
   ```

   The script is read-only — safe to run without confirmation. Do not
   re-derive checks manually (curling upstream indexes/APIs); it already
   encodes every source and guard.

2. Interpret the markers:
   - `[OK]` — pinned version matches the upstream latest stable.
   - `[UPDATE]` — a newer stable version exists; report it. Only propose
     the version bump / upgrade if the user asks for it. Re-run the script
     to verify after changing pins.
   - `[INFO]` — informational, never an available update (see guards).
   - `[SKIP]` / `[WARN]` — check not applicable / failed; surface to the
     user instead of guessing.

## What "latest" means per component (false-positive guards)

"Latest" always means latest **stable** in the channel this repo actually
installs from — never a newer upstream release that channel does not carry
yet:

- **Helm charts** — pre-releases (any `-` suffix) are excluded.
- **Gateway API** — only same-minor patches count; a newer minor requires
  a Cilium upgrade first, so never propose bumping the CRDs alone.
- **Kubernetes / CRI-O** — the baseline is the Fedora **stable** repo for
  the cluster's Fedora major; a next minor that is only in Fedora testing,
  or not yet packaged, is INFO — not an available upgrade.
- **FCOS** — uCore-based nodes are skipped; they track the uCore image,
  not the FCOS stream.
