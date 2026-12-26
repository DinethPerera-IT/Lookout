#!/usr/bin/env bash
# Install or update lookout-pause (see deploy/lookout-pause.sh). Run with sudo from the repo:
#   sudo deploy/install-pause.sh
# Installs /usr/local/sbin/lookout-pause, lookout-resume.service + .timer, and the pause drop-in
# on Lookout's four units. With no pause set the drop-in changes nothing. Nothing is started,
# stopped or enabled; only systemctl daemon-reload.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
UNITS=/etc/systemd/system
PAUSED_UNITS=(lookout.service lookout-watch.service lookout-dashboard.service lookout-investigate@.service)

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
[[ -f $UNITS/lookout.service ]] || { echo "run deploy/install.sh first" >&2; exit 1; }

# Same secrets file as the Lookout units (only KUMA_PUSH_URL is used).
ENV_FILE="${LOOKOUT_ENV_FILE:-$REPO/.env}"
[[ "$ENV_FILE" = /* && "$ENV_FILE" != *[[:space:]]* ]] || { echo "LOOKOUT_ENV_FILE must be an absolute path" >&2; exit 1; }

# 1. The command and its state directory.
bash -n "$REPO/deploy/lookout-pause.sh"
install -m 755 -o root -g root "$REPO/deploy/lookout-pause.sh" /usr/local/sbin/lookout-pause
install -d -m 755 -o root -g root /var/lib/lookout-pause

# 2. Resume timer + service, checked before systemd sees them.
rendered="$(mktemp -d)"
sed "s|@ENV_FILE@|$ENV_FILE|g" "$REPO/deploy/systemd/lookout-resume.service" > "$rendered/lookout-resume.service"
cp "$REPO/deploy/systemd/lookout-resume.timer" "$rendered/"
(cd "$rendered" && systemd-analyze verify lookout-resume.service lookout-resume.timer)
install -m 644 -o root -g root "$rendered/lookout-resume.service" "$rendered/lookout-resume.timer" "$UNITS/"
rm -rf "$rendered"

# 3. The pause condition on every Lookout unit.
for unit in "${PAUSED_UNITS[@]}"; do
  install -d -m 755 "$UNITS/$unit.d"
  install -m 644 -o root -g root "$REPO/deploy/systemd/pause.conf" "$UNITS/$unit.d/lookout-pause.conf"
done
systemctl daemon-reload
echo "installed. Nothing was started or stopped."
echo
/usr/local/sbin/lookout-pause status
