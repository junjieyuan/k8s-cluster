#!/usr/bin/env bash
# Check every pinned component version against its upstream latest stable.
#
# Read-only: queries upstream indexes/APIs and (optionally) the cluster via
# kubectl. Never mutates anything. Exit code: 0 = up to date, 1 = updates
# available.
#
# False-positive guards — "latest" always means latest STABLE in the channel
# this repo actually installs from:
# - Helm charts: pre-release versions (any "-" suffix, e.g. Cilium
#   1.21.0-pre.5) are excluded from the chart index comparison.
# - Kubernetes/CRI-O: compared against the latest build in the Fedora stable
#   repo for the cluster's Fedora major (via Bodhi), not the upstream
#   release. A new upstream minor that is not yet packaged, or only in
#   Fedora testing, is reported as INFO — never as an available update.
# - Gateway API: only same-minor patches count; a newer minor requires a
#   Cilium upgrade first (Cilium pins the supported Gateway API series).
# - FCOS: uCore-based nodes are skipped (they track the uCore image, not
#   the FCOS stable stream).

set -euo pipefail

# Lives in .agents/skills/check-updates/ — repo resources are three levels up.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

usage() {
    cat <<'EOF'
Usage: check-updates.sh [OPTIONS]

Check pinned component versions against upstream latest stable:
  - Helm charts        (infrastructure/*/kustomization.yaml)
  - Gateway API CRDs   (infrastructure/cilium/pre-apply.sh)
  - Cluster FCOS       (vs coreos/fedora-coreos-streams stable)
  - Kubernetes / CRI-O (cluster version vs Fedora stable repo via Bodhi,
                        plus next-minor packaging status)

Options:
  --no-cluster    Skip the checks that need cluster access (kubectl)
  --help          Show this help

Exit code: 0 = everything up to date, 1 = at least one update available.
EOF
    exit "${1:-0}"
}

NO_CLUSTER=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-cluster) NO_CLUSTER=true; shift ;;
        --help) usage 0 ;;
        *) echo "Unknown option: $1" >&2; usage 1 ;;
    esac
done

for cmd in curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd not found" >&2; exit 1; }
done

UPDATES=0

mark_ok()     { printf '[OK]     %s\n' "$*"; }
mark_update() { printf '[UPDATE] %s\n' "$*"; UPDATES=$((UPDATES + 1)); }
mark_info()   { printf '[INFO]   %s\n' "$*"; }
mark_skip()   { printf '[SKIP]   %s\n' "$*"; }
mark_warn()   { printf '[WARN]   %s\n' "$*"; }

# One retry: upstream APIs (Bodhi, GitHub) throttle occasional rapid calls.
http() {
    curl -fsSL --max-time 30 "$1" 2>/dev/null && return 0
    sleep 2
    curl -fsSL --max-time 30 "$1" 2>/dev/null
}

# Strip an optional leading "v" so "v1.22.0" and "1.22.0" compare equal.
norm_ver() { printf '%s' "${1#v}"; }

# ver_lt A B: exit 0 when A < B (version sort).
ver_lt() {
    local a b
    a=$(norm_ver "$1")
    b=$(norm_ver "$2")
    [[ "$a" == "$b" ]] && return 1
    [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -n1)" == "$a" ]]
}

# helm_index_latest INDEX_URL CHART: latest stable version of CHART in a
# Helm repository index (pre-releases excluded).
helm_index_latest() {
    # NB: stop collecting at the next chart but keep reading — exiting awk
    # early would SIGPIPE curl on large indexes (exit 23 under pipefail).
    http "$1" | awk -v c="  $2:" '
        $0 == c { f = 1; next }
        f && (/^  [^ -]/ || /^[a-z]/) { f = 0 }
        f && /^    version: / {
            v = $0
            sub(/^    version: "?/, "", v)
            sub(/"?,?$/, "", v)
            print v
        }
    ' | { grep -vE -- '-' || true; } | sort -V | tail -n1
}

check_helm_charts() {
    printf '== Helm charts ==\n'
    local k dir block chart repo pinned latest
    for k in "$REPO_ROOT"/infrastructure/*/kustomization.yaml; do
        grep -q 'helmCharts' "$k" 2>/dev/null || continue
        dir=$(basename "$(dirname "$k")")
        # Scope to the helmCharts block — other sections (secretGenerator)
        # also carry name:/version-like keys.
        block=$(sed -n '/helmCharts/,/}]/p' "$k")
        chart=$(sed -n 's/.*name: "\([^"]*\)".*/\1/p' <<<"$block" | head -n1)
        repo=$(sed -n 's/.*repo: "\([^"]*\)".*/\1/p' <<<"$block" | head -n1)
        pinned=$(sed -n 's/.*version: "\([^"]*\)".*/\1/p' <<<"$block" | head -n1)
        if [[ -z "$chart" || -z "$repo" || -z "$pinned" ]]; then
            mark_warn "$dir: could not parse helmCharts block (format changed?)"
            continue
        fi
        latest=""
        case "$repo" in
            oci://quay.io/jetstack/*)
                # Quay denies anonymous tag listing. cert-manager chart
                # versions track the app release version 1:1, so the GitHub
                # latest release is the source of truth.
                latest=$(http "https://api.github.com/repos/cert-manager/cert-manager/releases/latest" \
                    | jq -r '.tag_name // empty') || latest=""
                ;;
            *)
                latest=$(helm_index_latest "${repo%/}/index.yaml" "$chart") || latest=""
                ;;
        esac
        if [[ -z "$latest" ]]; then
            mark_warn "$dir ($chart): could not fetch latest version (pinned $pinned)"
        elif ver_lt "$pinned" "$latest"; then
            mark_update "$dir ($chart): pinned $pinned -> $latest"
        else
            mark_ok "$dir ($chart): $pinned"
        fi
    done
}

check_gateway_api() {
    printf '\n== Gateway API CRDs (Cilium) ==\n'
    local preapply="$REPO_ROOT/infrastructure/cilium/pre-apply.sh"
    local pinned tags latest_same latest_any minor any_minor
    if [[ ! -f "$preapply" ]]; then
        mark_warn "$preapply not found"
        return
    fi
    pinned=$(sed -n 's|.*gateway-api/releases/download/\(v[0-9.]*\)/.*|\1|p' "$preapply" | head -n1)
    if [[ -z "$pinned" ]]; then
        mark_warn "could not parse pinned version from $preapply"
        return
    fi
    # per_page=100: the releases list is newest-first; a small window would
    # miss the pinned minor's tags once many newer minors exist (false
    # "no stable release found").
    tags=$(http "https://api.github.com/repos/kubernetes-sigs/gateway-api/releases?per_page=100" \
        | jq -r '.[].tag_name // empty') || tags=""
    if [[ -z "$tags" ]]; then
        mark_warn "could not fetch Gateway API releases from GitHub"
        return
    fi
    # Only same-minor patches are actionable: Cilium pins the supported
    # Gateway API series, so a newer minor needs a Cilium upgrade first.
    minor=${pinned#v}; minor=${minor%.*}
    latest_same=$(grep -E "^v${minor}\.[0-9]+$" <<<"$tags" | sort -V | tail -n1 || true)
    latest_any=$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | sort -V | tail -n1 || true)
    if [[ -n "$latest_same" ]] && ver_lt "$pinned" "$latest_same"; then
        mark_update "Gateway API: pinned $pinned -> $latest_same (same v$minor series)"
    elif [[ -n "$latest_same" ]]; then
        mark_ok "Gateway API: $pinned (latest v$minor patch)"
    else
        mark_warn "no stable v$minor release found"
    fi
    any_minor=${latest_any#v}; any_minor=${any_minor%.*}
    # Mention the newer minor only when the pin is genuinely behind the
    # overall latest release.
    if [[ -n "$latest_any" ]] && ver_lt "$pinned" "$latest_any" \
        && [[ "$any_minor" != "$minor" ]]; then
        mark_info "Gateway API v$any_minor exists — needs a Cilium upgrade first (pinned Cilium supports v$minor)"
    fi
}

NODE_NAMES=() NODE_KUBELET=() NODE_OSIMAGE=() NODE_RUNTIME=()

collect_nodes() {
    local name kubelet osimage runtime
    while IFS=$'\t' read -r name kubelet osimage runtime; do
        NODE_NAMES+=("$name") NODE_KUBELET+=("$kubelet")
        NODE_OSIMAGE+=("$osimage") NODE_RUNTIME+=("$runtime")
    done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.nodeInfo.kubeletVersion}{"\t"}{.status.nodeInfo.osImage}{"\t"}{.status.nodeInfo.containerRuntimeVersion}{"\n"}{end}')
    if ((${#NODE_NAMES[@]} == 0)); then
        mark_warn "cluster returned no nodes"
    fi
}

check_fcos() {
    printf '\n== Fedora CoreOS ==\n'
    local upstream
    upstream=$(http "https://raw.githubusercontent.com/coreos/fedora-coreos-streams/main/streams/stable.json" \
        | jq -r '[.architectures.x86_64.artifacts[].release] | unique | .[]' \
        | sort -V | tail -n1) || upstream=""
    if [[ -z "$upstream" ]]; then
        mark_warn "could not fetch FCOS stable stream metadata"
        return
    fi
    local up_major=${upstream%%.*}
    mark_info "upstream stable: $upstream"
    local i ver major
    for i in "${!NODE_NAMES[@]}"; do
        if [[ "${NODE_OSIMAGE[$i]}" == *uCore* ]]; then
            mark_skip "${NODE_NAMES[$i]}: uCore-based — tracks the uCore image, not the FCOS stream"
            continue
        fi
        ver=$(grep -oE '[0-9]+\.[0-9]{8}\.[0-9]+\.[0-9]+' <<<"${NODE_OSIMAGE[$i]}" | head -n1)
        if [[ -z "$ver" ]]; then
            mark_warn "${NODE_NAMES[$i]}: could not parse FCOS version from osImage"
            continue
        fi
        major=${ver%%.*}
        if [[ "$major" != "$up_major" ]]; then
            mark_skip "${NODE_NAMES[$i]}: FCOS $major differs from upstream stable major $up_major"
            continue
        fi
        if ver_lt "$ver" "$upstream"; then
            mark_update "${NODE_NAMES[$i]}: FCOS $ver -> $upstream (zincati rolls out gradually)"
        else
            mark_ok "${NODE_NAMES[$i]}: FCOS $ver"
        fi
    done
}

# bodhi_latest_stable PKG MAJOR: latest version of PKG pushed to the Fedora
# MAJOR stable repo. NVR "kubernetes1.37-1.37.4-2.fc45" -> "1.37.4".
bodhi_latest_stable() {
    http "https://bodhi.fedoraproject.org/updates/?packages=$1&status=stable&limit=100" \
        | jq -r ".updates[] | select(.release.version == \"$2\") | .builds[0].nvr // empty" \
        | sed -E "s|^$1-||" | sed -E 's|-[^-]+\.fc[0-9]+$||' \
        | sort -V | tail -n1
}

# check_next_minor PKG MAJOR: report whether the next minor of PKG (e.g.
# kubernetes1.38 for kubernetes1.37) is packaged and stable for Fedora
# MAJOR. INFO only — minor upgrades go through the VM replacement docs.
check_next_minor() {
    local pkg=$1 major=$2
    local minor=${pkg##*1.} states
    local next_pkg="${pkg%.*}.$((minor + 1))"
    states=$(http "https://bodhi.fedoraproject.org/updates/?packages=$next_pkg&limit=100" \
        | jq -r ".updates[] | select(.release.version == \"$major\") | .status" \
        | sort -u) || states=""
    if grep -qx stable <<<"$states"; then
        mark_info "$next_pkg: stable in Fedora $major — minor upgrade possible (VM replacement: docs/)"
    elif grep -qx testing <<<"$states"; then
        mark_info "$next_pkg: in Fedora $major testing only — not yet stable"
    else
        mark_info "$next_pkg: not packaged for Fedora $major yet"
    fi
}

check_fedora_packages() {
    printf '\n== Kubernetes / CRI-O (Fedora packages) ==\n'
    # Pinned streams come from the .env.example templates (non-k8s packages
    # like nfs-utils are filtered out).
    local pkgs
    pkgs=$(sed -n 's/^K8S_PREINSTALLED_PACKAGES=//p' "$REPO_ROOT"/bootstrap/*/.env.example 2>/dev/null \
        | tr -d '"' | tr ' ' '\n' | grep -E '^(kubernetes|cri-o)1\.[0-9]+$' | sort -u) || true
    if [[ -z "$pkgs" ]]; then
        mark_warn "no kubernetes/cri-o streams found in bootstrap/*/.env.example"
        return
    fi
    local majors
    majors=$(grep -oE 'Fedora CoreOS [0-9]+' <<<"$(printf '%s\n' "${NODE_OSIMAGE[@]}")" \
        | grep -oE '[0-9]+' | sort -u) || majors=""
    local major
    major=$(head -n1 <<<"$majors")
    if [[ -z "$major" ]]; then
        mark_warn "could not determine the Fedora major from node osImages"
        return
    fi
    if [[ "$(wc -l <<<"$majors")" -gt 1 ]]; then
        mark_warn "nodes run different Fedora majors ($(tr '\n' ' ' <<<"$majors")) — comparing against $major"
    fi
    local pkg kind latest nv i
    while read -r pkg; do
        kind="kubelet"
        [[ "$pkg" == cri-o* ]] && kind="runtime"
        latest=$(bodhi_latest_stable "$pkg" "$major") || latest=""
        if [[ -z "$latest" ]]; then
            mark_warn "$pkg: no stable builds found for Fedora $major (package missing?)"
        else
            local lagging=()
            for i in "${!NODE_NAMES[@]}"; do
                if [[ "$kind" == "kubelet" ]]; then
                    nv=${NODE_KUBELET[$i]#v}
                else
                    nv=${NODE_RUNTIME[$i]#cri-o://}
                fi
                ver_lt "$nv" "$latest" && lagging+=("${NODE_NAMES[$i]} ($nv)")
            done
            if ((${#lagging[@]} > 0)); then
                mark_update "$pkg: Fedora $major stable is $latest — behind: ${lagging[*]}"
            else
                mark_ok "$pkg: nodes at $latest (Fedora $major stable)"
            fi
        fi
        check_next_minor "$pkg" "$major"
    done <<<"$pkgs"
}

check_helm_charts
check_gateway_api

if [[ "$NO_CLUSTER" == true ]]; then
    printf '\n== Cluster checks ==\n'
    mark_skip "skipped (--no-cluster)"
elif ! command -v kubectl >/dev/null 2>&1; then
    printf '\n== Cluster checks ==\n'
    mark_skip "kubectl not found"
elif ! kubectl cluster-info >/dev/null 2>&1; then
    printf '\n== Cluster checks ==\n'
    mark_warn "cannot reach the cluster — check kubectl configuration"
else
    collect_nodes
    if ((${#NODE_NAMES[@]} > 0)); then
        check_fcos
        check_fedora_packages
    fi
fi

printf '\n'
if ((UPDATES > 0)); then
    printf '%d update(s) available\n' "$UPDATES"
    exit 1
fi
printf 'All components up to date.\n'
