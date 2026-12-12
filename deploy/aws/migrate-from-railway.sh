#!/usr/bin/env bash
# Educlawd CRM · copy the live database out of Railway and into this instance.
#
#   sudo bash migrate-from-railway.sh 'mysql://root:PASSWORD@HOST:PORT/railway'
#
# Use Railway's PUBLIC connection string (MySQL service -> Connect -> Public
# Network), not the internal one — this box is outside Railway's network.
#
# It dumps, imports, then counts the rows on both sides and tells you whether
# they match. Nothing on Railway is changed, so you can run it as often as you
# like and keep Railway running until you are happy.
set -euo pipefail

SRC=${1:-}
ENV_FILE=/etc/educlawd/env
WORK=/var/backups/educlawd
TABLES="crm_users crm_sessions crm_docs crm_kv crm_push crm_push_sent"

[ "$(id -u)" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
[ -n "$SRC" ] || { echo "Usage: sudo bash migrate-from-railway.sh 'mysql://user:pass@host:port/db'"; exit 1; }
say(){ printf '\n\033[1;36m==> %s\033[0m\n' "$1"; }

command -v mysqldump >/dev/null || { apt-get update -qq && apt-get install -y -qq mysql-client; }
# --set-gtid-purged exists in MySQL's mysqldump but not MariaDB's.
# With `set -e` a bare `cmd && VAR=...` would abort when the probe finds nothing, so use `if`.
GTID=""
if mysqldump --help 2>/dev/null | grep -q -- '--set-gtid-purged'; then GTID="--set-gtid-purged=OFF"; fi

# ---- pull the two connection strings apart -------------------------------
parse(){ # $1 = url, $2 = field
  python3 - "$1" "$2" <<'PY'
import sys,urllib.parse as u
p=u.urlparse(sys.argv[1]); f=sys.argv[2]
v={"user":u.unquote(p.username or ""),"pass":u.unquote(p.password or ""),
   "host":p.hostname or "","port":str(p.port or 3306),"db":(p.path or "/").lstrip("/")}[f]
print(v)
PY
}
SH=$(parse "$SRC" host); SP=$(parse "$SRC" port); SU=$(parse "$SRC" user)
SW=$(parse "$SRC" pass); SD=$(parse "$SRC" db)
[ -n "$SD" ] || { echo "That URL has no database name on the end."; exit 1; }

DST=$(sed -n 's/^MYSQL_URL=//p' "$ENV_FILE" | head -1)
[ -n "$DST" ] || { echo "No MYSQL_URL in $ENV_FILE — run setup-server.sh first."; exit 1; }
DU=$(parse "$DST" user); DW=$(parse "$DST" pass); DD=$(parse "$DST" db)

mkdir -p "$WORK"; chmod 750 "$WORK"
STAMP=$(date +%Y%m%d-%H%M%S)
DUMP="$WORK/railway-$STAMP.sql"

src_mysql(){ mysql --host="$SH" --port="$SP" --user="$SU" --password="$SW" --protocol=TCP "$SD" "$@"; }
dst_mysql(){ mysql --user="$DU" --password="$DW" "$DD" "$@"; }

say "Checking we can reach Railway"
src_mysql -e "SELECT VERSION();" >/dev/null
echo "Connected to $SH:$SP/$SD"

say "Row counts on Railway"
BEFORE=$(for t in $TABLES; do
  n=$(src_mysql -N -B -e "SELECT COUNT(*) FROM \`$t\`" 2>/dev/null || echo "-")
  printf '%-16s %s\n' "$t" "$n"
done)
echo "$BEFORE"

say "Dumping"
mysqldump --host="$SH" --port="$SP" --user="$SU" --password="$SW" --protocol=TCP \
  --single-transaction --quick --no-tablespaces --routines --triggers \
  $GTID --default-character-set=utf8mb4 \
  --databases "$SD" --result-file="$DUMP"
chmod 600 "$DUMP"
# The dump recreates and selects the Railway database by name; point it at ours.
sed -i "s/\`$SD\`/\`$DD\`/g; s/^USE \`$DD\`;/USE \`$DD\`;/" "$DUMP"
du -h "$DUMP" | awk '{print "Dump is " $1}'

say "Keeping a copy of what is here now, just in case"
mysqldump --user="$DU" --password="$DW" --single-transaction --quick --no-tablespaces \
  $GTID "$DD" >"$WORK/before-import-$STAMP.sql" 2>/dev/null || true
chmod 600 "$WORK/before-import-$STAMP.sql" 2>/dev/null || true

say "Importing"
dst_mysql <"$DUMP"

say "Row counts here"
OK=yes
for t in $TABLES; do
  a=$(src_mysql -N -B -e "SELECT COUNT(*) FROM \`$t\`" 2>/dev/null || echo "-")
  b=$(dst_mysql -N -B -e "SELECT COUNT(*) FROM \`$t\`" 2>/dev/null || echo "-")
  if [ "$a" = "$b" ]; then printf '%-16s %-8s match\n' "$t" "$b"
  else printf '%-16s %-8s MISMATCH (Railway has %s)\n' "$t" "$b" "$a"; OK=no; fi
done

say "Checks"
dst_mysql -N -B -e "SELECT CONCAT('admins: ', COUNT(*)) FROM crm_users WHERE role='admin';" 2>/dev/null || true
dst_mysql -N -B -e "SELECT CONCAT('push keys carried over: ', IF(COUNT(*)>0,'yes','no')) FROM crm_kv WHERE k LIKE 'vapid%';" 2>/dev/null || true

if [ "$OK" = yes ]; then
  cat <<DONE

Every table matches. Dump kept at $DUMP

Next:
  sudo systemctl restart educlawd
  curl -s localhost:3000/health

Leave Railway running until you have signed in to the new one and looked around.
DONE
else
  echo
  echo "Some tables do not match. Nothing on Railway was touched — read the list above before going further."
  exit 1
fi
