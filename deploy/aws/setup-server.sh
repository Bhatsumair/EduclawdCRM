#!/usr/bin/env bash
# Educlawd CRM · prepare a fresh Ubuntu 24.04 EC2 instance.
# Installs Node 20, MySQL 8 (listening on localhost only), nginx and certbot,
# creates the app user and database, and writes the service's env file.
# Safe to run again: every step checks before it changes anything.
#
#   sudo bash setup-server.sh
#
set -euo pipefail

APP_USER=educlawd
APP_DIR=/opt/educlawd
ENV_FILE=/etc/educlawd/env
DB_NAME=educlawd
DB_USER=educlawd
REPO=${REPO:-https://github.com/Bhatsumair/EduclawdCRM.git}
# Which branch to deploy. Override while the deploy files are not on main yet:
#   sudo BRANCH=claude/deals-stage-filter bash setup-server.sh
BRANCH=${BRANCH:-main}

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
say(){ printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }

say "Updating the package list"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates gnupg git ufw ripgrep ssl-cert ca-certificates

say "Node"
# Node 20 went end-of-life in April 2026, so install 24 (supported into 2028).
# Ubuntu 26.04 and later ship a recent enough nodejs of their own; on 24.04 the
# distro package is still 18, so fall back to NodeSource there.
have_node(){ command -v node >/dev/null && [ "$(node -v | cut -c2- | cut -d. -f1)" -ge 20 ] 2>/dev/null; }
if ! have_node; then
  CAND=$(apt-cache policy nodejs 2>/dev/null | awk '/Candidate:/{print $2}' | cut -d. -f1 | tr -cd '0-9')
  if [ -n "$CAND" ] && [ "$CAND" -ge 22 ] 2>/dev/null; then
    echo "Ubuntu ships Node $CAND — using that."
    apt-get install -y -qq nodejs npm
  else
    echo "Ubuntu ships Node ${CAND:-none} — installing Node 24 from NodeSource."
    curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
    apt-get install -y -qq nodejs
  fi
fi
have_node || { echo "Node 20 or newer did not install — see the output above."; exit 1; }
echo "node $(node -v), npm $(npm -v)"

MEM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
say "This box has ${MEM_MB} MB of memory"

say "Swap"
# MySQL and Node together need more headroom than a 1 GB box has to spare.
# Swap is never fast, but it is the difference between a slow minute and the
# kernel killing the database.
if [ "$MEM_MB" -lt 1800 ] && ! swapon --show=NAME --noheadings | grep -q .; then
  fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
  # Lean on RAM first; only fall back to swap under real pressure.
  sysctl -qw vm.swappiness=10
  grep -q '^vm.swappiness' /etc/sysctl.conf || echo 'vm.swappiness=10' >>/etc/sysctl.conf
  echo "Added a 2 GB swap file."
else
  echo "Swap not needed here, or already set up."
fi

say "MySQL 8"
apt-get install -y -qq mysql-server
# Only ever reachable from the instance itself; nothing is exposed to the internet.
# The memory settings are sized to the box: performance_schema alone costs
# around 200 MB, which is a fifth of a 1 GB instance and buys nothing here.
if [ "$MEM_MB" -lt 1800 ]; then
  POOL=96M; PERF=OFF; CONNS=25
else
  POOL=256M; PERF=ON; CONNS=60
fi
cat >/etc/mysql/mysql.conf.d/educlawd.cnf <<CNF
[mysqld]
bind-address            = 127.0.0.1
character-set-server    = utf8mb4
collation-server        = utf8mb4_unicode_ci
default-time-zone       = '+00:00'

# sized for ${MEM_MB} MB of memory
innodb_buffer_pool_size = $POOL
performance_schema      = $PERF
max_connections         = $CONNS
innodb_log_buffer_size  = 8M
innodb_flush_method     = O_DIRECT
table_open_cache        = 200
tmp_table_size          = 16M
max_heap_table_size     = 16M
CNF
systemctl enable --now mysql
systemctl restart mysql
echo "innodb_buffer_pool_size=$POOL  performance_schema=$PERF  max_connections=$CONNS"

say "Database and database user"
if [ -f "$ENV_FILE" ] && grep -q '^MYSQL_URL=' "$ENV_FILE"; then
  echo "$ENV_FILE already has MYSQL_URL — keeping the existing password."
  DB_PASS=$(sed -n 's#^MYSQL_URL=mysql://[^:]*:\([^@]*\)@.*#\1#p' "$ENV_FILE" | head -1)
  DB_PASS=$(printf '%b' "${DB_PASS//%/\\x}")
else
  DB_PASS=$(openssl rand -base64 30 | tr -d '/+=' | cut -c1-28)
fi
mysql --protocol=socket <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
FLUSH PRIVILEGES;
SQL

say "App user and folder ($BRANCH)"
id -u "$APP_USER" >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/$APP_USER --shell /usr/sbin/nologin "$APP_USER"
git config --global --add safe.directory "$APP_DIR" || true
if [ -d "$APP_DIR/.git" ]; then
  # Re-running with a different BRANCH should move the clone, not ignore it.
  git -C "$APP_DIR" remote set-url origin "$REPO"
  git -C "$APP_DIR" fetch --depth 1 origin "$BRANCH"
  git -C "$APP_DIR" checkout -B "$BRANCH" FETCH_HEAD
else
  rm -rf "$APP_DIR"
  git clone --depth 1 --branch "$BRANCH" "$REPO" "$APP_DIR"
fi
echo "on $(git -C "$APP_DIR" rev-parse --short HEAD) ($BRANCH)"
[ -f "$APP_DIR/server.js" ] || { echo "No server.js in $APP_DIR — wrong branch?"; exit 1; }
chown -R "$APP_USER:$APP_USER" "$APP_DIR"
# npm ci needs a lockfile; fall back so a branch without one still installs.
if [ -f "$APP_DIR/package-lock.json" ]; then
  sudo -u "$APP_USER" bash -lc "cd '$APP_DIR' && npm ci --omit=dev --no-audit --no-fund"
else
  echo "No package-lock.json on this branch — using npm install instead."
  sudo -u "$APP_USER" bash -lc "cd '$APP_DIR' && npm install --omit=dev --no-audit --no-fund"
fi

say "Service settings"
install -d -m 750 /etc/educlawd
if [ ! -f "$ENV_FILE" ]; then
  cat >"$ENV_FILE" <<ENV
# Educlawd CRM · read by systemd. Root only: it holds the database password.
MYSQL_URL=mysql://$DB_USER:$DB_PASS@127.0.0.1:3306/$DB_NAME
PORT=3000
APP_TZ=Asia/Kolkata
NODE_ENV=production
# Node will happily grow its heap to a quarter of the box; on a small instance
# that is memory MySQL needs more.
NODE_OPTIONS=--max-old-space-size=$([ "$MEM_MB" -lt 1800 ] && echo 192 || echo 384)
# Set this once to create the first admin on an empty database, then delete the
# line and restart. Leave it out when the data has been migrated across.
# ADMIN_PASSWORD=change-me
# ADMIN_USERNAME=educlawdcrm
ENV
fi
chmod 600 "$ENV_FILE"

say "Running the app as a service"
install -m 644 "$APP_DIR/deploy/aws/educlawd.service" /etc/systemd/system/educlawd.service
systemctl daemon-reload
systemctl enable educlawd

say "nginx and certbot"
apt-get install -y -qq nginx certbot python3-certbot-nginx
rm -f /etc/nginx/sites-enabled/default

say "Nightly database backup"
install -m 755 "$APP_DIR/deploy/aws/backup.sh" /usr/local/bin/educlawd-backup
install -d -m 750 /var/backups/educlawd
cat >/etc/cron.d/educlawd-backup <<'CRON'
# Educlawd CRM · dump the database every night at 02:15 IST
15 2 * * * root APP_TZ=Asia/Kolkata /usr/local/bin/educlawd-backup >/var/log/educlawd-backup.log 2>&1
CRON

say "Firewall"
# The EC2 security group is the real gate; this is a second lock on the box.
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null
ufw status | head -8

cat <<DONE

Ready. The database password is in $ENV_FILE (root only).

Next:
  1. Bring the data over:   sudo bash $APP_DIR/deploy/aws/migrate-from-railway.sh 'mysql://...railway public url...'
     Or, for a fresh start:  add ADMIN_PASSWORD to $ENV_FILE first.
  2. Start it:              sudo systemctl start educlawd && curl -s localhost:3000/health
  3. Put it on the web:     sudo bash $APP_DIR/deploy/aws/setup-tls.sh <hostname>

DONE
