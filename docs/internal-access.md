# Internal web apps over the VPN

Goal: a connected client opens `http://info.home.internal` and reaches a web
app on a private network that is not reachable from the public internet.

The stack is a proxy mesh, not a layer-3 VPN: traffic reaches the app only
when the client sends it through an Xray or Hysteria2 outbound. The generated
sing-box subscription profile already sends all DNS through the proxy to the
node's AdGuard Home, so server-side name resolution and routing are enough for
those clients.

## What the `xray.internal` block configures

`xray.internal` in inventory.json is mesh-wide and opt-in:

```json
"xray": {
  "internal": {
    "enabled": true,
    "zone": "home.internal",
    "dns_ip": "172.29.0.11",
    "records": [
      {"name": "info.home.internal", "ip": "10.20.0.5"}
    ],
    "networks": ["10.20.0.0/24"]
  }
}
```

| Field | Required | Meaning |
|---|---|---|
| `enabled` | yes | Must be `true` to render anything; omitted/false keeps the stack unchanged |
| `zone` | yes | Internal DNS zone, e.g. `home.internal`; every record must be inside it |
| `dns_ip` | no | Fixed `xray-net` address for the resolver, default `172.29.0.11`; must be in `172.29.0.0/24` and not `172.29.0.10` (AdGuard Home) |
| `records` | no | Static A records: `{"name": "<fqdn>", "ip": "<ipv4>"}` |
| `networks` | no | IPv4 CIDRs Xray routes `direct` before its RFC1918 block rule |

Optional image override: `images.internal_dns` (default `coredns/coredns:1.12.0`).

## Rendered behavior

- Compose service `internal-dns` (CoreDNS) runs on every node, only in the
  `internal-dns` profile (`COMPOSE_PROFILES`), on `xray-net` at `dns_ip`.
  Its port is never published on the host. `./internal-dns/Corefile` is
  authoritative for `zone` and serves the `records`; unknown names in the zone
  are forwarded to public DNS.
- AdGuard Home adds one upstream for that zone, `[/<zone>/]<dns_ip>`, plus an
  exception rule `@@||<zone>^` so filterlists never block it. AdGuard Home
  forwards only the internal zone to CoreDNS.
- Xray routing inserts one `direct` rule for `networks` immediately before the
  RFC1918/IPv6 private block rules. Other private ranges stay blocked.
- `deploy.sh` starts `internal-dns` when enabled, removes it when disabled, and
  verifies it is running; rollback restores the previous profile from `.env`.

Xray resolves domains through `xray.dns.dns1` (AdGuard Home), so both client
requests sent by domain and node-side resolution use the same internal records.

## Client requirements

1. Deploy with `./mesh.sh deploy xray --node NAME` (or `all`). Regenerating
   subscriptions is not required; the sing-box profile DNS path does not change.
2. The node that terminates the client's outbound must be able to route to the
   app network: a LAN interface, a WireGuard route, etc. Xray runs on the
   Docker bridge and leaves through the host, so the host routing table and
   firewall must allow it. If only one node can reach the app, connect through
   that node's outbound (or a relay link whose destination is that node).
3. Use a name that resolves through the node AdGuard Home:
   - sing-box profile (`sub.singbox.json`): works without client changes.
   - INCY profile (`sub.incy.json`): uses public remote DNS
     `94.140.14.14` and does not see the node-local zone. For INCY, create a
     public A record for the internal name pointing at the private IP in your
     own DNS zone, or accept that INCY users cannot resolve internal names.
   - Avoid `.local`: it is reserved for mDNS and macOS/iOS/Chrome can resolve
     it without your DNS server. Prefer `.internal` or a subdomain of a domain
     you own.
4. TLS: traffic inside VLESS/Reality or Hysteria2 is already encrypted, so
   plain HTTP is acceptable. HTTPS for the internal name requires an internal
   CA certificate trusted on client devices; Let's Encrypt cannot issue a
   certificate for a private name.

Any authenticated VPN user can reach the allowed `networks`; there is no
per-user filtering in this configuration.
