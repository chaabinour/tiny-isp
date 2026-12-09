# Tiny ISP

A small ISP-style network built on one laptop with VMware: a pfSense edge firewall, a trusted LAN, and a DMZ hosting a hardened Ubuntu web server behind iptables and Traefik. Every layer was built by hand, verified, load-tested, and then broken on purpose to see how it fails.

![architecture](tiny-isp-architecture.gif)

## Architecture

| Zone | Subnet | Gateway | Hosts |
|---|---|---|---|
| WAN | VMware NAT | DHCP | uplink |
| LAN (trusted) | 10.10.0.0/24 | 10.10.0.1 | admin workstation (DHCP .100–.200), holds the private CA |
| DMZ (exposed) | 10.20.0.0/24 | 10.20.0.1 | `web` 10.20.0.10, static |

Request path: client → pfSense → iptables on `web` → Traefik (TLS, routing, rate limit) → app on `127.0.0.1`.

`site.lab.internal` and `api.lab.internal` are pfSense DNS host overrides that both resolve to `web`; Traefik routes them by hostname.

## Security layers

| Layer | Where | What it enforces |
|---|---|---|
| Network | pfSense | DMZ cannot start connections to the LAN or the firewall; LAN reaches only what it needs; outbound limited to public addresses |
| Host | iptables on `web` | default DROP, stateful, SSH only from the LAN, only 80/443 open, drops logged |
| Service | sshd, Traefik, systemd | key-only SSH, no root login; TLS 1.2+, HSTS; apps bound to localhost and run as throwaway users |

### pfSense DMZ rules (first match wins, implicit deny)
| # | Action | Proto | Destination | Port |
|---|---|---|---|---|
| 1 | pass | TCP/UDP | DMZ address | 53 (DNS) |
| 2 | pass | UDP | DMZ address | 123 (NTP) |
| 3 | block, log | any | LAN subnets | – |
| 4 | block, log | any | This Firewall | – |
| 5 | pass | TCP | !RFC1918 | 80, 443 |

### pfSense LAN rules (default "allow any" disabled)
| # | Action | Proto | Destination | Port |
|---|---|---|---|---|
| – | pass | anti-lockout | LAN address | 80, 443 |
| 1 | pass | ICMP echo | LAN address | – |
| 2 | pass | TCP/UDP | LAN address | 53 |
| 3 | pass | TCP | 10.20.0.10 | 80, 443 |
| 4 | pass | TCP | 10.20.0.10 | 22 |
| 5 | pass | ICMP echo | DMZ subnets | – |
| 6 | block, log | any | DMZ subnets | – |
| 7 | pass | any | !RFC1918 | – |

### iptables on `web`
`INPUT DROP`, allow `lo`, allow `ESTABLISHED,RELATED`, drop `INVALID`, SSH 22 from 10.10.0.0/24, 80/443 from anywhere, ping from the LAN, rate-limited `LOG "IPT-DROP: "`. Persisted with `iptables-persistent`.

## Components on `web`

| Component | Details |
|---|---|
| TLS | private CA (EC P-256) kept on the admin host; server key generated on `web` and never moved; CSR signed by the CA; SAN for both hostnames |
| Traefik v3.8.1 | checksum-verified binary, dedicated user with only `CAP_NET_BIND_SERVICE`; HTTP→HTTPS 308; host-based routing; API rate limit 10 r/s, burst 20; HSTS, nosniff, frame DENY; API health check every 10 s |
| Apps | Python stdlib; systemd with `DynamicUser`, `ProtectSystem=strict`, `NoNewPrivileges`, `Restart=on-failure`; listen on 127.0.0.1 only |
| SSH | ed25519 keys, passwords and root disabled, `AllowUsers` |
| Operations | daily backup via systemd timer (`umask 077`, 7-day retention), logrotate with USR1 reopen, encrypted pfSense config export, `setup.sh` rebuild |

## Verification

| Test | Result | Evidence |
|---|---|---|
| DMZ → internet (DNS, apt) | allowed | [01](docs/screenshots/01-dmz-egress-and-isolation.png) |
| DMZ → LAN, DMZ → firewall GUI | timeout, logged | [01](docs/screenshots/01-dmz-egress-and-isolation.png) |
| LAN → DMZ ping, reply allowed by state table | ttl=63 | [02](docs/screenshots/02-lan-to-dmz-stateful.png) |
| Internal DNS | both names → 10.20.0.10 | [03](docs/screenshots/03-dns-host-overrides.png), [04](docs/screenshots/04-dns-resolution.png) |
| Closed port on `web` | timeout + `IPT-DROP` kernel log | [05](docs/screenshots/05-iptables-rules.png), [06](docs/screenshots/06-blocked-port-timeout.png), [07](docs/screenshots/07-iptables-drop-log.png) |
| Firewall persists across reboot | yes | [08](docs/screenshots/08-rules-survive-reboot.png) |
| SSH without key, SSH as root | denied | [09](docs/screenshots/09-ssh-password-and-root-denied.png), [10](docs/screenshots/10-ssh-journal.png) |
| Apps only on localhost, auto-restart after `kill -9` | yes, back in 2 s | [11](docs/screenshots/11-systemd-apps-localhost.png), [12](docs/screenshots/12-auto-restart-and-isolation.png) |
| Traefik download integrity | sha256 OK | [13](docs/screenshots/13-traefik-checksum.png) |
| HTTP → HTTPS, security headers | 308, HSTS/nosniff/DENY | [14](docs/screenshots/14-https-redirect-headers.png) |
| 100 parallel API requests | 46 × 200, 54 × 429 | [15](docs/screenshots/15-rate-limit-429.png) |
| Browser trusts the private CA | padlock | [16](docs/screenshots/16-browser-padlock.png) |
| Tightened LAN rules | only intended paths work | [17](docs/screenshots/17-pfsense-lan-rules.png), [18](docs/screenshots/18-lan-rules-tests.png) |
| Restore from backup | site back in ~1 min | [19](docs/screenshots/19-restore-test.png) |
| Log rotation | rotated, Traefik reopened its log | [20](docs/screenshots/20-log-rotation.png) |

## Load test

`ab` from the LAN client against `web` (1 vCPU):

| Test | Req/s | p95 | p99 |
|---|---|---|---|
| new TLS connection per request, c=50 | 213 | 287 ms | 1175 ms |
| keep-alive, c=50 | 395 | 149 ms | 1156 ms |
| API behind rate limiter, c=50 | 1663 | – | – (975 × 429, answered by Traefik) |
| keep-alive, c=200 | 287 | 1332 ms | 1833 ms (past saturation) |

p99 sat at about 1.1 s while p95 was fine. One second matches the TCP SYN retransmit timer. `nstat` showed `TcpExtListenOverflows` rising by about 20 per run, and `ss` showed the app's listen backlog was 5, the Python `http.server` default. Raising it to 1024 stopped the overflows and removed the tail ([21](docs/screenshots/21-listen-overflows.png), [22](docs/screenshots/22-backlog-1024.png)).

## Failure tests

| Test | What happened | Takeaway |
|---|---|---|
| Stop the API | Traefik returned 503 immediately (health check had marked it down); the site stayed up ([23](docs/screenshots/23-chaos-api-503.png), [24](docs/screenshots/24-traefik-health-check-log.png)) | failure is contained; `Restart=` covers crashes, not stops, so alert on health checks |
| Pause pfSense | `web` kept serving locally; the LAN lost its route; DNS still answered from cache ([25](docs/screenshots/25-chaos-firewall-down-web.png), [26](docs/screenshots/26-chaos-firewall-down-client.png)) | the firewall is a single point of failure; fix with a CARP pair |
| Delete Traefik's dynamic config | kept serving from memory until restart, then TLS failed (default cert) and routes were gone; restored from backup | prove config changes with a restart; status codes point to the failing layer |
| Fill the disk | `/` at 100%, logs still growing ([27](docs/screenshots/27-chaos-disk-full.png)) | alert at 80%, log retention, keep backups off the host |
| Client booted before the firewall | no DHCP lease, no route | start infrastructure first; static or reserved addresses for key hosts |

## Rebuild

1. pfSense: fresh install, then **Diagnostics → Backup & Restore → Restore** with the encrypted config export (not in this repo).
2. `web`: Ubuntu Server 24.04, static 10.20.0.10/24, gateway and DNS 10.20.0.1, OpenSSH. Copy your SSH key, create the TLS key and CSR on `web`, sign it with the CA, then:
   ```bash
   sudo bash setup.sh
   ```
   The script is idempotent, skips SSH hardening until a key is installed, and skips Traefik until the certificate exists.
3. Client: trust the CA certificate in the OS store and in Firefox (Authorities).

## Next steps

- CARP high-availability pair for pfSense
- Off-host backups
- Monitoring and alerting (health checks, disk, 5xx rate)
- Second app instance behind Traefik
