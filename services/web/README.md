# Stats web server

This bundle contains the terminal homepage, Nginx TLS frontend, and Certbot
Route53 DNS-01 client for the central stats backend. Statistics pages are
served by the `stats` service and proxied by Nginx.

- Flask terminal application code, its template, and frontend assets are grouped under `app/`;
- Nginx terminates TLS and reverse-proxies the authenticated `/stats/` namespace
  to the loopback-only stats backend;
- Nginx also serves the nanobot WebUI on `bot.<stats.web_domain>` (same TLS
  certificate, same htpasswd credentials) and proxies it to `127.0.0.1:8765`
  on the master node; it needs its own DNS A record and the certbot certificate
  is expanded with that SAN on deploy. Auth uses an nginx `auth_request` to the
  Flask endpoint `/internal/bot-auth`, which validates Basic credentials against
  htpasswd and exchanges them for a signed HttpOnly session cookie (`bot_auth`,
  30 days). The cookie is needed because iOS Safari does not resend cached
  Basic credentials on fetch/XHR; later requests authenticate with the cookie
  and nginx asserts `X-Nanobot-Proxy-Auth` from the validated user. Nanobot
  trusts that header only from the compose bridge gateway (`trustedProxyAuth`
  in vps-ai-bot config), so the WebUI skips its own `NANOBOT_WEB_TOKEN`
  sign-in and the `bot` command prompts once;
- API requests are rate-limited at Nginx and remain token-authenticated by Flask;
- the default TLS listener is `127.0.0.1:9093`, so the existing SSH tunnel remains usable.

Application layout:

```text
app/
  __init__.py       application factory
  __main__.py       Waitress entrypoint
  webauth.py        htpasswd verification and signed session cookies
  routes.py         page, health, and bot auth routes
  templates/        terminal homepage template
  static/           JavaScript and CSS
```

The first deployment requests a certificate through Route53 DNS-01 and stores
it in the persistent `/opt/xray-web/letsencrypt` directory. Set `stats.web_domain` and
`stats.web_email` in the inventory, or export `STATS_WEB_DOMAIN` and
`STATS_WEB_EMAIL`. Provide the restricted IAM credentials through
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and optionally
`AWS_SESSION_TOKEN` before deployment. The credentials are written only to the
remote stack `.env` with mode `600`.

Provide the local Nginx Basic Auth file either as `web/.htpasswd` or through
`WEB_HTPASSWD_SOURCE`. The file is ignored by Git:

```bash
WEB_HTPASSWD_SOURCE=/secure/path/.htpasswd ./mesh.sh deploy-web
```

Certbot renews every 12 hours. The Nginx container watches the certificate
files and reloads itself after renewal.

Deploy it after the backend with:

```bash
./mesh.sh deploy-web
```
