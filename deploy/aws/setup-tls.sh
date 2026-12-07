#!/usr/bin/env bash
# Educlawd CRM · put the app on the web behind nginx, with a real certificate.
#
#   sudo bash setup-tls.sh 13-234-56-78.sslip.io      # free hostname for an Elastic IP
#   sudo bash setup-tls.sh crm.educlawd.com           # your own subdomain
#   sudo bash setup-tls.sh --http-only                # plain HTTP on the IP (see the warning)
#
# A certificate authority will not issue for a bare IP address, and without
# HTTPS the browser refuses to register a service worker — which means no
# installed app, no offline, and no push notifications. sslip.io costs nothing
# and resolves straight to your IP, so the app keeps all three.
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
HOST=${1:-}
[ -n "$HOST" ] || { echo "Usage: sudo bash setup-tls.sh <hostname>|--http-only"; exit 1; }
say(){ printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }

write_site(){ # $1 = server_name
  sed "s/__SERVER_NAME__/$1/g" /opt/educlawd/deploy/aws/nginx-educlawd.conf >/etc/nginx/sites-available/educlawd
  ln -sf /etc/nginx/sites-available/educlawd /etc/nginx/sites-enabled/educlawd
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl reload nginx
}

if [ "$HOST" = "--http-only" ]; then
  say "Serving over plain HTTP"
  write_site "_"
  echo
  echo "Live on http://<your Elastic IP>/"
  echo "Note: push notifications and Add to Home Screen will not work without HTTPS."
  exit 0
fi

say "nginx for $HOST"
write_site "$HOST"

IP=$(curl -fsS --max-time 5 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)
RES=$(getent hosts "$HOST" | awk '{print $1}' | head -1 || true)
if [ -n "$IP" ] && [ -n "$RES" ] && [ "$IP" != "$RES" ]; then
  echo
  echo "Careful: $HOST points at $RES but this instance is $IP."
  echo "Fix the DNS record (or the sslip.io hostname) before carrying on, or the certificate will fail."
  read -r -p "Continue anyway? [y/N] " go
  [ "${go:-n}" = "y" ] || exit 1
fi

say "Certificate from Let's Encrypt"
certbot --nginx -d "$HOST" --non-interactive --agree-tos --register-unsafely-without-email --redirect
systemctl reload nginx

say "Renewal"
systemctl list-timers snap.certbot.renew.timer certbot.timer --all 2>/dev/null | head -3 || true
certbot renew --dry-run

cat <<DONE

Live on https://$HOST/
Check it:  curl -s https://$HOST/health

DONE
