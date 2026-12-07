# Moving Educlawd CRM from Railway to AWS

One EC2 instance runs everything: the Node app, MySQL, and nginx in front with
a real certificate. Railway keeps running untouched the whole way through, so
there is no moment where you have nowhere to go back to.

Budget about an hour, most of it waiting for things to install.

---

## What you end up with

```
        https://<ip>.sslip.io
                 |
            nginx :443          TLS, renews itself
                 |
         Node app :3000         systemd, restarts on crash and on boot
                 |
          MySQL :3306           localhost only, never exposed
                 |
      nightly dump -> /var/backups/educlawd
```

Roughly **$13–16 a month**: `t4g.small` is about $12, the 20 GB disk about $1.60,
and the Elastic IP is free while it is attached to a running instance.

---

## 1 · Launch the instance

EC2 → **Launch instance**.

| | |
|---|---|
| Name | `educlawd-crm` |
| AMI | **Ubuntu Server 24.04 LTS**, architecture **64-bit (Arm)** |
| Instance type | **t4g.small** (2 vCPU, 2 GB) |
| Key pair | create one, download the `.pem`, keep it safe |
| Storage | **20 GiB gp3** |

Pick the region closest to you — `ap-south-1` (Mumbai) if you are in India.

`t4g.micro` at 1 GB is half the price and will run this, but MySQL and Node
together on 1 GB leaves very little headroom. Start at `small`; you can resize
down later from a stopped instance if it looks idle.

### Security group

Three rules, nothing more. **3306 is not on this list** — MySQL only ever
listens on localhost, so nothing outside the box can reach it.

| Type | Port | Source |
|---|---|---|
| SSH | 22 | **My IP** |
| HTTP | 80 | Anywhere `0.0.0.0/0` |
| HTTPS | 443 | Anywhere `0.0.0.0/0` |

Port 80 has to be open to the world even though everything redirects to HTTPS —
Let's Encrypt proves you own the host by fetching a file over plain HTTP.

### Elastic IP

EC2 → **Elastic IPs** → Allocate → Associate with the instance.

Without this the public IP changes every time the instance stops, which would
break both your certificate and every phone with the app installed. Do it now.

---

## 2 · Set the box up

```bash
ssh -i educlawd.pem ubuntu@<elastic-ip>

git clone https://github.com/Bhatsumair/EduclawdCRM.git /tmp/crm
sudo bash /tmp/crm/deploy/aws/setup-server.sh
```

Ten minutes or so. It installs Node 20, MySQL 8 and nginx, makes the `educlawd`
database and a user for it, clones the app to `/opt/educlawd`, and writes the
settings to `/etc/educlawd/env` — which is root-only, because it holds the
database password. It generates that password itself; you never have to pick one.

Run it twice if something fails half way. It checks before it changes anything,
and it will not reset a password that already exists.

---

## 3 · Bring the data across

In Railway: **MySQL service → Connect → Public Network**, and copy the
connection string. It has to be the *public* one — the internal
`mysql.railway.internal` address only resolves inside Railway.

```bash
sudo bash /opt/educlawd/deploy/aws/migrate-from-railway.sh \
  'mysql://root:PASSWORD@monorail.proxy.rlwy.net:12345/railway'
```

It dumps all six tables, imports them, then counts the rows on both sides and
prints them next to each other. Every line should say `match`. It also saves a
copy of whatever was here before importing, so a bad run is recoverable.

Nothing on Railway is modified, so you can run this again later to pick up
anything that changed while you were setting up.

> **Starting empty instead?** Skip this, put `ADMIN_PASSWORD=something` in
> `/etc/educlawd/env`, start the app, sign in, then delete the line and restart.

---

## 4 · Start it

```bash
sudo systemctl start educlawd
curl -s localhost:3000/health          # {"ok":true}
sudo journalctl -u educlawd -n 20      # "Educlawd CRM running on port 3000"
```

---

## 5 · Put it on the web, with HTTPS

You said no custom domain, so use **sslip.io**: it resolves any
`1-2-3-4.sslip.io` straight to `1.2.3.4`, costs nothing, needs no account, and
Let's Encrypt will issue a certificate for it.

Write your Elastic IP with dashes instead of dots:

```bash
# Elastic IP 13.234.56.78  ->  13-234-56-78.sslip.io
sudo bash /opt/educlawd/deploy/aws/setup-tls.sh 13-234-56-78.sslip.io
```

That configures nginx, fetches the certificate, turns on the redirect from HTTP,
and checks that renewal works. Certbot renews on its own from then on.

Open `https://13-234-56-78.sslip.io` and sign in.

**Why not just the IP.** No certificate authority will issue for a bare IP
address, and without HTTPS the browser refuses to register a service worker —
which is what makes the app installable, work offline, and receive push
notifications. The sslip.io hostname keeps all three for free.

If you ever want your own name, it is one DNS record (`crm.educlawd.com` → the
Elastic IP) and then `sudo bash setup-tls.sh crm.educlawd.com`.

---

## 6 · Check it over before you switch

Work through this on the new address:

- [ ] Sign in as admin, and as a sales member
- [ ] Schools, Tasks, Contacts, Deals all list what you expect
- [ ] Open a school — timeline, contacts, deal, payment plan
- [ ] Add a task, complete it, check it lands on the timeline
- [ ] Team Insights — counts match what Railway shows
- [ ] Download a sheet, change a cell, upload it back
- [ ] Finance and School Network (admin only)
- [ ] On your phone: Add to Home Screen, then **turn notifications on again**
- [ ] Create a task due in ~20 minutes and wait for the push

---

## 7 · Cut over

Once that checklist is clean:

1. Tell the team the new address.
2. Everyone removes the old installed app and installs from the new one.
3. **Everyone turns notifications on again** — see the note below.
4. Leave Railway running a week or two, then take a final dump and delete it.

### What breaks when the address changes — and why

A browser keeps a site's service worker, its storage and its push subscription
against the **origin**, so `your-app.up.railway.app` and
`13-234-56-78.sslip.io` are two unrelated sites as far as the phone is
concerned. The data is all on the server, so nothing is lost, but every phone
has to install the app again and switch notifications back on. There is no way
round this short of moving a domain you already own.

The VAPID keys themselves do travel with the database — they live in `crm_kv`
and come across in the dump — so the server side needs no attention.

---

## Running it from here on

```bash
# deploy whatever is on main  (this replaces Railway's auto-deploy)
sudo bash /opt/educlawd/deploy/aws/deploy.sh

# logs, live
sudo journalctl -u educlawd -f

# restart / status
sudo systemctl restart educlawd
sudo systemctl status educlawd

# backups
ls -lh /var/backups/educlawd/
sudo /usr/local/bin/educlawd-backup          # run one now
```

A push to `main` no longer deploys by itself. Run `deploy.sh` over SSH after a
push — it pulls, reinstalls dependencies, restarts and waits for `/health` to
come back, and shows you the logs if it does not.

### Restoring

```bash
gunzip -c /var/backups/educlawd/educlawd-YYYYMMDD-HHMMSS.sql.gz \
  | sudo mysql educlawd
sudo systemctl restart educlawd
```

---

## Worth knowing

**One box is one point of failure.** If the instance is lost, the data goes with
it unless a dump survives. Two things worth doing when you have a moment: turn
on **EBS snapshots** (EC2 → Lifecycle Manager → daily, keep 7), and uncomment
the S3 line at the bottom of `deploy/aws/backup.sh` so the dumps also leave the
machine.

**Keep an eye on memory** for the first few days — `free -h`. MySQL's buffer
pool is set to 256 MB, which suits a 2 GB box. If you drop to `t4g.micro`, lower
it in `/etc/mysql/mysql.conf.d/educlawd.cnf` and add a swap file.

**Security updates:** `sudo apt update && sudo apt upgrade` every month or so.
This is the part Railway used to do for you.

**`railway.json` stays in the repo.** It is ignored outside Railway, and it means
you can go back without any work if you need to.
