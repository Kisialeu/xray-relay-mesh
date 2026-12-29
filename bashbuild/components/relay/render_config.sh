#!/usr/bin/env bash
# Renders haproxy.cfg for one mesh node from an inventory.json file.
# mode tcp passthrough only - no TLS termination, no SNI routing.
# Sourced by other relay-mesh/*.sh scripts - not meant to be run directly.

render_haproxy_header() {
    local dns1="$1" dns2="$2" hold_valid="$3"
    cat << EOF
# Rendered by relay-mesh/relay/render_config.sh from inventory.json - do not edit by hand.
global
    maxconn 1000
    log stdout format raw local0

resolvers dns_resolver
    nameserver dns1 ${dns1}:53
    nameserver dns2 ${dns2}:53
    resolve_retries 3
    timeout resolve 1s
    timeout retry   1s
    hold valid ${hold_valid}
    hold obsolete 0s

defaults
    mode tcp
    log global
    timeout connect 10s
    timeout client 600s
    timeout server 600s
    option tcplog
    retries 3
EOF
}

render_haproxy_peer_block() {
    local peer_name="$1" peer_host="$2" peer_port="$3" relay_port="$4"
    cat << EOF

frontend relay_in_${peer_name}
    bind *:${relay_port}
    default_backend relay_out_${peer_name}

backend relay_out_${peer_name}
    option tcp-check
    tcp-check connect
    server ${peer_name} ${peer_host}:${peer_port} check inter 10s fall 3 rise 2 resolvers dns_resolver resolve-prefer ipv4 init-addr none
EOF
}

# Circuit inter-hop blocks (issue #19, Phase 5).
# circuit-in: frontend on self's relay port (base + self.id) accepting
# connections from the previous hop. circuit-out: backend forwarding to
# the next hop's relay port on the next hop's host.

render_haproxy_circuit_in_block() {
    local self="$1" relay_port="$2" default_target="$3"
    local tgt_name
    tgt_name="${default_target%% *}"

    cat << EOF

frontend circuit_in_${self}
    mode tcp
    bind *:${relay_port}
    timeout client 600s
    default_backend circuit_out_${tgt_name}

EOF
}

render_haproxy_circuit_out_block() {
    local target_name="$1" target_host="$2" target_port="$3"
    cat << EOF

backend circuit_out_${target_name}
    mode tcp
    option tcp-check
    tcp-check connect
    server ${target_name} ${target_host}:${target_port} check inter 10s fall 3 rise 2 resolvers dns_resolver resolve-prefer ipv4 init-addr none
    timeout server 600s
    timeout connect 10s
EOF
}

render_haproxy_stats_block() {
    local self="$1" node_port="$2" public_port="$3" token="$4" rate_period="$5" rate_requests="$6" allowed_sources="$7"
    cat << EOF

frontend stats_in_${self}
    mode http
    bind *:${public_port}
    option httplog
    stick-table type ip size 100k expire ${rate_period} store http_req_rate(${rate_period})
    http-request track-sc0 src
    http-request deny deny_status 429 if { sc_http_req_rate(0) gt ${rate_requests} }
EOF
    if [ -n "$allowed_sources" ]; then
        echo "    http-request deny deny_status 403 unless { src ${allowed_sources} }"
    fi
    cat << EOF
    http-request deny deny_status 403 unless { req.hdr(X-Stats-Token) -m str ${token} }
    http-request deny deny_status 404 unless { path -i /health /stats /online }
    default_backend stats_out_${self}

backend stats_out_${self}
    mode http
    option httpchk GET /health
    server local_stats 127.0.0.1:${node_port} check inter 10s fall 3 rise 2
EOF
}

# Prints the full haproxy.cfg for node $2, sourced from inventory file $1.
# One frontend+backend pair per peer (N-1 for a mesh of N nodes) - the node's
# own direct Xray port is never bound here, Xray owns that port directly.
render_haproxy_cfg() {
    local file="$1" self="$2"

    inv_validate "$file" || return 1
    if ! inv_node_exists "$file" "$self"; then
        error "node '$self' not found in inventory: $file"
        return 1
    fi

    render_haproxy_header "$(inv_dns1 "$file")" "$(inv_dns2 "$file")" "$(inv_hold_valid "$file")"

    local name host port relay_port
    while read -r name host port relay_port; do
        render_haproxy_peer_block "$name" "$host" "$port" "$relay_port"
    done < <(inv_peers_of "$file" "$self")

    # Circuit inter-hop (Phase 5): circuit-in frontend on self's relay port
    # (base + self.id) forwards to the next hop's relay port. Only guard and
    # middle nodes forward to another relay port; exit nodes terminate the
    # circuit at Xray (circuit-out freedom) so they get no circuit-in HAProxy
    # frontend.
    local is_guard_or_middle
    is_guard_or_middle=$(jq -r --arg n "$self" '
        (.nodes[] | select(.name == $n) | (.role // []) | index("guard") or index("middle")) // false
    ' "$file")
    if [ "$is_guard_or_middle" = "true" ]; then
        local self_relay_port default_target
        self_relay_port=$(inv_circuit_in_port "$file" "$self")
        default_target=$(inv_circuit_default_target "$file" "$self")
        if [ -n "$default_target" ]; then
            render_haproxy_circuit_in_block "$self" "$self_relay_port" "$default_target"
            # Render a circuit-out backend for every possible next hop, not
            # just the default target, so the circuit can be re-pointed at
            # any peer (issue #19 Phase 5).
            local tgt_name tgt_host tgt_port rest
            while read -r tgt_name tgt_host tgt_port; do
                [ -n "$tgt_name" ] || continue
                render_haproxy_circuit_out_block "$tgt_name" "$tgt_host" "$tgt_port"
            done < <(inv_circuit_inter_hop_targets "$file" "$self")
        fi
    fi

    if [ "$(inv_stats_expose_haproxy "$file")" = "true" ]; then
        local token allowed_sources
        token=$(inv_stats_token "$file")
        allowed_sources=$(inv_stats_allowed_sources "$file")
        if [ -z "$token" ]; then
            error "stats.expose_via_haproxy=true requires stats.token"
            return 1
        fi
        render_haproxy_stats_block \
            "$self" \
            "$(inv_stats_node_port "$file")" \
            "$(inv_stats_public_port "$file")" \
            "$token" \
            "$(inv_stats_rate_limit_period "$file")" \
            "$(inv_stats_rate_limit_requests "$file")" \
            "$allowed_sources"

    fi
}
