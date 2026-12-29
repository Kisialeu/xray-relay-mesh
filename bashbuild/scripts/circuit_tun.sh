#!/usr/bin/env bash
# Client-side TUN agent config generator (issue #19, Phase 7).
#
# mesh.sh circuit tun [--output DIR]
#
# Reads <output>/circuit.json (written by `mesh.sh circuit build`), renders a
# sing-box config that creates a TUN interface and routes all system traffic
# through the circuit's guard hop using VLESS/Reality (Option A). The guard's
# HAProxy circuit_in frontend forwards the TCP stream to the next hop; the exit
# node's Xray circuit-in terminates VLESS and sends traffic to the internet.
#
# Env:
#   CIRCUIT_TUN_UUID       VLESS user uuid to authenticate with (default: first xray user)
#   CIRCUIT_TUN_EMAIL      pick the uuid of this user email instead of the first user
#   CIRCUIT_TUN_INTERFACE  TUN interface name (default: tun0)
#   CIRCUIT_TUN_ADDRESS    TUN address (default: 10.99.0.1/30)
#   CIRCUIT_TUN_FINGERPRINT uTLS fingerprint (default: firefox)
#   CIRCUIT_TUN_RUN=1      exec `sing-box run -c <config>` after rendering
#
# Sourced by mesh.sh - not meant to be run directly.

set -uo pipefail

CIRCUIT_TUN_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "$CIRCUIT_TUN_SCRIPT_DIR/../lib/common.sh"
# shellcheck source=../lib/inventory.sh
source "$CIRCUIT_TUN_SCRIPT_DIR/../lib/inventory.sh"

# First xray user's uuid from the inventory, or the uuid of the exact email
# when $2 is given.
circuit_tun_pick_uuid() {
    local inventory="$1" email="${2:-}"
    if [ -n "$email" ]; then
        jq -r --arg e "$email" '.xray.users[]? | select(.email == $e) | .uuid' "$inventory" | head -n 1
    else
        jq -r '.xray.users[0]?.uuid // empty' "$inventory" | head -n 1
    fi
}

# Render the sing-box config (JSON on stdout) for circuit $2.
# $3 = user uuid, $4 = TUN interface name, $5 = TUN address.
circuit_tun_render_config() {
    local inventory="$1" circuit_json="$2" uuid="$3" iface="${4:-tun0}" address="${5:-10.99.0.1/30}"
    local guard_host guard_port sni pubkey short_id fp

    [ -f "$circuit_json" ] || {
        error "circuit.json not found: $circuit_json (run 'mesh.sh circuit build' first)"
        return 1
    }

    guard_host=$(jq -r '.hops[] | select(.role == "guard") | .host' "$circuit_json" 2>/dev/null | head -n 1)
    guard_port=$(jq -r '.hops[] | select(.role == "guard") | .relay_port' "$circuit_json" 2>/dev/null | head -n 1)
    if [ -z "$guard_host" ] || [ -z "$guard_port" ]; then
        error "circuit has no guard hop: $circuit_json"
        return 1
    fi
    if [ -z "$uuid" ]; then
        error "no user uuid available (set CIRCUIT_TUN_UUID or add xray.users to inventory)"
        return 1
    fi

    sni=$(inv_xray_sni "$inventory")
    pubkey=$(inv_xray_public_key "$inventory")
    short_id=$(inv_xray_short_id "$inventory")
    fp="${CIRCUIT_TUN_FINGERPRINT:-firefox}"
    if [ -z "$pubkey" ]; then
        error "inventory xray.reality.public_key is empty - cannot build Reality client config"
        return 1
    fi

    jq -n \
        --arg iface "$iface" \
        --arg address "$address" \
        --arg host "$guard_host" \
        --argjson port "$guard_port" \
        --arg uuid "$uuid" \
        --arg sni "$sni" \
        --arg pubkey "$pubkey" \
        --arg short_id "$short_id" \
        --arg fp "$fp" \
        '{
          log: {level: "info"},
          dns: {
            servers: [
              {tag: "proxy", address: "1.1.1.1", detour: "guard"}
            ],
            final: "proxy"
          },
          inbounds: [
            {
              type: "tun",
              tag: "tun-in",
              interface_name: $iface,
              address: [$address],
              auto_route: true,
              strict_route: true,
              stack: "system"
            }
          ],
          outbounds: [
            {
              type: "vless",
              tag: "guard",
              server: $host,
              server_port: $port,
              uuid: $uuid,
              flow: "xtls-rprx-vision",
              packet_encoding: "xudp",
              tls: {
                enabled: true,
                server_name: $sni,
                utls: {enabled: true, fingerprint: $fp},
                reality: {enabled: true, public_key: $pubkey, short_id: $short_id}
              }
            }
          ],
          route: {
            auto_detect_interface: true,
            final: "guard"
          }
        }'
}

# Render <output>/tun-config.json from <output>/circuit.json and print its
# path. With CIRCUIT_TUN_RUN=1, exec `sing-box run -c <config>` afterwards
# (needs root: /dev/net/tun and route changes).
circuit_tun() {
    local inventory="$1" output="$2"
    local circuit_json config_json uuid iface address guard_host guard_port

    inv_validate "$inventory" || return 1

    mkdir -p "$output"

    circuit_json="$output/circuit.json"
    config_json="$output/tun-config.json"
    iface="${CIRCUIT_TUN_INTERFACE:-tun0}"
    address="${CIRCUIT_TUN_ADDRESS:-10.99.0.1/30}"
    uuid="${CIRCUIT_TUN_UUID:-$(circuit_tun_pick_uuid "$inventory" "${CIRCUIT_TUN_EMAIL:-}")}"

    if ! circuit_tun_render_config "$inventory" "$circuit_json" "$uuid" "$iface" "$address" > "$config_json"; then
        rm -f "$config_json"
        return 1
    fi
    chmod 0600 "$config_json"

    guard_host=$(jq -r '.hops[] | select(.role == "guard") | .host' "$circuit_json" | head -n 1)
    guard_port=$(jq -r '.hops[] | select(.role == "guard") | .relay_port' "$circuit_json" | head -n 1)
    success "TUN config written: $config_json (guard ${guard_host}:${guard_port}, interface ${iface})"

    if [ "${CIRCUIT_TUN_RUN:-0}" = "1" ]; then
        if ! command -v sing-box >/dev/null 2>&1; then
            error "sing-box not found in PATH; install it or run config manually: sing-box run -c $config_json"
            return 1
        fi
        info "starting sing-box with $config_json"
        exec sing-box run -c "$config_json"
    fi

    printf '%s\n' "$config_json"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    error "circuit_tun.sh is sourced by mesh.sh, not run directly"
    exit 1
fi
