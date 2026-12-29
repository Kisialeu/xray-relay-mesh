#!/usr/bin/env bash
# Renders Xray config for circuit (multi-hop) relay mode (issue #19, Phase 4).
#
# A middle node accepts VLESS from the previous hop on its circuit-in port and
# forwards to the next hop via a circuit-out VLESS outbound. An exit node
# accepts on circuit-in and forwards to the internet via the existing direct
# outbound. Guard nodes only need the existing vless-in (client-facing) plus a
# circuit-out outbound to the middle.
#
# Sourced by other relay-mesh/*.sh scripts - not meant to be run directly.

# Renders a circuit-enabled Xray config.json for node $2 from inventory $1.
# $3 is the next hop's host:port (for circuit-out). If empty, circuit-out uses
# freedom (direct to internet) - used by exit nodes.
# $4 is the circuit-in port (relay port this node listens on for the previous hop).
render_xray_config_json_circuit() {
    local file="$1" node="$2" next_hop="$3" circuit_in_port="$4"
    local port priv sni short_id dns1 dns2 users_json dns1_cidr
    local next_host next_port

    port=$(inv_node_field "$file" "$node" direct_port)
    priv=$(inv_xray_private_key "$file")
    sni=$(inv_xray_sni "$file")
    short_id=$(inv_xray_short_id "$file")
    dns1=$(inv_xray_dns1 "$file")
    dns2=$(inv_xray_dns2 "$file")
    users_json=$(inv_xray_users_json "$file")
    dns1_cidr="${dns1}/32"

    local clients_json
    clients_json=$(jq -c '[.[] | {id: .uuid, email: .email, flow: "xtls-rprx-vision", level: 0}]' <<< "$users_json")

    # Parse next_hop into host and port.
    next_host=""
    next_port=""
    if [ -n "$next_hop" ]; then
        next_host="${next_hop%%:*}"
        next_port="${next_hop##*:}"
    fi

    # Build circuit-out outbound: VLESS to next hop, or freedom (direct) for exit.
    local circuit_out_json
    if [ -n "$next_host" ] && [ -n "$next_port" ]; then
        circuit_out_json=$(jq -n \
            --argjson port "$next_port" \
            --arg host "$next_host" \
            --arg private_key "$priv" \
            --arg sni "$sni" \
            --arg short_id "$short_id" \
            '{
                "protocol": "vless",
                "tag": "circuit-out",
                "settings": {
                    "vnext": [
                        {
                            "address": $host,
                            "port": $port,
                            "users": [
                                {
                                    "id": $private_key,
                                    "encryption": "none",
                                    "flow": "xtls-rprx-vision"
                                }
                            ]
                        }
                    ]
                },
                "streamSettings": {
                    "network": "tcp",
                    "security": "reality",
                    "realitySettings": {
                        "show": false,
                        "dest": "127.0.0.1:4431",
                        "serverNames": [$sni],
                        "privateKey": $private_key,
                        "shortIds": [$short_id, "a1b2c3d4e5f60718", "deadbeef12345678", "0101010101010101"],
                        "minClientVer": "0.0.0",
                        "maxTimeDiff": 60000,
                        "padding": true
                    },
                    "sockopt": {
                        "tcpFastOpen": true,
                        "tcpKeepAliveIdle": 30,
                        "tcpKeepAliveInterval": 30,
                        "tcpUserTimeout": 10000,
                        "tcpcongestion": "bbr"
                    }
                }
            }')
    else
        circuit_out_json=$(jq -n '{
            "protocol": "freedom",
            "tag": "circuit-out",
            "streamSettings": {
                "sockopt": {
                    "tcpFastOpen": true,
                    "tcpcongestion": "bbr"
                }
            }
        }')
    fi

    # Build circuit-in inbound: VLESS on the circuit-in port (relay port).
    local circuit_in_json
    if [ -n "$circuit_in_port" ]; then
        circuit_in_json=$(jq -n \
            --argjson port "$circuit_in_port" \
            --argjson clients "$clients_json" \
            --arg private_key "$priv" \
            --arg sni "$sni" \
            --arg short_id "$short_id" \
            '{
                "port": $port,
                "protocol": "vless",
                "tag": "circuit-in",
                "settings": {
                    "clients": $clients,
                    "decryption": "none"
                },
                "streamSettings": {
                    "network": "tcp",
                    "security": "reality",
                    "realitySettings": {
                        "show": false,
                        "dest": "127.0.0.1:4431",
                        "serverNames": [$sni],
                        "privateKey": $private_key,
                        "shortIds": [$short_id, "a1b2c3d4e5f60718", "deadbeef12345678", "0101010101010101"],
                        "minClientVer": "0.0.0",
                        "maxTimeDiff": 60000,
                        "padding": true
                    },
                    "sockopt": {
                        "tcpFastOpen": true,
                        "tcpKeepAliveIdle": 30,
                        "tcpKeepAliveInterval": 30,
                        "tcpUserTimeout": 10000,
                        "tcpcongestion": "bbr"
                    }
                },
                "sniffing": {
                    "enabled": true,
                    "destOverride": ["http", "tls", "quic"],
                    "routeOnly": true
                }
            }')
    else
        circuit_in_json="null"
    fi

    jq -n \
        --argjson port "$port" \
        --argjson clients "$clients_json" \
        --arg private_key "$priv" \
        --arg sni "$sni" \
        --arg short_id "$short_id" \
        --arg dns1 "$dns1" \
        --arg dns2 "$dns2" \
        --arg xray_dns1_cidr "$dns1_cidr" \
        --argjson circuit_in "$circuit_in_json" \
        --argjson circuit_out "$circuit_out_json" \
        '{
          "log": {
            "loglevel": "warning",
            "access": "/var/log/xray/access.log",
            "error": "/var/log/xray/error.log"
          },
          "api": {
            "tag": "api",
            "services": ["StatsService", "HandlerService"]
          },
          "dns": {
            "tag": "dns-out",
            "servers": [
              {"address": $dns1, "port": 53},
              {"address": $dns2, "port": 53}
            ],
            "queryStrategy": "UseIPv4",
            "disableFallback": true,
            "disableCache": false
          },
          "policy": {
            "levels": {
              "0": {
                "handshake": 4,
                "connIdle": 300,
                "uplinkOnly": 2,
                "downlinkOnly": 2,
                "bufferSize": 8176,
                "statsUserUplink": true,
                "statsUserDownlink": true,
                "statsUserOnline": true
              }
            },
            "system": {
              "statsInboundUplink": true,
              "statsInboundDownlink": true,
              "statsOutboundUplink": true,
              "statsOutboundDownlink": true
            }
          },
          "stats": {},
          "inbounds": [
            {
              "listen": "127.0.0.1",
              "port": 4431,
              "protocol": "dokodemo-door",
              "tag": "reality-dest",
              "settings": {
                "address": $sni,
                "port": 443,
                "network": "tcp"
              },
              "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": false
              }
            },
            {
              "port": $port,
              "protocol": "vless",
              "tag": "vless-in",
              "settings": {
                "clients": $clients,
                "decryption": "none"
              },
              "streamSettings": {
                "network": "tcp",
                "security": "reality",
                "realitySettings": {
                  "show": false,
                  "dest": "127.0.0.1:4431",
                  "serverNames": [$sni],
                  "privateKey": $private_key,
                  "shortIds": [$short_id, "a1b2c3d4e5f60718", "deadbeef12345678", "0101010101010101"],
                  "minClientVer": "0.0.0",
                  "maxTimeDiff": 60000,
                  "padding": true,
                  "spiderX": "/",
                  "limitFallbackUpload": {"capacity": 10000, "rate": 1000},
                  "limitFallbackDownload": {"capacity": 10000, "rate": 1000}
                },
                "sockopt": {
                  "tcpFastOpen": true,
                  "tcpKeepAliveIdle": 30,
                  "tcpKeepAliveInterval": 30,
                  "tcpUserTimeout": 10000,
                  "tcpcongestion": "bbr"
                }
              },
              "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": true
              }
            },
            ($circuit_in | if . == null then empty else . end),
            {
              "listen": "127.0.0.1",
              "port": 10085,
              "protocol": "dokodemo-door",
              "settings": {"address": "127.0.0.1"},
              "tag": "api-in"
            }
          ],
          "outbounds": [
            {
              "protocol": "socks",
              "tag": "warp",
              "settings": {
                "address": "warp",
                "port": 1080
              },
              "streamSettings": {
                "sockopt": {
                  "tcpFastOpen": true,
                  "tcpKeepAliveIdle": 30,
                  "tcpKeepAliveInterval": 30,
                  "tcpUserTimeout": 10000,
                  "tcpcongestion": "bbr"
                }
              }
            },
            {
              "protocol": "freedom",
              "tag": "direct",
              "streamSettings": {
                "sockopt": {
                  "tcpFastOpen": true,
                  "tcpKeepAliveInterval": 30,
                  "tcpcongestion": "bbr",
                  "tcpUserTimeout": 10000,
                  "domainStrategy": "UseIPv4",
                  "mark": 0
                }
              }
            },
            {
              "protocol": "freedom",
              "tag": "block",
              "settings": {
                "firewall": [
                  {"action": "block", "reply": {"type": "http"}}
                ]
              }
            },
            $circuit_out
          ],
          "routing": {
            "domainStrategy": "IPIfNonMatch",
            "domainMatcher": "mph",
            "rules": [
              {"type": "field", "inboundTag": ["api-in"], "outboundTag": "api"},
              {"type": "field", "inboundTag": ["dns-out"], "ip": [$xray_dns1_cidr], "outboundTag": "direct"},
              {"type": "field", "inboundTag": ["dns-out"], "outboundTag": "warp"},
              {"type": "field", "inboundTag": ["reality-dest"], "domain": [$sni], "outboundTag": "direct"},
              {"type": "field", "inboundTag": ["reality-dest"], "outboundTag": "block"},
              {"type": "field", "ip": ["2000::/3", "fc00::/7", "fe80::/10", "::1/128"], "outboundTag": "block"},
              {"type": "field", "ip": [$xray_dns1_cidr], "outboundTag": "direct"},
              {"type": "field", "ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16"], "outboundTag": "block"},
              {"type": "field", "protocol": ["bittorrent"], "network": "tcp,udp", "outboundTag": "block"},
              {"type": "field", "ip": ["geoip:ru"], "outboundTag": "warp"},
              {"type": "field", "domain": ["geosite:category-gov-ru"], "outboundTag": "warp"},
              {"type": "field", "inboundTag": ["vless-in"], "outboundTag": "direct"},
              {"type": "field", "inboundTag": ["circuit-in"], "outboundTag": "circuit-out"}
            ]
          }
        }'
}
