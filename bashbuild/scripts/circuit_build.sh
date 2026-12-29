#!/usr/bin/env bash
# Client-side circuit builder (issue #19, Phases 1-3).
#
# mesh.sh circuit build [--inventory PATH] [--output DIR]
#
# Downloads the signed circuit catalog from the directory node, verifies the
# operator signature, randomly selects one Guard, one Middle, and one Exit node
# matching their roles, generates a circuit_id, and writes the circuit
# description to <output>/circuit.json (default: var/circuit/<circuit_id>/).
#
# This is Option A from the issue (Xray-native chaining): each hop is a
# separate VLESS/Reality tunnel. The client only needs to know the chain and
# the per-hop relay ports; encryption is handled by Xray/VLESS+Reality on each
# node. No dedicated onion-relay service is introduced.
#
# Sourced by mesh.sh - not meant to be run directly.

set -uo pipefail

CIRCUIT_BUILD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "$CIRCUIT_BUILD_DIR/../lib/common.sh"
# shellcheck source=../lib/inventory.sh
source "$CIRCUIT_BUILD_DIR/../lib/inventory.sh"

# Default output root for built circuits.
: "${CIRCUIT_VAR_DIR:=$MESH_DIR/var/circuit}"

# Fetch the signed catalog from the directory node's stats API.
# Returns the JSON body on stdout.
circuit_fetch_catalog() {
    local inventory="$1"
    local dir_name dir_host dir_port token url

    dir_name=$(inv_directory_nodes "$inventory")
    [ -n "$dir_name" ] || { error "no directory node (is_directory=true) found in inventory: $inventory"; return 1; }

    dir_host=$(inv_node_field "$inventory" "$dir_name" host)
    dir_port=$(inv_stats_public_port "$inventory")
    token=$(inv_stats_token "$inventory")

    # Prefer the HAProxy public endpoint; fall back to the node port.
    url="http://${dir_host}:${dir_port}/api/circuit/catalog"
    if ! curl -fsS -m 10 -H "X-Stats-Token: ${token}" "$url" 2>/dev/null; then
        url="http://${dir_host}:$(inv_stats_node_port "$inventory")/api/circuit/catalog"
        curl -fsS -m 10 -H "X-Stats-Token: ${token}" "$url" || {
            error "failed to fetch circuit catalog from directory node $dir_name ($dir_host)"
            return 1
        }
    fi
}

# Verify the HMAC-SHA256 signature on the catalog document.
# Reads the catalog JSON from stdin, prints the verified document (without
# signature fields) to stdout.
circuit_verify_catalog() {
    local inventory="$1" token catalog canonical expected actual
    token=$(inv_stats_token "$inventory")
    catalog="$(cat)"
    canonical=$(printf '%s' "$catalog" | jq -c 'del(.signature, .signature_algorithm) | with_entries(.key as $k | .key = $k) | to_entries | sort_by(.key) | from_entries' 2>/dev/null) || {
        error "catalog is not valid JSON"; return 1;
    }
    expected=$(printf '%s' "$catalog" | jq -r '.signature // empty' 2>/dev/null)
    [ -n "$expected" ] || { error "catalog has no signature"; return 1; }
    actual=$(printf '%s' "$canonical" | openssl dgst -sha256 -hmac "$token" -binary 2>/dev/null | base64 | tr -d '\n') || {
        error "failed to compute catalog signature"; return 1;
    }
    if [ "$actual" != "$expected" ]; then
        error "catalog signature verification failed - operator key mismatch or tampered catalog"
        return 1
    fi
    printf '%s' "$canonical"
}

# Select one node for a role from the verified catalog JSON (stdin).
# Prints the selected node's JSON object to stdout.
circuit_select_node() {
    local role="$1" selection="$2" circuit_id="$3"
    local nodes count idx
    nodes=$(cat)
    count=$(printf '%s' "$nodes" | jq -r --arg r "$role" '[.nodes[] | select(.roles | index($r) and .online == true)] | length')
    [ "$count" -gt 0 ] || { error "no online nodes with role '$role' in catalog"; return 1; }

    case "$selection" in
        random)
            idx=$(( RANDOM % count ))
            ;;
        round_robin)
            idx=$(( circuit_id % count ))
            ;;
        latency)
            # Placeholder: fall back to random until latency probing is added.
            idx=$(( RANDOM % count ))
            ;;
        *)
            error "unknown circuit selection policy: $selection"; return 1 ;;
    esac

    printf '%s' "$nodes" | jq -c --arg r "$role" --argjson idx "$idx" '
        [.nodes[] | select(.roles | index($r) and .online == true)]
        | .[$idx]
    '
}

# Build a 3-hop circuit: Guard -> Middle -> Exit.
# Writes circuit.json to the output directory and prints its path.
circuit_build() {
    local inventory="$1" output="$2"
    local catalog_json verified guard middle exit circuit_id
    local guard_sel mid_sel exit_sel length rotation

    inv_validate "$inventory" || return 1

    length=$(inv_circuit_length "$inventory")
    rotation=$(inv_circuit_rotation_seconds "$inventory")
    guard_sel=$(inv_circuit_guard_selection "$inventory")
    mid_sel=$(inv_circuit_middle_selection "$inventory")
    exit_sel=$(inv_circuit_exit_selection "$inventory")

    # Directory node must exist to serve the catalog.
    local dir_name
    dir_name=$(inv_directory_nodes "$inventory")
    [ -n "$dir_name" ] || { error "no directory node configured (is_directory=true)"; return 1; }

    # Need at least one node per role.
    local need_guard need_middle need_exit
    need_guard=$(inv_circuit_guard_nodes "$inventory" | grep -c . || true)
    need_middle=$(inv_circuit_middle_nodes "$inventory" | grep -c . || true)
    need_exit=$(inv_circuit_exit_nodes "$inventory" | grep -c . || true)
    [ "$need_guard" -ge 1 ] || { error "no guard role nodes in inventory"; return 1; }
    [ "$need_middle" -ge 1 ] || { error "no middle role nodes in inventory"; return 1; }
    [ "$need_exit" -ge 1 ] || { error "no exit role nodes in inventory"; return 1; }

    # Fetch and verify the signed catalog.
    catalog_json=$(circuit_fetch_catalog "$inventory") || return 1
    verified=$(printf '%s' "$catalog_json" | circuit_verify_catalog "$inventory") || return 1

    # Generate a unique circuit id (numeric part used for round_robin selection).
    circuit_id="circ-$(date -u '+%Y%m%dT%H%M%SZ')-$$-$RANDOM"
    local circuit_id_num
    circuit_id_num=$$  # simple numeric seed for round_robin

    # Select one node per role.
    guard=$(printf '%s' "$verified" | circuit_select_node guard "$guard_sel" "$circuit_id_num") || return 1
    middle=$(printf '%s' "$verified" | circuit_select_node middle "$mid_sel" "$circuit_id_num") || return 1
    exit=$(printf '%s' "$verified" | circuit_select_node exit "$exit_sel" "$circuit_id_num") || return 1

    # Ensure distinct hops.
    local g_name m_name e_name
    g_name=$(printf '%s' "$guard" | jq -r '.name')
    m_name=$(printf '%s' "$middle" | jq -r '.name')
    e_name=$(printf '%s' "$exit" | jq -r '.name')
    [ "$g_name" != "$m_name" ] || { error "guard and middle must be distinct nodes"; return 1; }
    [ "$m_name" != "$e_name" ] || { error "middle and exit must be distinct nodes"; return 1; }
    [ "$g_name" != "$e_name" ] || { error "guard and exit must be distinct nodes"; return 1; }

    # Relay port to reach each hop = relay_port_base + node.id (same on every node).
    local base g_port m_port e_port
    base=$(inv_relay_port_base "$inventory")
    g_port=$(( base + $(printf '%s' "$guard" | jq -r '.id') ))
    m_port=$(( base + $(printf '%s' "$middle" | jq -r '.id') ))
    e_port=$(( base + $(printf '%s' "$exit" | jq -r '.id') ))

    mkdir -p "$output"
    chmod 0700 "$output"

    jq -n \
        --arg circuit_id "$circuit_id" \
        --argjson length "$length" \
        --argjson rotation "$rotation" \
        --arg guard_sel "$guard_sel" \
        --arg mid_sel "$mid_sel" \
        --arg exit_sel "$exit_sel" \
        --argjson guard "$guard" \
        --argjson middle "$middle" \
        --argjson exit "$exit" \
        --argjson g_port "$g_port" \
        --argjson m_port "$m_port" \
        --argjson e_port "$e_port" \
        '{
            circuit_id: $circuit_id,
            length: $length,
            rotation_seconds: $rotation,
            guard_selection: $guard_sel,
            middle_selection: $mid_sel,
            exit_selection: $exit_sel,
            built_at: (now | todate),
            hops: [
                {role: "guard",  name: $guard.name,  host: $guard.host,  direct_port: $guard.direct_port,  relay_port: $g_port,  circuit_key: $guard.circuit_key,  is_directory: $guard.is_directory},
                {role: "middle", name: $middle.name, host: $middle.host, direct_port: $middle.direct_port, relay_port: $m_port, circuit_key: $middle.circuit_key, is_directory: $middle.is_directory},
                {role: "exit",   name: $exit.name,   host: $exit.host,   direct_port: $exit.direct_port,   relay_port: $e_port,  circuit_key: $exit.circuit_key,   is_directory: $exit.is_directory}
            ],
            path: "client -> guard -> middle -> exit -> internet"
        }' > "$output/circuit.json"

    chmod 0600 "$output/circuit.json"
    success "circuit $circuit_id built: $g_name -> $m_name -> $e_name (output: $output/circuit.json)"
    printf '%s\n' "$output/circuit.json"
}

# Rotate the circuit: rebuild circuit.json if rotation_seconds has elapsed
# since the last build. Reuses circuit_build() for the actual construction.
# Prints the new circuit path on rotation, or the existing path if not due.
circuit_rotate() {
    local inventory="$1" output="$2"
    local circuit_json built_at rotation now elapsed

    circuit_json="$output/circuit.json"
    [ -f "$circuit_json" ] || {
        info "no existing circuit at $circuit_json; building fresh"
        circuit_build "$inventory" "$output"
        return $?
    }

    rotation=$(inv_circuit_rotation_seconds "$inventory")
    built_at=$(jq -r '.built_at // empty' "$circuit_json")
    [ -n "$built_at" ] || {
        warn "circuit.json missing built_at; rebuilding"
        circuit_build "$inventory" "$output"
        return $?
    }

    now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    elapsed=$(( $(date -u -d "$now" '+%s') - $(date -u -d "$built_at" '+%s') ))
    if [ "$elapsed" -lt "$rotation" ]; then
        local remaining
        remaining=$(( rotation - elapsed ))
        info "circuit not due for rotation: ${remaining}s remaining (rotation every ${rotation}s)"
        printf '%s\n' "$circuit_json"
        return 0
    fi

    info "circuit rotation due (${elapsed}s elapsed >= ${rotation}s rotation interval); rebuilding"
    circuit_build "$inventory" "$output"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    error "circuit_build.sh is sourced by mesh.sh, not run directly"
    exit 1
fi
