#!/bin/sh
# Started as mailstack-roles-applied.service after an upgrade, while the
# role-permissions drop-in written by mailstack-upgrade is in effect: waits for
# Stalwart to answer, records that the default roles were updated, then removes
# the drop-in so later starts do not set STALWART_UPDATE_ROLE_PERMISSIONS again.
# Runs as root: the Stalwart unit itself cannot write /etc or reload systemd.
set -u

DROPIN=/etc/systemd/system/stalwart.service.d/role-permissions.conf
MARK=/var/lib/stalwart/.mailstack-role-permissions

[ -f "$DROPIN" ] || exit 0

# Stalwart applies the permissions while starting, after the data store is
# ready. Wait for the readiness probe so a crash loop does not burn the marker.
i=0
while [ "$i" -lt 60 ]; do
  if curl -fsS -m 2 http://127.0.0.1:8080/healthz/ready >/dev/null 2>&1; then
    break
  fi
  i=$((i + 1))
  sleep 2
done

: > "$MARK"
chown stalwart:stalwart "$MARK" 2>/dev/null || true
rm -f "$DROPIN"
systemctl daemon-reload >/dev/null 2>&1 || true
logger -t mailstack "default roles updated with the Stalwart 1.1/1.2 permissions" 2>/dev/null || true
exit 0
