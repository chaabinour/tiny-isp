#!/usr/bin/env bash
# Tiny ISP - rebuild the "web" DMZ server from a fresh Ubuntu Server 24.04.
# Idempotent: safe to run again. Run as root on web:  sudo bash setup.sh
# Prerequisite (not automated on purpose - private key never leaves web):
#   /etc/traefik/certs/web.key  (generated on web)  +  web.crt (signed by the lab CA on the client)
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)"; exit 1; }

ADMIN_USER=${ADMIN_USER:-noor}
LAN_NET=10.10.0.0/24
TRAEFIK_VERSION=v3.8.1
CERTS=/etc/traefik/certs

echo "== 1. packages"
echo iptables-persistent iptables-persistent/autosave_v4 boolean false | debconf-set-selections
echo iptables-persistent iptables-persistent/autosave_v6 boolean false | debconf-set-selections
DEBIAN_FRONTEND=noninteractive apt-get install -y -q iptables-persistent curl

echo "== 2. host firewall (iptables)"
cat > /etc/iptables/rules.v4 <<EOF
*filter
:INPUT DROP [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]
-A INPUT -i lo -j ACCEPT
-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
-A INPUT -m conntrack --ctstate INVALID -j DROP
-A INPUT -p tcp -s $LAN_NET --dport 22 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p tcp -m multiport --dports 80,443 -m conntrack --ctstate NEW -j ACCEPT
-A INPUT -p icmp --icmp-type echo-request -s $LAN_NET -j ACCEPT
-A INPUT -m limit --limit 5/min -j LOG --log-prefix "IPT-DROP: "
COMMIT
EOF
iptables-restore --test /etc/iptables/rules.v4
iptables-restore /etc/iptables/rules.v4

echo "== 3. SSH hardening"
if [ -s "/home/$ADMIN_USER/.ssh/authorized_keys" ]; then
  cat > /etc/ssh/sshd_config.d/10-hardening.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
AllowUsers $ADMIN_USER
MaxAuthTries 3
LoginGraceTime 20
X11Forwarding no
EOF
  sshd -t && systemctl reload ssh
else
  # Lockout guard: never disable passwords before a key is installed.
  echo "!! no authorized_keys for $ADMIN_USER - skipping SSH hardening (run ssh-copy-id first)"
fi

echo "== 4. apps (systemd, localhost only)"
mkdir -p /opt/tinyisp/site /opt/tinyisp/api
echo '<h1>Tiny ISP</h1><p>site.lab.internal served via Traefik</p>' > /opt/tinyisp/site/index.html
cat > /opt/tinyisp/site_server.py <<'EOF'
import functools
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
ThreadingHTTPServer.request_queue_size = 1024   # listen backlog (default 5 caused SYN drops under load, see README)
H = functools.partial(SimpleHTTPRequestHandler, directory="/opt/tinyisp/site")
ThreadingHTTPServer(("127.0.0.1", 8081), H).serve_forever()
EOF
cat > /opt/tinyisp/api/api.py <<'EOF'
import json, socket, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ThreadingHTTPServer.request_queue_size = 1024

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            body = {"status": "ok"}
        else:
            body = {"service": "api", "host": socket.gethostname(), "time": time.time(), "path": self.path}
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

ThreadingHTTPServer(("127.0.0.1", 8082), H).serve_forever()
EOF
unit() { # name description exec
  cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$2
After=network.target

[Service]
ExecStart=$3
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}
unit tinyisp-site "Tiny ISP static site" "/usr/bin/python3 /opt/tinyisp/site_server.py"
unit tinyisp-api  "Tiny ISP JSON API"    "/usr/bin/python3 /opt/tinyisp/api/api.py"

echo "== 5. Traefik $TRAEFIK_VERSION (checksum verified)"
if ! /usr/local/bin/traefik version 2>/dev/null | grep -q "${TRAEFIK_VERSION#v}"; then
  tmp=$(mktemp -d); cd "$tmp"
  base=https://github.com/traefik/traefik/releases/download/$TRAEFIK_VERSION
  curl -fsSLO "$base/traefik_${TRAEFIK_VERSION}_linux_amd64.tar.gz"
  curl -fsSLO "$base/traefik_${TRAEFIK_VERSION}_checksums.txt"
  grep linux_amd64.tar.gz "traefik_${TRAEFIK_VERSION}_checksums.txt" | sha256sum -c -
  tar xzf "traefik_${TRAEFIK_VERSION}_linux_amd64.tar.gz" traefik
  install -m 755 traefik /usr/local/bin/traefik
  cd /; rm -rf "$tmp"
fi
id traefik >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin traefik
install -d -m 700 "$CERTS"
install -d -o traefik -g traefik -m 750 /var/log/traefik

cat > /etc/traefik/traefik.yml <<'EOF'
global:
  checkNewVersion: false
  sendAnonymousUsage: false
entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint: { to: websecure, scheme: https }
  websecure:
    address: ":443"
providers:
  file:
    filename: /etc/traefik/dynamic.yml
    watch: true
log:
  level: INFO
accessLog:
  filePath: /var/log/traefik/access.log
EOF
cat > /etc/traefik/dynamic.yml <<'EOF'
http:
  routers:
    site:
      rule: "Host(`site.lab.internal`)"
      entryPoints: [websecure]
      middlewares: [sec-headers]
      service: site
      tls: {}
    api:
      rule: "Host(`api.lab.internal`)"
      entryPoints: [websecure]
      middlewares: [api-ratelimit, sec-headers]
      service: api
      tls: {}
  middlewares:
    api-ratelimit:
      rateLimit: { average: 10, burst: 20 }
    sec-headers:
      headers:
        stsSeconds: 31536000
        contentTypeNosniff: true
        frameDeny: true
        referrerPolicy: "no-referrer"
  services:
    site:
      loadBalancer:
        servers: [{ url: "http://127.0.0.1:8081" }]
    api:
      loadBalancer:
        servers: [{ url: "http://127.0.0.1:8082" }]
        healthCheck: { path: /health, interval: 10s, timeout: 3s }
tls:
  certificates:
    - certFile: /etc/traefik/certs/web.crt
      keyFile: /etc/traefik/certs/web.key
  options:
    default:
      minVersion: VersionTLS12
EOF
cat > /etc/systemd/system/traefik.service <<'EOF'
[Unit]
Description=Traefik reverse proxy
After=network-online.target tinyisp-site.service tinyisp-api.service
Wants=network-online.target

[Service]
User=traefik
Group=traefik
ExecStart=/usr/local/bin/traefik --configFile=/etc/traefik/traefik.yml
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/log/traefik
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

echo "== 6. backups + log rotation"
cat > /usr/local/sbin/tinyisp-backup <<'EOF'
#!/bin/sh
set -eu
umask 077
DEST=/var/backups/tinyisp
mkdir -p "$DEST" && chmod 700 "$DEST"
tar czf "$DEST/web-$(date +%F_%H%M).tar.gz" \
  /etc/traefik /etc/iptables /etc/ssh/sshd_config.d \
  /etc/systemd/system/traefik.service /etc/systemd/system/tinyisp-*.service \
  /opt/tinyisp /usr/local/sbin/tinyisp-backup
find "$DEST" -name 'web-*.tar.gz' -mtime +7 -delete
EOF
chmod 700 /usr/local/sbin/tinyisp-backup
cat > /etc/systemd/system/tinyisp-backup.service <<'EOF'
[Unit]
Description=Tiny ISP config backup
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tinyisp-backup
EOF
cat > /etc/systemd/system/tinyisp-backup.timer <<'EOF'
[Unit]
Description=Daily Tiny ISP backup
[Timer]
OnCalendar=daily
Persistent=true
RandomizedDelaySec=15m
[Install]
WantedBy=timers.target
EOF
cat > /etc/logrotate.d/traefik <<'EOF'
/var/log/traefik/*.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    create 0640 traefik traefik
    postrotate
        systemctl kill -s USR1 traefik
    endscript
}
EOF

echo "== 7. start everything"
systemctl daemon-reload
systemctl enable --now tinyisp-site tinyisp-api tinyisp-backup.timer
systemctl restart tinyisp-site tinyisp-api
if [ -s "$CERTS/web.crt" ] && [ -s "$CERTS/web.key" ]; then
  chown -R traefik:traefik "$CERTS"; chmod 600 "$CERTS/web.key"
  systemctl enable --now traefik && systemctl restart traefik
else
  echo "!! $CERTS/web.{crt,key} missing - Traefik not started. Create the key + CSR on web:"
  echo "   openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout $CERTS/web.key -out web.csr -subj /CN=site.lab.internal"
  echo "   then sign web.csr with the lab CA on the client and copy web.crt to $CERTS/"
fi

echo "== 8. self-check"
sleep 2
for s in tinyisp-site tinyisp-api; do systemctl is-active --quiet "$s" && echo "ok  $s" || echo "BAD $s"; done
curl -fs localhost:8082/health >/dev/null && echo "ok  api /health" || echo "BAD api /health"
ss -tln | grep -qE '127.0.0.1:808[12] ' && echo "ok  apps bound to localhost" || echo "BAD app binding"
iptables -S INPUT | grep -q -- '-P INPUT DROP' && echo "ok  iptables default DROP" || echo "BAD iptables policy"
systemctl is-active --quiet traefik && echo "ok  traefik" || echo "--  traefik not running (see above)"
