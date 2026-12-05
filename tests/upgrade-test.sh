#!/usr/bin/env bash
# Upgrade path test: install the previous release in a throwaway Debian 12
# container with systemd, then install the new .deb on top and check that the
# one-shot upgrade steps really happened:
#
#   - Stalwart default roles gained the 1.1/1.2 permissions (x:Role/get shows
#     sysMailRule), and the drop-in that makes it happen is gone again
#   - IRIS got the Stalwart admin credential it needs for aliases
#   - the old data store, admin login and both services survive the version jump
#   - installing the same .deb twice is a no-op (no second drop-in)
#
#   tests/upgrade-test.sh rustmailstack_1.5.0_amd64.deb [old.deb | url]
#
# Needs docker on the host. The container is removed on exit.
set -euo pipefail

DEB=${1:?usage: tests/upgrade-test.sh <new-deb> [old-deb-or-url]}
DEB=$(cd "$(dirname "$DEB")" && pwd)/$(basename "$DEB")
OLD=${2:-https://github.com/fvaha/RustMailStack/releases/download/v1.4.1/rustmailstack_1.4.1_amd64.deb}
DOMAIN=${TEST_DOMAIN:-rms-upgrade.local}
IMAGE=${TEST_IMAGE:-debian:12}
NAME=${TEST_NAME:-rustmailstack-upgrade}
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
need() { local desc=$1; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

[ -f "$DEB" ] || { echo "no such .deb: $DEB" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }

in_c() { docker exec "$NAME" bash -lc "$1"; }

# JMAP call as the provisioned admin, printed as JSON. Used to inspect roles.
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

echo "== booting $IMAGE with systemd"
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --privileged --cgroupns=private -v "$DEB:/tmp/new.deb:ro" "$IMAGE" \
  bash -lc 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd-sysv dbus curl openssl ca-certificates python3 bubblewrap 7zip >/dev/null 2>&1; exec /sbin/init' >/dev/null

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

echo "== old release: $OLD"
if in_c "curl -fsSL '$OLD' -o /tmp/old.deb"; then ok "fetched the old release"; else bad "fetched the old release"; exit 1; fi
if in_c "DEBIAN_FRONTEND=noninteractive MAILSTACK_DOMAIN=$DOMAIN dpkg -i /tmp/old.deb" >/tmp/rms-old-install.log 2>&1; then
  ok "old release installed"
else
  bad "old release installed"; tail -30 /tmp/rms-old-install.log; exit 1
fi

for _ in $(seq 1 60); do
  if in_c 'systemctl is-active --quiet stalwart.service && systemctl is-active --quiet iris.service'; then break; fi
  sleep 2
done
need "old stack is up" in_c 'systemctl is-active --quiet stalwart.service && systemctl is-active --quiet iris.service'
# The old release reports the unit active before the JMAP listener answers, so
# give the login a window instead of failing on the first attempt.
for _ in $(seq 1 30); do
  if in_c 'curl -fsS -m 3 -o /dev/null -u "admin@'"$DOMAIN"':$(cat /etc/mailstack/admin.credentials)" http://127.0.0.1:8080/jmap/session' >/dev/null 2>&1; then break; fi
  sleep 2
done
need "old admin login works" in_c 'curl -fsS -m 5 -u "admin@'"$DOMAIN"':$(cat /etc/mailstack/admin.credentials)" http://127.0.0.1:8080/jmap/session'

# Test premise: the old release's admin is a plain User, so Stalwart refuses the
# management call outright and the old roles know nothing about 1.2.
old_roles=$(admin_jmap 'x:Role/get' '{}')
if echo "$old_roles" | grep -q '"type":"forbidden"'; then
  ok "old admin is refused the management API (premise)"
else
  bad "old admin is refused the management API (premise)"
  echo "     x:Role/get: $(echo "$old_roles" | head -c 400)"
fi
# And an old release knows nothing about the management credential.
need "old iris.env has no management credential" in_c "! grep -q '^STALWART_ADMIN_PASSWORD=' /etc/iris/iris.env"

echo "== new release on top"
if in_c "DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/new.deb" >/tmp/rms-new-install.log 2>&1; then
  ok "new release installed over the old one"
else
  bad "new release installed over the old one"; tail -40 /tmp/rms-new-install.log; exit 1
fi

# mailstack-repair stops Stalwart, promotes the admin account and starts it again.
for _ in $(seq 1 90); do
  if in_c 'grep -q "now holds the management permissions" /var/log/stalwart/repair.log 2>/dev/null || grep -q "already holds the management permissions" /var/log/stalwart/repair.log 2>/dev/null'; then break; fi
  sleep 3
done
need "repair ran and left a log" in_c 'test -s /var/log/stalwart/repair.log'
need "no stale role-permission drop-in" in_c 'test ! -f /etc/systemd/system/stalwart.service.d/role-permissions.conf'

for _ in $(seq 1 60); do
  if in_c 'systemctl is-active --quiet stalwart.service && systemctl is-active --quiet iris.service'; then break; fi
  sleep 2
done
need "upgraded stack is up" in_c 'systemctl is-active --quiet stalwart.service && systemctl is-active --quiet iris.service'
# A replaced binary keeps running from the deleted inode until the unit is
# restarted, which would leave the old Stalwart online.
need "stalwart runs the new binary" in_c 'pid=$(systemctl show stalwart.service -p MainPID --value); ! readlink /proc/$pid/exe | grep -q deleted'
need "iris runs the new binary" in_c 'pid=$(systemctl show iris.service -p MainPID --value); ! readlink /proc/$pid/exe | grep -q deleted'
need "upgraded admin login works" in_c 'curl -fsS -m 5 -u "admin@'"$DOMAIN"':$(cat /etc/mailstack/admin.credentials)" http://127.0.0.1:8080/jmap/session'
need "upgraded iris /health" in_c 'curl -fsS -m 5 http://127.0.0.1:8000/health'
# IRIS against the new Stalwart binary, through the seeded admin credential.
hb=$(in_c 'curl -s -m 20 http://127.0.0.1:8000/heartbeat || true')
if echo "$hb" | grep -q '"stalwart_jmap":{"status":"ok"'; then
  ok "upgraded iris /heartbeat reaches Stalwart"
else
  bad "upgraded iris /heartbeat reaches Stalwart"
  echo "     heartbeat: $hb"
  echo "     x:Domain/get: $(admin_jmap 'x:Domain/get' '{}' | head -c 600)"
fi

if admin_jmap 'x:Role/get' '{}' | grep -q 'sysMailRule'; then
  ok "roles now carry the 1.2 permissions"
else
  bad "roles now carry the 1.2 permissions"
fi

need "iris.env got the management password" in_c "test \"\$(sed -n 's/^STALWART_ADMIN_PASSWORD=//p' /etc/iris/iris.env)\" = \"\$(cat /etc/mailstack/admin.credentials)\""
need "iris.env got the management URL" in_c "grep -qx 'STALWART_MANAGEMENT_URL=http://127.0.0.1:8080' /etc/iris/iris.env"
need "regenerated iris.env keeps the session secret" in_c "grep -Eq '^SESSION_SECRET=[0-9a-f]{32,}$' /etc/iris/iris.env"
need "branding.json untouched" in_c 'test -f /etc/iris/branding.json'
need "mailxrayd active after upgrade" in_c 'systemctl is-active --quiet mailxrayd.service'
need "inspector wired into iris.env" in_c "grep -qx 'MAILXRAY_URL=http://127.0.0.1:8377' /etc/iris/iris.env"
hooks=$(admin_jmap 'x:MtaHook/get' '{}')
if echo "$hooks" | grep -q '127.0.0.1:8377/mta-hook'; then
  ok "mta hook registered on upgrade"
else
  bad "mta hook registered on upgrade"
  echo "     x:MtaHook/get: $(echo "$hooks" | head -c 400)"
fi

echo "== same .deb again (idempotency)"
before=$(in_c 'grep -c "promoted to Admin" /var/log/stalwart/repair.log 2>/dev/null || true')
in_c "DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/new.deb" >/tmp/rms-new-install2.log 2>&1 || true
sleep 5
after=$(in_c 'grep -c "promoted to Admin" /var/log/stalwart/repair.log 2>/dev/null || true')
if [ "${before:-0}" = "${after:-0}" ]; then
  ok "second install does not re-promote the admin"
else
  bad "second install does not re-promote the admin (log grew: ${before} -> ${after})"
fi
need "iris.env still has exactly one management block" in_c "[ \"\$(grep -c '^STALWART_ADMIN_PASSWORD=' /etc/iris/iris.env)\" = 1 ]"
need "stack still up after reinstall" in_c 'systemctl is-active --quiet stalwart.service && systemctl is-active --quiet iris.service'

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
