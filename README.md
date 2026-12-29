# Xray Relay Mesh - VLESS/Reality over TCP and Hysteria2 over UDP/QUIC

`relay-mesh` is an inventory-driven deployment framework for a small
multi-node proxy mesh. Each node runs Xray VLESS/Reality, can optionally run
Hysteria2, and receives HAProxy listeners for reaching its peers. A separate
Caddy service publishes per-user subscriptions, optionally behind CloudFront.
A central stats service polls node-local protocol stats and serves a dashboard
and JSON API.

## Traffic paths

| Subscription entry | Transport | Client destination | Server endpoint | Relayed |
|---|---|---|---|---|
| VLESS direct | TCP | `node.host:node.direct_port` | Xray VLESS/Reality | No |
| Hysteria2 direct | UDP/QUIC | `node.host:node.direct_port` | Hysteria2 | No |
| VLESS via entry node | TCP | `entry.host:(relay_port_base + target.id)` | HAProxy, then target Xray | Yes |

Xray and Hysteria2 use the same numeric `direct_port` on a host. They do not
conflict because Xray listens on TCP and Hysteria2 listens on UDP.

### Subscription delivery

The subscription service distributes connection definitions. It is not in the
proxy data path after the client selects an outbound.

```text
  +--------------------+
  | Client application |
  +----------+---------+
             |
             | HTTPS subscription request
             v
  +--------------------+
  | CloudFront         |
  +----------+---------+
             |
             | HTTPS origin request
             | with verification header
             v
  +--------------------+
  | Caddy origin       |
  +----------+---------+
             |
             v
  +--------------------+
  | User subscription  |
  +----------+---------+
             |
             +--> VLESS direct
             |
             +--> Hysteria2 direct
             |
             +--> VLESS via relay
```

Every visible node produces a direct VLESS entry. A node also produces a
Hysteria2 entry when its `protocols` contains `hysteria`. Relay entries are
generated only through nodes marked `is_relay_entry: true` and only for VLESS.

### Direct Xray request

```text
  +--------------------+
  | Client             |
  +----------+---------+
              |
              | VLESS + Reality over TCP
              | node.host:direct_port
              v
  +--------------------+
  | Host TCP port      |
  +----------+---------+
              |
              | Docker port mapping
              v
  +--------------------+
  | Xray               |
  | Authenticate user  |
  +----------+---------+
              |
              +---------------- DNS -------------------+
              |                                        |
              |                                        v
              |                             +--------------------+
              |                             | AdGuard Home       |
              |                             | 172.29.0.10:53     |
              |                             +----------+---------+
              |                                        |
              |                                        v
              |                             +--------------------+
              |                             | Public DNS         |
              |                             +--------------------+
              |
              | proxied traffic
              v
  +--------------------+
  | Xray routing rules |
  +----------+---------+
              |
              +--> Default route -------> Direct Internet
              |
              +--> Selected country route ---> WARP ---> Internet
              |
              +--> Prohibited traffic --> Block
```

Xray authenticates VLESS/Reality, resolves domains through the configured
`xray.dns` servers using IPv4, and applies its routing rules. Normal traffic is
sent directly, selected destinations use the WARP SOCKS outbound, and
private, IPv6, BitTorrent, or invalid Reality fallback traffic is blocked.

### Direct Hysteria2 request

```text
  +--------------------+
  | Client             |
  +----------+---------+
              |
              | Hysteria2 over UDP/QUIC
              | node.host:direct_port
              v
  +--------------------+
  | Host UDP port      |
  +----------+---------+
              |
              | Docker port mapping
              v
  +--------------------+
  | Hysteria2          |
  | TLS + userpass     |
  +----------+---------+
              |
              +---------------- DNS -------------------+
              |                                        |
              |                                        v
              |                             +--------------------+
              |                             | AdGuard Home       |
              |                             | 172.29.0.10:53     |
              |                             +----------+---------+
              |                                        |
              |                                        v
              |                             +--------------------+
              |                             | Public DNS         |
              |                             +--------------------+
              |
              | proxied traffic
              v
  +--------------------+
  | Direct outbound    |
  | IPv4 mode          |
  +----------+---------+
              |
              v
  +--------------------+
  | Internet service   |
  +--------------------+
```

Hysteria2 terminates TLS and authenticates the user's `email:uuid` password.
It resolves domain requests over UDP through `xray.dns.dns1`, normally the
local AdGuard Home service, and sends traffic through its direct IPv4 outbound.
It also publishes TCP port 80 for ACME HTTP-01 certificate challenges.

### Xray relay request

The relay port identifies the target node:

```text
relay port for target = relay_port_base + target.id
```

For example, when `relay_port_base` is `8442` and node B has ID `2`, node A's
HAProxy listener for node B is TCP port `8444`.

```text
  +--------------------+
  | Client             |
  | Selects node B     |
  | via relay node A   |
  +----------+---------+
              |
              | TCP entry.host:8444
              | Encrypted VLESS/Reality stream
              v
  +--------------------+
  | Node A             |
  | HAProxy :8444      |
  +----------+---------+
              |
              +---- DNS lookup ----> dns1 / dns2
              |                      resolve node-b.host
              |
              | TCP passthrough
              | node-b.host:direct_port
              v
  +--------------------+
  | Node B             |
  | Xray VLESS/Reality |
  | Authenticates user |
  +----------+---------+
              |
              | Direct or WARP route
              v
  +--------------------+
  | Internet service   |
  +--------------------+

  Response path:

  Internet service
        |
        v
  Node B Xray
        |
        v
  Node A HAProxy
        |
        v
  Client
```

HAProxy passes the encrypted TCP stream without terminating Reality, inspecting
SNI, or authenticating the user. The target Xray instance performs those
operations. Hysteria2 cannot use this path because the relay listeners are
TCP-only while Hysteria2 carries user traffic over UDP/QUIC.

## Central stats service

The stats service polls node-local protocol stats (Xray, and Hysteria2 on any
node that has it enabled) through restricted SSH commands and serves the
statistics UI and JSON API. The terminal homepage and Nginx reverse proxy are
deployed separately from `web/`.

Every table, and every row this service returns, is keyed by `(node,
protocol, user)`, not just `(node, user)` - a node can run more than one
protocol, each with its own independent traffic counter for the same user.

Node access model:

```text
central stats service -> SSH stats-poller@<node.host> xray:stats
central stats service -> SSH stats-poller@<node.host> xray:online
central stats service -> SSH stats-poller@<node.host> hysteria:stats   (only on nodes with hysteria enabled)
central stats service -> SSH stats-poller@<node.host> hysteria:online  (only on nodes with hysteria enabled)
```

Topology:

```text
node A xray container
  127.0.0.1:9091 stats wrapper (routes /xray/* and /hysteria/*)
  restricted stats-poller SSH account
        |
        | SSH on port 22
        v
central stats service
  internal /xray, /users/*, /nodes/* UI
  internal /api/* JSON API
        |
node B xray container
  127.0.0.1:9091 stats wrapper
  optional HAProxy public :9092 stats endpoint
```

The per-node stats wrapper stays bound to host loopback. Hysteria2's own
`trafficStats` API is never published at all - the wrapper reaches it over
the private docker network using the shared secret stored in
`nodes[].hysteria_stats_secret`. Every Hysteria-enabled node must contain the
same value. Deployment validates but never generates or changes it. Central
polling uses SSH; the optional HAProxy endpoint is not used by the central
service.

### Required inventory fields (stats section)

```json
{
  "stats": {
    "node_port": 9091,
    "public_port": 9092,
    "web_port": 9093,
    "app_port": 9094,
    "web_domain": "stats.example.com",
    "web_email": "admin@example.com",
    "master_node": "suomi",
    "expose_via_haproxy": true,
    "ssh_user": "stats-poller",
    "ssh_port": 22,
    "token": "replace-with-random-secret",
    "allowed_sources": ["203.0.113.10/32"],
    "postgres_port": 55432,
    "postgres_password": "replace-with-random-secret",
    "rate_limit_period": "60s",
    "rate_limit_requests": 60
  }
}
```

`nodes[].protocols` defaults to `["xray"]` when omitted. Set
`hysteria_stats_secret` before deployment and keep the same value on every
Hysteria-enabled node.

The service uses SQLAlchemy ORM for database access. On startup it creates the
schema and any missing indexes from `stats/src/models.py`. It does not provide
general schema migrations - a schema change requires the reset procedure before
redeploying.

### Deploy the stats backend

```bash
./mesh.sh deploy-stats
```

This deploys the backend and Postgres to `stats.master_node` with Docker.

### Reset an existing stats deployment

This removes all collected history but does not touch the web or Certbot
directories. Run it only in the stats directory on the stats master:

```bash
cd /opt/xray-stats
docker compose stop stats stats-postgres
docker compose rm -f stats stats-postgres
rm -rf /opt/xray-stats/postgres
```

The PostgreSQL directory is recreated by `./mesh.sh deploy-stats`.

### Deploy the web frontend

Deploy the separate Nginx TLS frontend after the backend. The certificate and
private key must already exist and be readable on the master host:

```bash
./mesh.sh deploy-web
```

The web deployment stores certificates under `/opt/xray-stats/letsencrypt` and
requests and renews them through Route53 using the AWS credentials supplied to
`web/deploy_web.sh`.

### Open the stats UI

```bash
./mesh.sh stats tunnel
```

The command prints the local URL and keeps the tunnel open until `Ctrl-C`.

### Develop locally

Run locally without Docker for development. Authentication is not required on
the default loopback bind:

```bash
./stats/run_stats.sh ./inventory.json
```

Useful environment variables:

- `STATS_BIND`: backend API bind address, default `127.0.0.1`
- `STATS_APP_PORT`: backend API port, default `8088`
- `STATS_API_TOKEN`: required when binding outside loopback
- `STATS_POLL_INTERVAL`: polling interval in seconds, default `15`
- `STATS_HTTP_TIMEOUT`: per-request timeout in seconds, default `5`
- `STATS_RETENTION_DAYS`: sample and poll history retention, default and maximum `90`
- `STATS_ONLINE_WINDOW`: seconds since last activity to consider a user online, default `120`
- `STATS_ACTIVE_DURATION`: continuous active seconds required before online, default `30`
- `STATS_MIN_ACTIVITY_BYTES`: minimum bytes transferred during the continuous active period, default `1024`
- `STATS_SSH_USER`: restricted node account, default `stats-poller`
- `STATS_SSH_PORT`: SSH port, default `22`
- `STATS_DB`: SQLite database path, default `stats/stats.sqlite3`

### API

`/api/health` returns HTTP 503 when PostgreSQL is unavailable, polling has not
completed recently, or inventory loading fails.

`/api/traffic?seconds=<seconds>&bucket=<seconds>` returns bucketed upload,
download, and successful-poll coverage.

`/api/events?limit=<n>&node=<node>&user=<user>` returns the newest events first.

`/api/polls?seconds=<seconds>&bucket=<seconds>` returns the poll count, failed
polls, and latency for each node and time bucket.

`/api/users/<user>/sessions?seconds=<seconds>` returns sessions derived from
`samples`.

`/api/analytics?seconds=<seconds>&bucket=<seconds>` returns usage figures for
the analytics section of the dashboard.

The dashboard and node/user detail pages support 1-hour, 24-hour, 7-day,
30-day, and 90-day traffic ranges.

## Web service (stats frontend)

The web bundle contains the terminal homepage, Nginx TLS frontend, and Certbot
Route53 DNS-01 client for the central stats backend. Statistics pages are
served by the `stats` service and proxied by Nginx.

- `app/` - Flask terminal application code, its template, and frontend assets
- Nginx terminates TLS and reverse-proxies the authenticated `/stats/`
  namespace to the loopback-only stats backend
- API requests are rate-limited at Nginx and remain token-authenticated by Flask
- The default TLS listener is `127.0.0.1:9093`, so the SSH tunnel remains usable

The first deployment requests a certificate through Route53 DNS-01 and stores
it in the persistent `/opt/xray-web/letsencrypt` directory. Set
`stats.web_domain` and `stats.web_email` in the inventory, or export
`STATS_WEB_DOMAIN` and `STATS_WEB_EMAIL`. Provide the restricted IAM credentials
through `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and optionally
`AWS_SESSION_TOKEN` before deployment.

Provide the local Nginx Basic Auth file either as `web/.htpasswd` or through
`WEB_HTPASSWD_SOURCE`. The file is ignored by Git:

```bash
WEB_HTPASSWD_SOURCE=/secure/path/.htpasswd ./mesh.sh deploy-web
```

Certbot renews every 12 hours. The Nginx container watches the certificate
files and reloads itself after renewal.

## Caddy / subscription publishing

Caddy publishes per-user subscriptions, optionally behind CloudFront. A
verification header is passed between CloudFront and the Caddy origin.

Configure in the inventory under `subs`:

- `domain` - public subscription domain, for example `sub.example.com`
- `zone_domain` - Route53 hosted zone, for example `example.com`
- `caddy_host` - server that runs Caddy and serves subscription files
- `caddy_deploy_dir` - remote deployment directory for Caddy
- `content_deploy_dir` - optional separate remote root for managed subscription content
- `ssh_user` - SSH user for the Caddy host
- `ssh_key` - SSH private key path for the Caddy host
- `sub_secret` - secret used to build private subscription URLs
- `origin_verify_secret` - secret header value used between CloudFront and Caddy

Optional INCY metadata: `profile_title`, `profile_description`, `support_url`,
`support_email`, and `profile_update_interval`.

Optional INCY application routing: `app_proxy.enable`, `app_proxy.mode`, and
`app_proxy.packages`. Disabled by default.

## Repository layout

- `mesh.sh` - stable operator entrypoint, delegates to `bashbuild/`
- `bashbuild/` - deployment framework: CLI parsing, inventory access, SSH
  transport, staging, locking, managed-file transactions, Compose
  reconciliation, and component controllers
- `services/` - runtime payloads deployed by the framework:
  - `xray/` - Compose template, entrypoint, stats sidecar, logrotate config
  - `relay/` - HAProxy Compose template
  - `stats/` - Python service, tests, requirements, Dockerfile, Compose template
  - `web/` - Flask app, Nginx, Certbot, Dockerfiles, Compose template
  - `caddy/` - Caddy configuration and Compose template
- `infrastructure/` - explicit infrastructure lifecycle operations:
  - `host/` - bootstrap, prune, reset, and inventory decommission commands
  - `cdn/` - ACM, CloudFront, Route53, and origin firewall lifecycle
- `configs/` - `inventory.json` (ignored), `examples/` (committed examples),
  `secrets/` (ignored local secret inputs)
- `tests/` - offline unit, integration, and golden-rendering tests
- `docs/` - operator, architecture, repository-boundary, and deployment
  transaction documentation
- `var/` - ignored generated artifacts such as rendered subscription content

## Operator commands (`./mesh.sh`)

| Command | Purpose |
|---|---|
| `./mesh.sh` | interactive terminal UI |
| `./mesh.sh check` | run repository checks |
| `./mesh.sh render <xray\|relay> --node NAME --output DIR` | render component config for a node |
| `./mesh.sh plan <component\|all> [--node NAME]` | preview deployment changes |
| `./mesh.sh deploy <component\|all> [--node NAME]` | deploy a component |
| `./mesh.sh status [--node NAME]` | show deployment status |
| `./mesh.sh rollback <component> --node NAME` | rollback a component on a node |
| `./mesh.sh bootstrap --node NAME` | bootstrap a new host |
| `./mesh.sh node <prune\|remove\|reset\|clear-state> --node NAME` | node lifecycle operations |
| `./mesh.sh cdn <plan\|apply\|destroy>` | CDN certificate lifecycle |
| `./mesh.sh network` | network report |
| `./mesh.sh stats tunnel` | open SSH tunnel to the stats UI |
| `./mesh.sh adguard ui --node NAME` | open AdGuard UI for a node |
| `./mesh.sh subscription <access\|verify>` | subscription access report or verification |

Global options: `--inventory PATH --dry-run --yes --non-interactive --timeout SECONDS --verbose`

## Documentation

- [Sanitized infrastructure state](docs/current_state.md) - representative
  topology using anonymous nodes and coarse geographic regions
- [Getting started](docs/getting-started.md) - dependencies, inventory setup,
  first deployment, and optional Hysteria2 configuration
- [Deployment operations](docs/operations.md) - CLI reference, deployment
  order, network reports, rollback, and node lifecycle
- [Internal web apps over the VPN](docs/internal-access.md) - internal DNS
  zone, private-network routing allowlist, and client requirements
- [Repository boundaries](docs/repository-layout.md) - source tree ownership
  and component responsibilities
- [Managed deployment transaction](docs/deployment-transaction.md) - staging,
  validation, promotion, rollback, and persistent-state boundaries
- [Example inventory reference](configs/examples/README.md) - inventory fields
  and invariants
- [Xray node service](services/xray/README.md) - node runtime payload details
- [Central stats service](services/stats/README.md) - stats backend details
- [Stats web server](services/web/README.md) - Nginx frontend and Certbot details

## Inventory quick start

```bash
# Copy an example inventory
cp configs/examples/inventory.2node.json configs/inventory.json

# Edit inventory.json - replace all example hostnames, SSH users, key paths,
# user UUIDs, and secrets

# Validate and preview subscription access
./mesh.sh subscription access --inventory configs/inventory.json

# Deploy all components
./mesh.sh deploy all
```

Before first deploy, make sure you changed:
- all example hostnames
- all SSH users and key paths
- `subs.domain`, `subs.zone_domain`, `subs.caddy_host`
- `subs.sub_secret`, `subs.origin_verify_secret`
- every user UUID
- Reality keypair (provision before deployment)
- `hysteria_stats_secret` on every Hysteria-enabled node (same value everywhere)

The framework never generates, rotates, or logs inventory secrets.