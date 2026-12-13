#!/usr/bin/env bash
# Clears the deploy transaction metadata from the active deployment
# directories on one node or on every inventory node:
#   <deploy-dir>/.mesh-manifest  (last promoted file list)
#   <deploy-dir>/.deploy.lock    (leftover deploy lock)
#
# Why: deploy compares the local stage manifest with the remote manifest and
# skips promotion when they match, so a manifest that no longer reflects the
# files on disk (or a lock left behind by a failed run) silently prevents a
# redeploy. Removing both forces the next deploy to promote every managed
# file again.
#
# Backups (.backups) and staging (.staging) directories are intentionally
# left untouched: .backups contains the data used by rollback.
#
# Usage:
#   infrastructure/host/clear_state.sh <node_name|all> [inventory.json] [--dry-run] [--yes]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../../bashbuild/lib/common.sh"
source "$SCRIPT_DIR/../../bashbuild/lib/inventory.sh"

usage() {
    echo "Usage: $0 <node_name|all> [inventory.json] [--dry-run] [--yes]" >&2
    exit 1
}

[ $# -ge 1 ] || usage

NODE="$1"
shift
INVENTORY="$MESH_DIR/configs/inventory.json"
DRY_RUN=0
ASSUME_YES=0

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --yes) ASSUME_YES=1 ;;
        -*) usage ;;
        *) [ -n "$arg" ] && INVENTORY="$arg" ;;
    esac
done

mesh_check_local_deps
inv_validate "$INVENTORY" || exit 1

if [ "$NODE" = all ]; then
    NODES=()
    while IFS= read -r name; do
        [ -n "$name" ] && NODES+=("$name")
    done < <(inv_node_names "$INVENTORY")
    [ "${#NODES[@]}" -gt 0 ] || { error "no nodes in inventory: $INVENTORY"; exit 1; }
else
    inv_node_exists "$INVENTORY" "$NODE" \
        || { error "node '$NODE' not found in inventory: $INVENTORY"; exit 1; }
    NODES=("$NODE")
fi

XRAY_DIR="${XRAY_DEPLOY_DIR:-/opt/xray-node}"
RELAY_DIR="${RELAY_DEPLOY_DIR:-/opt/relay-node}"
STATS_DIR="${STATS_DEPLOY_DIR:-/opt/xray-stats}"
WEB_DIR="${WEB_DEPLOY_DIR:-/opt/xray-web}"
CADDY_DIR="${CADDY_DEPLOY_DIR:-$(inv_subs_caddy_deploy_dir "$INVENTORY")}"
SUBS_DIR="$(inv_subs_content_deploy_dir "$INVENTORY")"

DIRS=("$XRAY_DIR" "$RELAY_DIR" "$STATS_DIR" "$WEB_DIR" "$CADDY_DIR" "$SUBS_DIR")
for dir in "${DIRS[@]}"; do
    mesh_validate_deploy_dir "$dir" || exit 1
done

echo "Inventory: $INVENTORY"
echo "Nodes:     ${NODES[*]}"
echo "Clearing:  .mesh-manifest, .deploy.lock in"
printf '  - %s\n' "${DIRS[@]}"
echo "Keeping:   .backups (rollback data) and .staging"
echo ""

if [ "$DRY_RUN" -eq 1 ]; then
    mode=check
else
    mode=remove
    if [ "$ASSUME_YES" -ne 1 ]; then
        echo "The next deploy will promote every managed file again."
        read -r -p "Type 'clear' to confirm: " confirmation
        [ "$confirmation" = clear ] || { echo "Aborted."; exit 0; }
    fi
fi

rc=0
for node in "${NODES[@]}"; do
    mesh_resolve_ssh "$INVENTORY" "$node"
    host="$(inv_node_field "$INVENTORY" "$node" host)"
    info "$node ($host): clearing deploy metadata"
    if remote_bash "$host" "$mode" "${DIRS[@]}" <<'REMOTE'; then
set -uo pipefail
mode=$1
shift
rc=0
found=0
for dir in "$@"; do
    [ -d "$dir" ] || continue
    for path in "$dir/.mesh-manifest" "$dir/.deploy.lock"; do
        sudo test -e "$path" || continue
        found=1
        if [ "$mode" = remove ]; then
            if sudo rm -rf -- "$path"; then
                printf 'removed %s\n' "$path"
            else
                printf 'FAILED %s\n' "$path" >&2
                rc=1
            fi
        else
            printf 'would remove %s\n' "$path"
        fi
    done
done
[ "$found" -eq 1 ] || printf 'nothing to clear\n'
exit "$rc"
REMOTE
        success "$node ($host): deploy metadata cleared"
    else
        error "$node ($host): failed to clear deploy metadata"
        rc=1
    fi
done

if [ "$rc" -eq 0 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "Dry run: no remote changes made."
    else
        echo "Next: run ./mesh.sh deploy all (or the affected component) to re-promote."
    fi
fi
exit "$rc"
