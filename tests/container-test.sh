#!/usr/bin/env bash
# Install the .deb in a throwaway Debian 12 container with systemd and check
# that it really comes up: services, unattended provisioning, DNS zone file,
# admin login, API health, cleanup timer.
#
#   tests/container-test.sh rustmailstack_1.4.0_amd64.deb
#
# Needs docker on the host. The container is removed on exit.
set -euo pipefail

DEB=${1:?usage: tests/container-test.sh <path-to.deb>}
DEB=$(cd "$(dirname "$DEB")" && pwd)/$(basename "$DEB")
DOMAIN=${TEST_DOMAIN:-rms-test.local}
IMAGE=${TEST_IMAGE:-debian:12}
NAME=${TEST_NAME:-rustmailstack-test}
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
need() { # need <desc> <cmd...>
  local desc=$1
  shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

[ -f "$DEB" ] || { echo "no such .deb: $DEB" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }

echo "== booting $IMAGE with systemd"
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --privileged --cgroupns=private \
  -v "$DEB:/tmp/rms.deb:ro" "$IMAGE" \
  bash -lc 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd-sysv dbus curl openssl ca-certificates python3 bubblewrap 7zip >/dev/null 2>&1; exec /sbin/init' >/dev/null

in_c() { docker exec "$NAME" bash -lc "$1"; }

# JMAP call as the provisioned admin, printed as JSON. Used to inspect the
# registry and, when the heartbeat fails, to show what Stalwart answered.
admin_jmap() { # admin_jmap <method> <params-json>
  in_c "python3 - <<'PY'
import base64, json, urllib.request
pw = open('/etc/mailstack/admin.credentials').read().strip()
dom = [l.split('=', 1)[1].strip() for l in open('/etc/mailstack/mailstack.env') if l.startswith('MAIL_DOMAIN=')][0]
body = json.dumps({'using': ['urn:ietf:params:jmap:core', 'urn:stalwart:jmap'],
                   'methodCalls': [['$1', $2, 'c1']]}).encode()
req = urllib.request.Request('http://127.0.0.1:8080/jmap/', data=body, headers={
    'Content-Type': 'application/json',
    'Authorization': 'Basic ' + base64.b64encode(f'admin@{dom}:{pw}'.encode()).decode()})
print(urllib.request.urlopen(req, timeout=15).read().decode())
PY"
}

state=''
for _ in $(seq 1 90); do
  state=$(in_c 'systemctl is-system-running' 2>/dev/null || true)
  case "$state" in running|degraded) break ;; esac
  sleep 2
done
case "$state" in
  running|degraded) ok "systemd is up ($state)" ;;
  *) bad "systemd did not come up (state: ${state:-none})"; exit 1 ;;
esac

echo "== installing $(basename "$DEB") for $DOMAIN"
if in_c "DEBIAN_FRONTEND=noninteractive MAILSTACK_DOMAIN=$DOMAIN dpkg -i /tmp/rms.deb" >/tmp/rms-install.log 2>&1; then
  ok "dpkg install"
else
  bad "dpkg install"
  tail -30 /tmp/rms-install.log
  exit 1
fi

echo "== checks"
check_active() { in_c "systemctl is-active --quiet $1"; }
need "stalwart.service active" check_active stalwart.service
need "iris.service active" check_active iris.service
need "cleanup timer enabled" in_c 'systemctl is-enabled --quiet mailstack-cleanup.timer'
need "cleanup run succeeds" in_c 'systemctl start mailstack-cleanup.service && [ "$(systemctl show -p Result --value mailstack-cleanup.service)" = success ]'
need "provisioning marker" in_c "test -f /var/lib/stalwart/.mailstack-provisioned"
need "DNS zone file has DKIM" in_c "grep -q 'v=DKIM1' /etc/mailstack/dns-zone.txt"
need "DNS zone file has MX and SPF" in_c "grep -q 'IN MX' /etc/mailstack/dns-zone.txt && grep -q 'v=spf1' /etc/mailstack/dns-zone.txt"
need "admin credentials file is 600" in_c "[ \"\$(stat -c %a /etc/mailstack/admin.credentials)\" = 600 ]"
need "admin JMAP login" in_c 'curl -fsS -m 5 -u "admin@'"$DOMAIN"':$(cat /etc/mailstack/admin.credentials)" http://127.0.0.1:8080/jmap/session'
need "iris /health" in_c 'curl -fsS -m 5 http://127.0.0.1:8000/health'
# /heartbeat logs in to Stalwart's JMAP with the management credential and reads
# x:Domain/get, so a 200 proves IRIS talks to this Stalwart version for real.
hb=$(in_c 'curl -s -m 20 http://127.0.0.1:8000/heartbeat || true')
if echo "$hb" | grep -q '"stalwart_jmap":{"status":"ok"'; then
  ok "iris /heartbeat reaches Stalwart with the admin credential"
else
  bad "iris /heartbeat reaches Stalwart with the admin credential"
  echo "     heartbeat: $hb"
  echo "     x:Domain/get: $(admin_jmap 'x:Domain/get' '{}' | head -c 600)"
  echo "     x:Role/get:   $(admin_jmap 'x:Role/get' '{}' | head -c 400)"
fi
# IRIS 0.5 wires aliases and catch-all through Stalwart's management API; the
# upgrade step seeds the credential into iris.env from the file the installer
# generated, so the two must match exactly.
need "iris.env carries the Stalwart management URL" in_c "grep -qx 'STALWART_MANAGEMENT_URL=http://127.0.0.1:8080' /etc/iris/iris.env"
need "iris.env admin password matches admin.credentials" in_c "test \"\$(sed -n 's/^STALWART_ADMIN_PASSWORD=//p' /etc/iris/iris.env)\" = \"\$(cat /etc/mailstack/admin.credentials)\""
need "iris.env admin user is the provisioned admin" in_c "grep -qx 'STALWART_ADMIN_USER=admin@$DOMAIN' /etc/iris/iris.env"
# The management credential must actually be accepted by the running server,
# with the sysAccountGet/sysDomainGet permissions the alias endpoints need.
need "management API accepts the admin credential" in_c "
python3 - <<'PY'
import base64, json, urllib.request
pw = open('/etc/mailstack/admin.credentials').read().strip()
dom = [l.split('=', 1)[1].strip() for l in open('/etc/mailstack/mailstack.env') if l.startswith('MAIL_DOMAIN=')][0]
body = json.dumps({'using': ['urn:ietf:params:jmap:core', 'urn:stalwart:jmap'],
                   'methodCalls': [['x:Account/get', {}, 'c1']]}).encode()
req = urllib.request.Request('http://127.0.0.1:8080/jmap/', data=body, headers={
    'Content-Type': 'application/json',
    'Authorization': 'Basic ' + base64.b64encode(f'admin@{dom}:{pw}'.encode()).decode()})
out = urllib.request.urlopen(req, timeout=10).read().decode()
# An error methodResponse still arrives with HTTP 200 and a methodResponses key,
# so the check is that the call was not refused, not that the key exists.
raise SystemExit(0 if '"type":"forbidden"' not in out else 1)
PY"
# A fresh install bootstraps roles from the current binary and creates the admin
# account with the Admin role, so the management API answers; nothing to repair.
need "no repair needed on a fresh install" in_c "! test -f /etc/systemd/system/stalwart.service.d/role-permissions.conf"
roles=$(admin_jmap 'x:Role/get' '{}')
if echo "$roles" | grep -q '"type":"forbidden"'; then
  bad "admin account holds the System Administrator role"
  echo "     x:Role/get: $(echo "$roles" | head -c 400)"
else
  ok "admin account holds the System Administrator role"
fi
need "branding.json seeded" in_c "test -f /etc/iris/branding.json"
need "TLS key pair present" in_c "test -f /etc/stalwart/tls/mail.$DOMAIN.crt && test -f /etc/stalwart/tls/mail.$DOMAIN.key"
# Below 1024, so the unit needs AmbientCapabilities: a server that starts but
# cannot bind these looks healthy while mail is dead.
ports=$(in_c 'python3 - <<PY
import socket
for p in (25, 465, 993, 995):
    try:
        socket.create_connection(("127.0.0.1", p), timeout=5).close()
        print(p, "open")
    except OSError as e:
        print(p, "closed", e)
PY')
echo "$ports"
for p in 25 465 993 995; do
  if echo "$ports" | grep -q "^$p open"; then ok "port $p accepts connections"; else bad "port $p accepts connections"; fi
done
# The container's certificate is self-signed, so this checks that STARTTLS is
# offered and the provisioned server certificate is presented, not that a public
# CA chain validates.
need "STARTTLS on 25 presents the server certificate" in_c "echo | timeout 8 openssl s_client -starttls smtp -connect 127.0.0.1:25 2>/dev/null | grep -q 'CN = mail.$DOMAIN'"
need "stalwart runs without the recovery admin" in_c 'pid=$(systemctl show stalwart.service -p MainPID --value); ! tr "\0" "\n" < /proc/$pid/environ | grep -q STALWART_RECOVERY_ADMIN'
need "mailstack.env points at the provisioned domain" in_c "grep -qx 'MAIL_DOMAIN=$DOMAIN' /etc/mailstack/mailstack.env"
need "shipped units keep their hardening" in_c "grep -q '^ProtectSystem=strict' /lib/systemd/system/iris.service"

echo "== attachment inspection (mailxray)"
need "mailxrayd active" check_active mailxrayd.service
need "mailxrayd health" in_c 'curl -fsS -m 5 http://127.0.0.1:8377/health | grep -q "\"status\":\"ok\""'
need "mailxrayd runs its sandbox" in_c 'curl -fsS -m 5 http://127.0.0.1:8377/health | grep -q "Bwrap"'
hooks=$(admin_jmap 'x:MtaHook/get' '{}')
if echo "$hooks" | grep -q '127.0.0.1:8377/mta-hook'; then
  ok "mta hook registered with Stalwart"
else
  bad "mta hook registered with Stalwart"
  echo "     x:MtaHook/get: $(echo "$hooks" | head -c 400)"
fi
docker cp tests/xray-probe.py "$NAME:/tmp/xray-probe.py" >/dev/null
xray=$(in_c "python3 /tmp/xray-probe.py $DOMAIN" || true)
case "$xray" in
  rejected*) ok "executable attachment refused at DATA ($xray)" ;;
  *) bad "executable attachment refused at DATA ($xray)" ;;
esac
need "iris knows the inspector" in_c "grep -qx 'MAILXRAY_URL=http://127.0.0.1:8377' /etc/iris/iris.env"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
