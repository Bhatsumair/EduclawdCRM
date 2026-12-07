#!/usr/bin/env bash
# Educlawd CRM · nightly database dump, kept for 14 days.
# setup-server.sh installs this as /usr/local/bin/educlawd-backup and runs it
# from cron at 02:15. One instance holding the only copy of the data is the
# weak point of this setup, so this is the thing to keep an eye on.
set -euo pipefail

ENV_FILE=/etc/educlawd/env
DIR=/var/backups/educlawd
KEEP_DAYS=14

DST=$(sed -n 's/^MYSQL_URL=//p' "$ENV_FILE" | head -1)
[ -n "$DST" ] || { echo "No MYSQL_URL in $ENV_FILE"; exit 1; }
field(){ python3 - "$DST" "$1" <<'PY'
import sys,urllib.parse as u
p=u.urlparse(sys.argv[1]); f=sys.argv[2]
print({"user":u.unquote(p.username or ""),"pass":u.unquote(p.password or ""),
       "db":(p.path or "/").lstrip("/")}[f])
PY
}
U=$(field user); W=$(field pass); D=$(field db)

mkdir -p "$DIR"; chmod 750 "$DIR"
OUT="$DIR/educlawd-$(date +%Y%m%d-%H%M%S).sql.gz"

# With `set -e` a bare `cmd && VAR=...` would abort when the probe finds nothing, so use `if`.
GTID=""
if mysqldump --help 2>/dev/null | grep -q -- '--set-gtid-purged'; then GTID="--set-gtid-purged=OFF"; fi
mysqldump --user="$U" --password="$W" --single-transaction --quick \
  --no-tablespaces --routines --triggers $GTID \
  --default-character-set=utf8mb4 "$D" | gzip -9 >"$OUT"
chmod 600 "$OUT"

# mysqldump writes "Dump completed" as its last line, so that — not the file
# size — is what tells us the dump ran all the way through.
SZ=$(stat -c%s "$OUT")
if ! gunzip -c "$OUT" | tail -5 | grep -q 'Dump completed'; then
  echo "$(date -Is) backup did not finish — check it: $OUT ($SZ bytes)" >&2
  exit 1
fi

find "$DIR" -name 'educlawd-*.sql.gz' -mtime +$KEEP_DAYS -delete
echo "$(date -Is) wrote $OUT ($(numfmt --to=iec "$SZ"))"

# To copy these off the box as well, add an S3 bucket and uncomment:
# aws s3 cp "$OUT" "s3://YOUR-BUCKET/educlawd/" --storage-class STANDARD_IA
