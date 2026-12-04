#!/bin/sh
# One-shot post-upgrade steps, run by debian/postinst and install.sh:
#
#   mailstack-upgrade --fresh      first install of this package
#   mailstack-upgrade --upgrade    an earlier version is already on the host
#
# Everything here is idempotent: running it twice changes nothing the second
# time. Two jobs:
#
#  1. Stalwart 1.1 and 1.2 added permissions to the default roles (passkeys,
#     mail rules, junk lists, calendar settings, Exchange). Roles created by an
#     older version lack them, so the new admin and webmail features would be
#     refused with "forbidden". Stalwart adds them itself at startup when
#     STALWART_UPDATE_ROLE_PERMISSIONS=true; a drop-in sets that for exactly
#     one start and mailstack-roles-applied removes it again.
#  2. IRIS 0.5 manages mail aliases and per-domain catch-alls through Stalwart's
#     management API, which needs an admin credential. Seed it once from the
#     password the installer generated; without it those endpoints answer
#     503 aliases_unavailable and nothing else is affected.
set -eu

MODE="${1:---upgrade}"
case "$MODE" in
  --fresh|--upgrade) ;;
  *) echo "usage: mailstack-upgrade --fresh|--upgrade" >&2; exit 2 ;;
esac

DROPDIR=/etc/systemd/system/stalwart.service.d
DROPIN="$DROPDIR/role-permissions.conf"
MARK=/var/lib/stalwart/.mailstack-role-permissions
IRIS_ENV=/etc/iris/iris.env
ENV_FILE=/etc/mailstack/mailstack.env
CREDS=/etc/mailstack/admin.credentials

# ---- 1. Stalwart default roles ---------------------------------------------
if [ "$MODE" = "--upgrade" ] && [ ! -f "$MARK" ]; then
  install -d -m 755 "$DROPDIR"
  cat > "$DROPIN" <<'EOF'
# Written by mailstack-upgrade: lets Stalwart add the 1.1/1.2 permissions to the
# default roles on the next start. mailstack-roles-applied.service deletes this
# file once the server is ready, so it applies exactly once.
[Service]
Environment=STALWART_UPDATE_ROLE_PERMISSIONS=true
EOF
  chmod 644 "$DROPIN"
  echo "mailstack-upgrade: default roles get the Stalwart 1.1/1.2 permissions on the next start"
fi
if [ "$MODE" = "--fresh" ] && [ ! -f "$MARK" ]; then
  # A fresh install bootstraps the roles from this binary, so they are current.
  install -d -o stalwart -g stalwart -m 750 /var/lib/stalwart 2>/dev/null || true
  : > "$MARK"
  chown stalwart:stalwart "$MARK" 2>/dev/null || true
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

exit 0
