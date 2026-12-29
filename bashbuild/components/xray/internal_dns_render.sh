#!/usr/bin/env bash
# Renders the internal-dns CoreDNS Corefile from inventory xray.internal.
# Served on xray-net only (no host port); AdGuard Home forwards just the
# internal zone to it via "[/zone/]dns_ip". Sourced by the Xray component
# scripts - not meant to be run directly.

render_internal_dns_corefile() {
    local file="$1" zone records_json
    zone=$(inv_xray_internal_zone "$file")
    records_json=$(inv_xray_internal_records_json "$file")

    cat << EOF
${zone} {
    bind 0.0.0.0
    hosts {
EOF
    jq -r '.[] | "        \(.ip) \(.name)"' <<< "$records_json"
    cat << EOF
        fallthrough
    }
    forward . 1.1.1.1 1.0.0.1
    errors
}
EOF
}
