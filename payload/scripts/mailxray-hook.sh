#!/bin/sh
# Register the mailxrayd MTA hook with Stalwart, once.
#
# Stalwart consults the hook at DATA and the daemon answers accept, quarantine
# or reject, so attachments are inspected before delivery. Stalwart reads the
# hook list at startup, so a freshly created hook fires after the restart that
# follows this script (postinst and install.sh restart on every upgrade).
#
# Idempotent: a hook pointing at our URL is left alone. Runs only when the daemon
# and its binary are both present; a deployment without mailxray never calls it.
set -eu

IRIS_ENV=/etc/iris/iris.env
URL=http://127.0.0.1:8377/mta-hook

[ -x /usr/local/bin/mailxrayd ] || exit 0
[ -f "$IRIS_ENV" ] || exit 0

# The management credential the webmail itself uses; without it there is nothing
# to authenticate the JMAP call with.
ADMIN_USER=$(sed -n 's/^STALWART_ADMIN_USER=//p' "$IRIS_ENV" | head -1)
ADMIN_PW=$(sed -n 's/^STALWART_ADMIN_PASSWORD=//p' "$IRIS_ENV" | head -1)
BASE=$(sed -n 's/^STALWART_MANAGEMENT_URL=//p' "$IRIS_ENV" | head -1)
[ -n "$ADMIN_USER" ] && [ -n "$ADMIN_PW" ] || exit 0
[ -n "$BASE" ] || BASE=http://127.0.0.1:8080

# postinst calls this right after a restart, so wait for the server to answer
# before asking it anything (up to two minutes, then give up quietly: the next
# upgrade tries again).
i=0
while [ "$i" -lt 60 ]; do
  if curl -fsS -m 2 -o /dev/null "$BASE/healthz/ready" 2>/dev/null; then break; fi
  i=$((i + 1))
  sleep 2
done

out=$(ADMIN_USER="$ADMIN_USER" ADMIN_PW="$ADMIN_PW" BASE="$BASE" URL="$URL" python3 - <<'PY'
import base64, json, os, sys, urllib.error, urllib.request
user = os.environ["ADMIN_USER"]
pw = os.environ["ADMIN_PW"]
base = os.environ["BASE"].rstrip("/")
url = os.environ["URL"]
auth = "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode()


def call(method, args):
    body = json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
                       "methodCalls": [[method, args, "c1"]]}).encode()
    req = urllib.request.Request(base + "/jmap/", data=body,
                                 headers={"Content-Type": "application/json", "Authorization": auth})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            out = json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"mailstack-mailxray: JMAP answered HTTP {e.code}")
    name, payload, _ = out["methodResponses"][0]
    if name == "error":
        sys.exit(f"mailstack-mailxray: {method} answered {payload}")
    return payload


hooks = call("x:MtaHook/get", {"ids": None}).get("list", [])
if any(h.get("url") == url for h in hooks):
    print(f"mailstack-mailxray: hook {url} already registered")
    raise SystemExit(0)

res = call("x:MtaHook/set", {"create": {"h1": {
    "enable": {"else": "true"},
    "url": url,
    "stages": {"data": True},
    "timeout": 8000,
    # A dead inspector must not stop mail: the hook is skipped and the message is
    # delivered uninspected, which the health check reports. Flip to true for
    # "nothing arrives uninspected" at the cost of 451s while the daemon is down.
    "tempFailOnError": False,
}}})
if res.get("notCreated"):
    sys.exit(f"mailstack-mailxray: create refused: {res['notCreated']}")
print(f"mailstack-mailxray: registered hook {res['created']['h1']['id']} -> {url}")
PY
) || exit 1
printf '%s\n' "$out"

# Stalwart reads the hook list when it starts, so a hook created while the server
# is already running stays inert until the next start. Restart it here, once, when
# this run is the one that created the hook.
case "$out" in
  *"registered hook"*)
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet stalwart.service; then
      echo "mailstack-mailxray: restarting stalwart so the hook is loaded"
      systemctl restart stalwart.service || true
    fi
    ;;
esac
