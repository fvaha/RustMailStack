#!/bin/sh
# One-shot post-upgrade steps, run by debian/postinst and install.sh:
#
#   mailstack-upgrade --fresh      first install of this package
#   mailstack-upgrade --upgrade    an earlier version is already on the host
#
# Everything here is idempotent: running it twice changes nothing the second
# time. Two jobs:
#
#  1. An earlier release created the admin account as a plain User, so Stalwart
#     refused every management call from IRIS (aliases and catch-all answered
#     503 aliases_unavailable, /heartbeat stayed degraded), and its default
#     roles lack the permissions 1.1.0 and 1.2.0 introduced (passkeys, mail
#     rules, junk lists, calendar settings, Exchange). mailstack-repair stops
#     the service once, fixes both through a throwaway instance with a recovery
#     admin, and starts it again. It is a no-op when the credential is fine.
#  2. IRIS 0.5 manages mail aliases and per-domain catch-alls through Stalwart's
#     management API, which needs an admin credential. Seed it once from the
#     password the installer generated.
set -eu

MODE="${1:---upgrade}"
case "$MODE" in
  --fresh|--upgrade) ;;
  *) echo "usage: mailstack-upgrade --fresh|--upgrade" >&2; exit 2 ;;
esac

IRIS_ENV=/etc/iris/iris.env
ENV_FILE=/etc/mailstack/mailstack.env
CREDS=/etc/mailstack/admin.credentials

# ---- 1. Stalwart roles and the admin account --------------------------------
if [ "$MODE" = "--upgrade" ]; then
  /usr/local/sbin/mailstack-repair ||
    echo "mailstack-upgrade: repair failed, see /var/log/stalwart/repair.log" >&2
fi

# ---- 2. IRIS management credential -----------------------------------------
if [ -f "$CREDS" ] && [ -f "$IRIS_ENV" ]; then
  if ! grep -q '^STALWART_ADMIN_PASSWORD=' "$IRIS_ENV" 2>/dev/null; then
    _domain=$(sed -n 's/^MAIL_DOMAIN=//p' "$ENV_FILE" 2>/dev/null | head -1)
    _user=$(sed -n 's/^MAIL_ADMIN_EMAIL=//p' "$ENV_FILE" 2>/dev/null | head -1)
    [ -n "$_user" ] || _user="admin@${_domain:-example.com}"
    {
      echo "# Stalwart management API, used for aliases and per-domain catch-alls."
      echo "# Seeded from /etc/mailstack/admin.credentials on upgrade; update this"
      echo "# line too if the admin password is changed in Stalwart."
      echo "STALWART_MANAGEMENT_URL=http://127.0.0.1:8080"
      echo "STALWART_ADMIN_USER=$_user"
      echo "STALWART_ADMIN_PASSWORD=$(cat "$CREDS")"
    } >> "$IRIS_ENV"
    chown root:iris "$IRIS_ENV"
    chmod 640 "$IRIS_ENV"
    echo "mailstack-upgrade: IRIS aliases and catch-all are wired to the Stalwart admin credential"
  fi
fi

# ---- 3. Attachment inspection ----------------------------------------------
if [ -x /usr/local/bin/mailxrayd ] && [ -f "$IRIS_ENV" ]; then
  if ! grep -q '^MAILXRAY_URL=' "$IRIS_ENV" 2>/dev/null; then
    {
      echo
      echo "# Attachment inspection: the loopback mailxrayd this package installs."
      echo "MAILXRAY_URL=http://127.0.0.1:8377"
    } >> "$IRIS_ENV"
    chown root:iris "$IRIS_ENV"
    chmod 640 "$IRIS_ENV"
    echo "mailstack-upgrade: IRIS will show attachment verdicts from mailxrayd"
  fi
fi

exit 0
