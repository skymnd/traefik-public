# Traefik in a homelab

This repo is my personal configuration for using my
public instance of traefik on my homelab.
Traefik is a reverse-proxy and the
[traefik docs](https://doc.traefik.io/traefik/) are 
pretty good and can explain a bit more about what that
means.
This traefik instance is reachable from the internet through
Cloudflare (my router forwards port 443 to it) and is deployed
using the service in the `docker-compose.yml` file.

## Let's Encrypt

This configuration will use traefik's acme to get
HTTPS on the local network. Once acme has been setup,
before being able to access services with the new domain,
you still need to update your DNS to point the domain
name to the traefik instance.

## File Provider

Traefik can automatically discover containers using the
"docker provider", but I have set up my services on
individual VMs so they can't share the same docker network.
Because of this I only use the "file provider"; the config
for which can be found in the `dynamic/` directory, with one
file corresponding to one service.
The Docker provider is switched off on purpose, so Traefik does
not need the Docker socket. Even a read-only mount of the socket
is effectively root on the host if the container is compromised.
The Traefik dashboard and API are switched off as well. The API lists the
middleware configuration, which includes the Crowdsec bouncer key, so it
would need its own authentication. Port 8080 only serves `/ping` and the
Prometheus `/metrics`.

Files in `dynamic/` are Go templates, so `{{env "DOMAIN"}}` reads
the container's environment (`docker.env`, plus the variables listed
under `environment:` in `docker-compose.yml`).

## Environment variables

I have included template files for the environment
variables, which should be fairly self-explanatory,
but if hosting all these services on a common
docker network, you shouldn't need the IP env vars.

## Crowdsec

This instance of traefik includes a Crowdsec installation.
First I used the 
[traefik plugin for Crowdsec](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin)
and then set up the
[AppSec component](https://docs.crowdsec.net/docs/appsec/quickstart/traefik/).
I also modified `profiles.yaml` to ban some repeat
offenders for a bit longer.
I also set up forwarded headers for Cloudflare IPs to pass the remote
IPs/Netmasks to Crowdsec for making its decision.

### What protects a request

`--entrypoints.websecure.http.middlewares=public-default@file`
puts the `public-default` chain in front of every router, so a new file
in `dynamic/` is protected without remembering to add anything. Don't add `crowdsec` to a router as
well, that would run AppSec twice per request. The chain does:

1. `cloudflare-only` (`dynamic/cloudflare-only.yml`): an `ipAllowList` that
   accepts the TCP peer only if it is a Cloudflare range or a private
   network. My router can't filter by source IP, so this is what stops
   people connecting straight to the origin and skipping Cloudflare.
   It checks the peer address, not `X-Forwarded-For`, so a forged header
   doesn't help. Other Cloudflare customers can still reach the origin
   through Cloudflare, so the host-based routing and Crowdsec stay in place.
   To roll it back, remove `cloudflare-only@file` from
   `dynamic/public-default.yml`.
2. `crowdsec` (`dynamic/crowdsec.yml`): the bouncer plus AppSec.

Crowdsec reads two sources, `crowdsec/appsec.yaml` (AppSec) and
`crowdsec/traefik.yaml` (the Traefik access log, for the log-based
scenarios). `docker exec crowdsec cscli metrics` should list both under
Acquisition Metrics.
The log-based scenarios can ban real users, for example a family member
whose client makes lots of requests that return 404.
Private ranges and the Cloudflare CDN are whitelisted by the
`crowdsecurity/whitelists` parser and the `cdn-whitelist` postoverflow.

### Cloudflare IP list

`CLOUDFLARE_IP_LIST` in `.env` (comma separated) is the single source for
`forwardedheaders.trustedips` and for the allow list above.
`scripts/update-cloudflare-ips.sh` refreshes it from
`https://www.cloudflare.com/ips-v4` and `ips-v6`. It refuses empty,
malformed or suspiciously short answers, leaves `.env` alone when
nothing changed, and recreates Traefik when the list changed. If Traefik
doesn't answer `/ping` afterwards it restores the old list. Run it once
by hand on the VM after upgrading to this version if the variable is
empty or stale, and use `--dry-run` to see what it would do.
Offline tests: `scripts/tests/test-update-cloudflare-ips.sh`.

### Scheduled jobs

Three systemd timers run weekly on the VM. The files in `systemd/` assume
the stack lives in `/home/md/traefik` (edit them if not) and run as root,
the same as the Ansible deploy, which checks out the repo and runs
`docker compose` as root. That also means git commands in that directory
need `sudo`.

| Timer | When | What |
|---|---|---|
| `traefik-cloudflare-ips` | Sunday 03:30 | `scripts/update-cloudflare-ips.sh` |
| `traefik-access-log-rotate` | Sunday 04:00 | `scripts/rotate-traefik-access-log.sh`, keeps 3 gzipped weeks |
| `crowdsec-digest` | Monday 08:00 | `scripts/crowdsec-digest.sh`, summary to ntfy (needs `jq`) |

One-time install on the VM:
```
sudo cp systemd/*.service systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now traefik-cloudflare-ips.timer \
  traefik-access-log-rotate.timer crowdsec-digest.timer
systemctl list-timers
```
Run one by hand with `sudo systemctl start <name>.service` and read
`journalctl -u <name>`.

### Weekly digest

Instead of a notification per ban, `scripts/crowdsec-digest.sh` sends one
low-priority ntfy message a week with the alert count, bans, AppSec hits and
the top scenarios, sources and countries. Create the topic and a write-only
token as described in [the ntfy notes](../ntfy/README.md#crowdsec-digest),
then copy `digest.env.template` to `digest.env` and fill it in.
`scripts/crowdsec-digest.sh --dry-run` prints the message without sending
it. Crowdsec itself being down is already covered by the Grafana outage alert.
Offline test: `scripts/tests/test-crowdsec-digest.sh`.

### TLS

`dynamic/tls.yml` sets TLS 1.2 as the minimum version. TLS 1.3 only
would cut off older Android, TV and sync clients.
It also sets `sniStrict: true`, so a handshake whose SNI matches no
certificate is refused instead of being given Traefik's default
certificate. Both Cloudflare and LAN clients send the hostname.

### Authentik admin UI
`dynamic/authentik.yml` has an `authentik-admin-block` router, currently
commented out because it also blocks admin access from outside the LAN. When nextcloud oidc has been updated, the DNS rule
for accessing within the LAN can be turned back on.
When enabled it answers 403 for `login.<domain>/if/admin` unless the client is on a private network.
It reuses the always-deny `metrics-deny` middleware from `dynamic/metrics.yml`.
Login and the other flows stay public.

### Container hardening

Traefik runs with `no-new-privileges`, all capabilities dropped except
`NET_BIND_SERVICE`, and a read-only root filesystem. Writable paths are
volumes (`logs`, `plugins` for the bouncer plugin, `./letsencrypt`) and a
tmpfs for `/tmp`.
If Traefik won't start after a change like this, check `docker logs traefik`
and remove `read_only` or `cap_drop` first.

Crowdsec only has `no-new-privileges` for now. Its entrypoint writes to
several paths, so try the rest one at a time on the VM and keep what works,
checking `docker logs crowdsec` and `cscli metrics` after each:
```yaml
    cap_drop:
      - ALL
    # then, separately:
    read_only: true
    tmpfs:
      - /tmp
```
Dropping capabilities means `root` loses things like `chown` on files it
doesn't own, so a failure usually shows up as a permission error on a
volume at start-up.

### Rolling this out

1. Make sure `.env` has `CLOUDFLARE_IP_LIST` (compose refuses to start
   without it) and `docker.env` has `DOMAIN`. Run
   `scripts/update-cloudflare-ips.sh --dry-run`. `TRAEFIK_USER_PASSWORD` is no
   longer used and can be deleted from `.env`.
2. Deploy (the weekly workflow or `docker compose up -d`).
3. Install the timers and `digest.env` as above.
4. Check the list below.

### Checks after a deploy

- `docker exec crowdsec cscli metrics`: `appsec:appsec` and
  `file:/var/log/traefik/access.log` both listed, with lines parsed.
- A burst of probes against a real hostname
  (`for i in $(seq 1 30); do curl -s -o /dev/null https://host/nonexistent-$i; done`,
  from outside the whitelisted ranges) shows up in `cscli alerts list`.
- The Traefik access log shows real client IPs, not Cloudflare's.
- From a network that is not Cloudflare or private (a phone on mobile data):
  `curl -vk --resolve host:443:<public-ip> https://host/` returns 403, while
  `https://host/` through Cloudflare works. From the LAN both work.
- `docker inspect traefik --format '{{json .Mounts}}'` has no
  `docker.sock`.
- `openssl s_client -connect host:443 -tls1_1` fails, `-tls1_2` works.
- `openssl s_client -connect <public-ip>:443` (no SNI) fails the handshake.
- Prometheus shows the `traefik_public` and `crowdsec` targets as up.
- The deploy workflow finishes with its health checks green.
- `docker exec traefik ls /var/log/traefik` after a rotation shows a fresh
  `access.log` and `access.log.1.gz`, and `cscli metrics` keeps counting lines.