# Moving Educlawd CRM from Railway to AWS

One EC2 instance runs everything: the Node app, MySQL, and nginx in front with
a real certificate. Railway keeps running untouched the whole way through, so
there is no moment where you have nowhere to go back to.

Budget about an hour, most of it waiting for things to install.

---

## What you end up with

```
        https://3-108-70-88.sslip.io
                 |
            nginx :443          TLS, renews itself
                 |
         Node app :3000         systemd, restarts on crash and on boot
                 |
          MySQL :3306           localhost only, never exposed
                 |
      nightly dump -> /var/backups/educlawd
```

This build runs about **$13 a month** in Mumbai on `t4g.small`:

| | `t4g.micro` | `t4g.small` |
|---|---|---|
| Instance | $4.09 | $8.18 |
| 12 GB gp3 disk | $1.10 | $1.10 |
| Public IPv4 address | $3.65 | $3.65 |
| **Total** | **~$8.84** | **~$12.93** |

Since February 2024 AWS charges $0.005/hour for **every** public IPv4 address,
including an Elastic IP attached to a running instance. It is unavoidable here —
the app has to be reachable — but it is the one line people forget, and on the
micro it is nearly half the bill.

The same thing in us-east-1 costs about $4/month more, because `t4g` is cheaper
in Mumbai than in Virginia.

---

## 1 · Launch the instance

EC2 → **Launch instance**.

| | |
|---|---|
| Name | `educlawd-crm` |
| AMI | **Ubuntu Server 24.04 LTS**, architecture **64-bit (Arm)** |
| Instance type | **t4g.small** (2 vCPU, 2 GB) |
| Key pair | create one, download the `.pem`, keep it safe |
| Storage | **12 GiB gp3** |
| Credit specification | **Standard** (untick "Unlimited") |

Region: **ap-south-1 (Mumbai)**. Check the selector in the top-right of the
console before you start — it keeps whichever region you used last, and it is
easy to build the whole stack somewhere else without noticing.

### Why micro, and why not nano

The `g` in `t4g` is Graviton, so these are already the cheap ARM instances.
Sized for two users and near-zero traffic:

| | Memory | ap-south-1 | Verdict |
|---|---|---|---|
| `t4g.nano` | 0.5 GB | ~$2.04/mo | Too tight. MySQL 8 on its own wants ~250 MB; add Node, nginx and Ubuntu and you are at the ceiling before a single request. It will swap constantly and eventually the kernel kills the database. |
| `t4g.micro` | 1 GB | ~$4.09/mo | Enough. Everything running comes to roughly 470 MB, so about half the box stays free. |
| **`t4g.small`** | **2 GB** | **~$8.18/mo** | **This build.** Twice the price of micro for headroom two users will not touch, but it removes any memory question. |

Those are on-demand prices from [Holori's ap-south-1 calculator](https://calculator.holori.com/aws/ec2/t4g.nano/ap-south-1);
check the [AWS pricing page](https://aws.amazon.com/ec2/pricing/on-demand/) for
your region, and the current free tier terms if the account is new.

`setup-server.sh` reads how much memory the box has and sizes MySQL to match —
on a 1 GB instance it turns `performance_schema` off, which alone saves about
200 MB, drops the buffer pool to 96 MB, caps Node's heap, and adds a 2 GB swap
file as a safety net. Nothing for you to set.

**Set the credit specification to Standard.** T instances default to Unlimited,
which silently bills extra if you ever burst past the baseline for long. At this
traffic you will never come close, and Standard means a runaway process shows up
as a slow server rather than a surprise invoice.

Resizing either way is easy later: stop the instance, change the type, start it
again. The disk, the Elastic IP and the data all stay as they are. So if this
box looks idle in a few months, dropping to `t4g.micro` halves the instance
line, and `setup-server.sh` would retune MySQL for it if you ever reran it.

**If the launch fails with "Insufficient capacity"**, that is AWS having no free
hardware of that type in the Availability Zone it picked — not a limit on your
account, so do not request a quota increase. Go back to Network settings, set
**Subnet** to a specific one to pin a different zone, and try again.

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

**Check the region before you associate.** The Elastic IP's *Network border
group* on the confirmation screen tells you where you actually are, and the
Public DNS gives it away too: `compute-1.amazonaws.com` is us-east-1, while
Mumbai reads `ap-south-1.compute.amazonaws.com`. The console keeps whichever
region you last used, so it is easy to build the whole thing in the wrong one.

**If you release an Elastic IP, release it properly.** An allocated address that
is not attached to anything still bills at the same $0.005/hour. Terminating the
instance does not release it.

---

## 2 · Set the box up

From PowerShell, in the folder holding the key. The two `icacls` lines are
Windows' equivalent of `chmod 400` — without them SSH refuses the key with
`UNPROTECTED PRIVATE KEY FILE`.

```powershell
icacls .\educlawd.pem /inheritance:r
icacls .\educlawd.pem /grant:r "$($env:USERNAME):(R)"
ssh -i .\educlawd.pem ubuntu@3.108.70.88
```

Say `yes` to the host fingerprint the first time. On a Mac or Linux it is
`chmod 400 educlawd.pem` instead, then the same `ssh` line.

Then on the instance:

```bash
git clone -b claude/deals-stage-filter https://github.com/Bhatsumair/EduclawdCRM.git /tmp/crm
sudo bash /tmp/crm/deploy/aws/setup-server.sh
```

> The `-b` flag is needed while `deploy/aws/` lives only on that branch. Once it
> is merged to `main`, drop it. Check with `ls /tmp/crm/deploy/aws/` — seven
> files should be there.

Ten minutes or so. It installs Node 24, MySQL 8 and nginx, makes the `educlawd`
database and a user for it, clones the app to `/opt/educlawd`, and writes the
settings to `/etc/educlawd/env` — which is root-only, because it holds the
database password. It generates that password itself; you never have to pick one.

On the way it prints the memory it found and the MySQL settings it chose, so you
can see it recognised a small box:

```
==> This box has 963 MB of memory
==> Swap
Added a 2 GB swap file.
==> MySQL 8
innodb_buffer_pool_size=96M  performance_schema=OFF  max_connections=25
```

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
# Elastic IP 3.108.70.88  ->  3-108-70-88.sslip.io
sudo bash /opt/educlawd/deploy/aws/setup-tls.sh 3-108-70-88.sslip.io
```

That configures nginx, fetches the certificate, turns on the redirect from HTTP,
and checks that renewal works. Certbot renews on its own from then on.

Open `https://3-108-70-88.sslip.io` and sign in.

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
`3-108-70-88.sslip.io` are two unrelated sites as far as the phone is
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

**Keep an eye on memory** for the first week — `free -h` and `swapon --show`.
Expect roughly 470 MB in use on a 1 GB box and the swap file barely touched. If
swap is filling up, something is wrong; look at `sudo journalctl -u educlawd`
before reaching for a bigger instance. The settings live in
`/etc/mysql/mysql.conf.d/educlawd.cnf` if you want to adjust them.

**Security updates:** `sudo apt update && sudo apt upgrade` every month or so.
This is the part Railway used to do for you.

**`railway.json` stays in the repo.** It is ignored outside Railway, and it means
you can go back without any work if you need to.
