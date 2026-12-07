#!/usr/bin/env bash
# Educlawd CRM · pull the latest main and restart. This is the "push" step,
# the way Railway's auto-deploy used to be.
#
#   sudo bash /opt/educlawd/deploy/aws/deploy.sh
#
set -euo pipefail

APP_USER=educlawd
APP_DIR=/opt/educlawd

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
say(){ printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }

# Follows whichever branch the clone is on, so this keeps working if the deploy
# files sit on a branch for a while. Override with BRANCH=... to switch.
BRANCH=${BRANCH:-$(git -C "$APP_DIR" rev-parse --abbrev-ref HEAD)}
[ -n "$BRANCH" ] && [ "$BRANCH" != "HEAD" ] || BRANCH=main

say "Fetching $BRANCH"
BEFORE=$(git -C "$APP_DIR" rev-parse --short HEAD)
sudo -u "$APP_USER" git -C "$APP_DIR" fetch --depth 1 origin "$BRANCH"
sudo -u "$APP_USER" git -C "$APP_DIR" reset --hard FETCH_HEAD
AFTER=$(git -C "$APP_DIR" rev-parse --short HEAD)
echo "$BEFORE -> $AFTER"
[ "$BEFORE" = "$AFTER" ] && echo "(already up to date)"

say "Dependencies"
sudo -u "$APP_USER" bash -lc "cd '$APP_DIR' && npm ci --omit=dev --no-audit --no-fund"

say "Restarting"
systemctl restart educlawd
sleep 2

for i in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS --max-time 3 http://127.0.0.1:3000/health | grep -q '"ok":true'; then
    echo "Healthy. Now on $AFTER."
    exit 0
  fi
  sleep 2
done

echo "It did not come back healthy. Last 40 log lines:" >&2
journalctl -u educlawd -n 40 --no-pager >&2
exit 1
