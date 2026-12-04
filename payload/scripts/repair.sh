#!/bin/bash
# Repair the Stalwart side of an upgraded stack, in place and once:
#
#   * the admin account gets the System Administrator role. Older installs
#     created it as a plain User ("roles": {"@type": "User"}), so the JMAP
#     management API answered 403 forbidden to IRIS: no aliases, no catch-all,
#     and no /heartbeat. 1.2.x also refuses management calls a plain user could
#     get away with in 1.0.x.
#   * the default roles receive the permissions 1.1.0 and 1.2.0 introduced
#     (passkeys, mail rules, junk lists, calendar settings, Exchange).
#
# Both need a superuser, and the stack's admin credential is exactly the account
# that is missing the rights, so the repair stops the service, runs a throwaway
# Stalwart on the same data store with a one-time recovery admin, fixes the
# account and the roles, and brings the service back. One stop, one start.
#
# Idempotent: when the admin credential can already read roles, nothing happens.
set -uo pipefail

CONFIG=/etc/stalwart/config.json
ENV_FILE=/etc/mailstack/mailstack.env
CREDS=/etc/mailstack/admin.credentials
LOG=/var/log/stalwart/repair.log
JMAP=http://127.0.0.1:8080/jmap
TLS_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

log() {
  printf 'mailstack-repair: %s\n' "$*" | tee -a "$LOG" >&2
}

[ "$(id -u)" -eq 0 ] || { echo "mailstack-repair: run as root" >&2; exit 1; }
[ -f "$CONFIG" ] || { echo "mailstack-repair: $CONFIG is missing" >&2; exit 1; }
[ -f "$CREDS" ] || { echo "mailstack-repair: $CREDS is missing" >&2; exit 1; }
install -d -m 755 /var/log/stalwart
touch "$LOG"

# shellcheck disable=SC1090
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
ADMIN_EMAIL="${MAIL_ADMIN_EMAIL:-admin@${MAIL_DOMAIN:-}}"
ADMIN_PW=$(cat "$CREDS")

# --- probe: can the stack's own credential read roles? ----------------------
if python3 - "$ADMIN_EMAIL" "$ADMIN_PW" <<'PY' >/dev/null 2>&1
import base64, json, sys, urllib.request
email, pw = sys.argv[1], sys.argv[2]
body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
                   "methodCalls": [["x:Role/get", {}, "c1"]]}).encode()
req = urllib.request.Request("http://127.0.0.1:8080/jmap/", data=body, headers={
    "Content-Type": "application/json",
    "Authorization": "Basic " + base64.b64encode(f"{email}:{pw}".encode()).decode()})
out = json.load(urllib.request.urlopen(req, timeout=10))
name = out["methodResponses"][0][0]
raise SystemExit(0 if name != "error" else 1)
PY
then
  log "admin credential already holds the management permissions"
  exit 0
fi

log "admin account lacks management permissions, repairing"

RECOVERY_PW=$(openssl rand -hex 16)
STARTED_SERVICE=0
TEMP_PID=""

cleanup() {
  if [ -n "$TEMP_PID" ] && kill -0 "$TEMP_PID" 2>/dev/null; then
    kill "$TEMP_PID" 2>/dev/null || true
    wait "$TEMP_PID" 2>/dev/null || true
  fi
  if [ "$STARTED_SERVICE" = 1 ]; then
    systemctl start stalwart.service >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT INT TERM

systemctl stop stalwart.service || true
for _ in $(seq 1 30); do
  systemctl is-active --quiet stalwart.service || break
  sleep 1
done
STARTED_SERVICE=1

# Throwaway instance on the same data store: recovery admin plus the flag that
# adds the missing permissions to the default roles at startup.
runuser -u stalwart -- env \
  "STALWART_RECOVERY_ADMIN=admin:$RECOVERY_PW" \
  "STALWART_UPDATE_ROLE_PERMISSIONS=true" \
  "SSL_CERT_FILE=$TLS_CERT_FILE" \
  /usr/local/bin/stalwart --config "$CONFIG" >>"$LOG" 2>&1 &
TEMP_PID=$!

ready=0
for _ in $(seq 1 60); do
  if curl -fsS -m 2 -o /dev/null http://127.0.0.1:8080/healthz/ready 2>/dev/null; then ready=1; break; fi
  sleep 2
done
if [ "$ready" != 1 ]; then
  log "the recovery instance did not come up, see $LOG"
  exit 1
fi

# Promote the stack's admin account to System Administrator (Admin implies
# System Administrator plus User, see Stalwart's default role sets).
if ! python3 - "$RECOVERY_PW" "$ADMIN_EMAIL" <<'PY' | tee -a "$LOG"
import base64, json, sys, urllib.error, urllib.request

rec_pw, admin_email = sys.argv[1], sys.argv[2].strip().lower()
local, domain = admin_email.split("@", 1)
auth = "Basic " + base64.b64encode(f"admin:{rec_pw}".encode()).decode()


def call(method, args):
    body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
                       "methodCalls": [[method, args, "c1"]]}).encode()
    req = urllib.request.Request("http://127.0.0.1:8080/jmap/", data=body, headers={
        "Content-Type": "application/json", "Authorization": auth})
    with urllib.request.urlopen(req, timeout=30) as resp:
        out = json.load(resp)
    name, payload, _ = out["methodResponses"][0]
    if name == "error":
        raise SystemExit(f"{method} answered {payload}")
    return payload


domains = call("x:Domain/get", {"ids": None, "properties": ["name"]})["list"]
domain_ids = {d["name"].lower(): d["id"] for d in domains}
if domain not in domain_ids:
    raise SystemExit(f"domain {domain} is not on this server: {sorted(domain_ids)}")

accounts = call("x:Account/get", {"ids": None, "properties": ["name", "domainId", "roles"]})["list"]
match = [a for a in accounts
         if a["name"].lower() == local and a.get("domainId") == domain_ids[domain]]
if not match:
    raise SystemExit(f"account {admin_email} not found")
account = match[0]
roles = account.get("roles") or {}
if roles.get("@type") == "Admin":
    print(f"mailstack-repair: {admin_email} already has the Admin role")
    raise SystemExit(0)

updated = call("x:Account/set", {"update": {account["id"]: {"roles": {"@type": "Admin"}}}})
if updated.get("notUpdated"):
    raise SystemExit(f"x:Account/set refused: {updated['notUpdated']}")
print(f"mailstack-repair: {admin_email} promoted to Admin")
PY
then
  log "could not promote $ADMIN_EMAIL, see $LOG"
  exit 1
fi

# Roles the flag added are already persisted; drop the throwaway instance.
kill "$TEMP_PID" 2>/dev/null || true
wait "$TEMP_PID" 2>/dev/null || true
TEMP_PID=""
for _ in $(seq 1 30); do
  curl -fsS -m 2 -o /dev/null http://127.0.0.1:8080/healthz/ready 2>/dev/null || break
  sleep 1
done

systemctl start stalwart.service || true
STARTED_SERVICE=0

for _ in $(seq 1 60); do
  if curl -fsS -m 2 -o /dev/null http://127.0.0.1:8080/healthz/ready 2>/dev/null; then break; fi
  sleep 2
done

# Final check: the stack's own credential must now be allowed to read roles.
if python3 - "$ADMIN_EMAIL" "$ADMIN_PW" <<'PY' >/dev/null 2>&1
import base64, json, sys, urllib.request
email, pw = sys.argv[1], sys.argv[2]
body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
                   "methodCalls": [["x:Role/get", {}, "c1"]]}).encode()
req = urllib.request.Request("http://127.0.0.1:8080/jmap/", data=body, headers={
    "Content-Type": "application/json",
    "Authorization": "Basic " + base64.b64encode(f"{email}:{pw}".encode()).decode()})
out = json.load(urllib.request.urlopen(req, timeout=15))
raise SystemExit(0 if out["methodResponses"][0][0] != "error" else 1)
PY
then
  log "admin credential now holds the management permissions"
else
  log "the admin credential is still refused, see $LOG"
  exit 1
fi
