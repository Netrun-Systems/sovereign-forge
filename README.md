# sovereign-forge

A self-hosted Git forge and CI that you can stand up on a small cloud VM, or on a machine you own, with one command. It packages [Forgejo](https://forgejo.org) for private repositories, a CI runner beside it, and encrypted nightly off-site backups with a restore drill. It grew out of our own setup: a snapshot copy of our repositories on hardware we own, with encrypted nightly backups. The AWS path has now been deployed end to end on real infrastructure and destroyed again; the Azure path has not. See [Verification status](#verification-status) for exactly what has and has not been tested.

```
make aws        # Lightsail + S3        -> https://forge.example.com
make azure      # small VM + Blob       -> unverified, see Not checked
make local      # Docker Compose here   -> http://localhost:3000
```

Nothing in this repository is a secret. There is no hosted component and no account to create with us.

## Why

Three reasons people end up here:

- **Cost control.** A forge and its CI fit on one 2 GB machine. That is a flat monthly line you can read off an invoice, instead of per-seat and per-minute pricing that grows with the team.
- **Ownership.** Your repositories, your CI history and your backups sit in storage you control, encrypted with a key that never touches the server.
- **Reproducibility.** The machine is defined by files in this repo. Losing it costs you a restore, not a rebuild from memory.

The honest counter-argument is in [docs/CHOOSING.md](docs/CHOOSING.md). If your team lives in GitHub's ecosystem and nobody wants to patch a server, stay on GitHub.

## The cost argument, briefly

This is a kit, not a price list, so the numbers live in [docs/COSTS.md](docs/COSTS.md). The shape of the argument:

- One VM. On AWS Lightsail the 2 GB bundle is a flat monthly price with transfer included; the 4 GB bundle is double that. We pay $12 and $24 a month for those two bundles as of late 2026. Check current pricing before you rely on it.
- Object storage for backups is the only managed service in the design, because it is genuinely cheaper and more durable than anything you would run yourself. Weekly copies move to a cold tier on a schedule.
- If you already own hardware, the cheapest topology is the third one below. Our own forge runs on owned hardware; this kit exists for everyone who does not have a spare machine.

## Three topologies

| | Where | Host cost | TLS | Backups go to | Use it when |
|---|---|---|---|---|---|
| **AWS** | One Lightsail instance + static IP + firewall | Flat monthly bundle | Caddy + Let's Encrypt | S3 (versioned, lifecycle to Glacier Instant Retrieval), scoped IAM user | You are already on AWS, or want the simplest flat price |
| **Azure** (unverified) | One burstable Linux VM + NSG | Pay for the VM and disk | Caddy + Let's Encrypt | Blob (versioned, Cool then Archive), managed identity, no stored secret | You are already on Azure, want credential-less backups, and are prepared to finish an untested path: it has never been planned or applied, and we do not maintain it |
| **Local** | Any Linux box with Docker: a spare PC, a Proxmox container, a home server | Hardware you own | None by default | Anything rclone speaks, configured by you | You own hardware, or want to try it first |

All three run the same containers from the same compose files.

## Quickstart

You need: Terraform 1.5 or newer, `ssh`, `age`, `make`, bash 4.4 or newer (macOS ships 3.2: `brew install bash`), a DNS name you control, and (for the cloud paths) a logged-in cloud CLI. For `make local` you need Docker instead of Terraform.

**1. Make a backup key pair.** The private half stays with you and never goes on the server.

```bash
age-keygen -o identity.txt          # keep this safe, off the forge, out of git
age-keygen -y identity.txt          # prints the PUBLIC key (age1...) you put in tfvars
```

**2. Configure.**

```bash
cp terraform/aws/terraform.tfvars.example terraform/aws/terraform.tfvars   # or azure/
$EDITOR terraform/aws/terraform.tfvars    # forge_host, admin_email, ssh_public_key, admin_cidrs, age_recipient
```

**3. Run it.**

```bash
make aws        # or: make azure (unverified)
```

Terraform shows its plan and asks before applying. When it finishes, the command prints the address to point your DNS at, then waits (up to 15 minutes) for first boot, DNS and the certificate, and runs `scripts/verify.sh` against the result. Create the A record when it tells you to.

**4. Sign in.** The first administrator's random password is written to a root-only file on the host:

```bash
ssh ubuntu@<public_ip> sudo cat /root/forge-admin-credentials.txt     # azureuser@ on Azure
```

**5. Prove the backups work, once, now.**

```bash
ssh ubuntu@<public_ip> sudo systemctl start forge-backup.service
make restore-drill AGE_IDENTITY=./identity.txt BACKUP_ENV=./backup.env
```

`backup.env` for the drill is a file on your machine with `BACKUP_REMOTE` and the `RCLONE_CONFIG_FORGE_*` settings; see [RUNBOOK.md](RUNBOOK.md#restore-drill). A backup you have not restored from is a hope, not a backup.

For a local trial: `make local`, then open <http://localhost:3000>.

## CI engine: Forgejo Actions by default, Jenkins if you need it

The default is **Forgejo Actions**. It reads GitHub-Actions-compatible workflow YAML, so existing `.github/workflows` files port with little or no change. That is a real migration argument. In one of our repositories, more than 400 GitHub Actions runs have ended in `startup_failure` since 2026-04-25: run creation is refused upstream of the workflow file, so no job has started there since. Under Forgejo Actions the same YAML should get a runner and run; we have not yet tested that migration. It is also light: the runner is a single Go binary.

**Jenkins** is also fully wired up (`CI_ENGINE=jenkins`), and it is the right choice for teams with existing Jenkinsfiles or plugin dependencies that have no Actions equivalent. It is a JVM service with a real memory floor and a plugin-update cadence you need to own, so it needs a bigger instance: **4 GB** (Lightsail `medium_3_0`, Azure `Standard_B2s`), against **2 GB** (`small_3_0`, `Standard_B1ms`) for Forgejo Actions.

| CI path | AWS Lightsail | Azure | Why |
|---|---|---|---|
| Forgejo Actions | `small_3_0` (2 GB, 2 vCPU) | `Standard_B1ms` (2 GB, 1 vCPU) | Forgejo, PostgreSQL, Caddy, a Go runner and its Docker-in-Docker sidecar. A 2 GB swapfile is created as a safety margin. |
| Jenkins | `medium_3_0` (4 GB, 2 vCPU) | `Standard_B2s` (4 GB, 2 vCPU) | The same stack minus the runner, plus a Jenkins controller capped at a 1 GB heap and a 2 GB container limit. |

These sizes began as reasoned starting points. On 26 November 2026 we load-tested the AWS default (`small_3_0`) and one compute-optimized plan on throwaway Lightsail instances; the results are under [Verification status](#verification-status). In short: memory is not what limits a 2 GB instance, sustained CPU is. A `small_3_0` runs at full speed for about its first hour and then holds 0.4 vCPU, and while a build runs on the same box the forge's web pages slow from tens of milliseconds to seconds. The test was one afternoon on a few instances with synthetic repositories, a public open-source build, and no real multi-user load, so the sizes are still starting points. Watch memory, swap and CPU steal for a week on your own workload, and set `bundle_id` or `vm_size` accordingly. The reasoning for the default is in [docs/CHOOSING.md](docs/CHOOSING.md).

## What is in here

```
terraform/aws, azure      one root per cloud; modules/common holds what they must agree on
compose/                  Forgejo + Postgres + runner, Jenkins, Caddy; every image pinned by tag AND digest
cloud-init/               first-boot hardening, the backup timer, the bootstrap
scripts/                  backup, restore drill, GitHub mirror, post-deploy verification
tests/                    verify-heads.test.sh and mirror-from-github.test.sh: each script against a throwaway Forgejo; `make test` runs them all
.forgejo/workflows/ci.yml the kit's own CI, which doubles as a runner smoke test
```

Start with [ARCHITECTURE.md](ARCHITECTURE.md) for how it fits together and what the threat model is, [RUNBOOK.md](RUNBOOK.md) for day-2 operations, and [MIGRATION.md](MIGRATION.md) to move off GitHub and keep it as a mirror.

## What this does not do

Read this before you trust it with anything.

- **No high availability.** One machine. If it dies you restore from backup onto a new one; plan for that to take an hour or more and for up to a day of data loss (the backup runs nightly).
- **The runner shares a machine with the forge.** CI jobs run in a Docker-in-Docker sidecar, which is isolation, not a security boundary. Do not run untrusted pull requests on it. Put the runner on its own machine for anything public. See the threat model in [ARCHITECTURE.md](ARCHITECTURE.md). It is also a performance reason: in our load test the forge's pages were slow whenever a build ran on the same instance (see [Verification status](#verification-status)). The kit has no script for a separate runner machine, and that topology was not tested.
- **No monitoring or alerting stack.** `verify.sh`, systemd and the journal are what you get. A failed backup is a log line and a stale timestamp, not a page. Wire it to whatever you already use.
- **No outbound email.** SMTP is not configured, so there are no notification mails or password-reset links until you set it up in Forgejo.
- **No SSO, LDAP, or SAML.** Local accounts only. Self-registration is off.
- **No DNS automation.** You create the A record. That keeps the kit vendor-neutral and means a typo cannot take over a zone.
- **Jenkins has no agents.** The controller runs builds on its built-in node, which is fine for trusted private repositories and wrong for anything else.
- **Containers are not auto-updated.** Image tags and digests are pinned on purpose. The operating system patches itself; Forgejo, Postgres, Caddy and the runner are upgraded by you ([RUNBOOK.md](RUNBOOK.md#upgrade)).
- **Windows and macOS runners, container registry hosting, package registries, and Pages** are outside the scope of the default setup.
- **`make local` has no TLS.** It listens on plain HTTP at `http://localhost:3000`, bound to loopback.

## Verification status

What was checked, and what was not. Update this section when you test it somewhere new. Nothing here was run on GitHub Actions; GitHub Actions does not execute for this project.

Environment of the 2026-11-24 run: Windows 11, WSL2 Ubuntu 26.04 (bash 5.3.9, GNU Make 4.4.1, Docker Engine 29.1.3 and Compose 2.40.3 from WSL's own engine, run as root), rclone 1.76.0, age 1.2.1. Images as pinned in `compose/`: Forgejo 15.0.12, PostgreSQL 16.16, runner 13.2.2, Docker-in-Docker 27.5.1.

Environment of the 2026-11-25 run: the same WSL2 engine for everything marked "local" below, plus Caddy 2.11.9 and Jenkins 2.580.2-lts-jdk21 (Java 21.0.13) as pinned, Terraform 1.17.2 (installed in WSL, release checksum verified) and shellcheck 0.11.0. The first-boot checks ran on a throwaway QEMU/KVM guest on Proxmox VE 9.1.1 (2 vCPU, 4 GB RAM, 25 GB disk, kernel 6.8.0-147), booted from the checksum-verified Ubuntu 24.04.5 LTS cloud image, with the kit's rendered user-data delivered through cloud-init's NoCloud datasource. The guest has been destroyed.

Environment of the 2026-11-26 run, the first real cloud deployment: AWS us-east-1, account owner's own account, driven from WSL2 Ubuntu 26.04 with Terraform 1.17.2 (providers aws 5.100.0, random 3.9.1). One Lightsail `small_3_0` instance (2 GB / 2 vCPU) on Ubuntu 24.04.5, kernel 7.0.0-1014-aws, with a static IP, a public DNS record, a versioned S3 bucket (SSE-AES256, public access blocked) and a dedicated IAM user for backups. The stack was destroyed the same day and the DNS record deleted. Cost at most about $0.26, estimated from instance-hours across the final instance, one failed instance and three disposable probe instances; the billed figure was not read, because Cost Explorer lags about a day.

Environment of the 2026-11-28 runs: the tests ran in the same WSL2 engine as root (Docker Engine 29.1.3), each from a `git archive` of the commit extracted onto WSL's native filesystem so that files had their committed modes, against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, with shellcheck 0.11.0 and 0.9.0 and gitleaks 8.21.2 in containers. The runs against github.com were made on our own forge host, on hardware we own (bash 5.2.37, curl 8.14.1, git 2.47.3, jq 1.7, GNU coreutils 9.7), with our own organisation and tokens. Each change was then re-run and attacked by a second, independent pass before it was merged; what that pass found in the released kit is listed as bugs below, and what it left open that day is under [Defects left open on 2026-11-28, since fixed](#defects-left-open-on-2026-11-28-since-fixed), and what is open now is in [TODO.md](TODO.md).

### Checked, 2026-11-24

| Checked | How |
|---|---|
| `terraform fmt` and `terraform validate` clean for `aws/` and `azure/` | Terraform 1.17.2, providers aws 5.100.0, azurerm 4.81.0, random 3.9.1. Also run as the `terraform` job of the kit's own CI, on the runner this kit deploys: passed |
| Compose files parse and merge correctly for the local, cloud and Jenkins layouts, with the right profiles active | `docker compose config` (no containers started) |
| Rendered cloud-init bundle unpacks byte-for-byte | Rendered with Terraform, decoded and diffed. **The size half of this row was wrong and is withdrawn.** It claimed the render was under Lightsail's 16 KB limit; nothing had been submitted to Lightsail, and Lightsail's real ceiling turned out to be about 14.6 KB. The 14,809-byte render of the 2026-11-25 run sits inside the band where Lightsail's behaviour is untested. See the 2026-11-26 run |
| `make local` from an empty machine: Forgejo, PostgreSQL, Docker-in-Docker and the runner all up and healthy | `make local` exit 0 in about 70 s with a cold image cache, no Caddy |
| First administrator, API token, push and clone over HTTP and over SSH (port 2222) | The command `make local` prints, then `git push` / `git clone` against `localhost:3000` and `localhost:2222` |
| Forgejo Actions: a workflow runs on the runner, including `actions/checkout` | Two workflows pushed to a test repository, both succeeded. The kit's own `.forgejo/workflows/ci.yml` also passes both jobs (hygiene, with shellcheck 0.9.0 from Debian, and terraform) |
| `backup.sh` against real containers | Both artifacts built and encrypted, uploaded, read back and size/md5 verified, daily and weekly copies, to an rclone `local` remote |
| `restore.sh` drill, daily and weekly tiers, `--extract-to`, and failure with the wrong key | Run against that backup |
| Full restore per [RUNBOOK.md](RUNBOOK.md#full-restore) onto a fresh stack with newly generated secrets | Repository, branches, tag, issue and API token survived, `git fsck` clean, push works after `regenerate hooks`, runner re-registered per step 7 |
| `make destroy CLOUD=local PURGE=1`, then `make local` again | Containers, volumes and the runner registration are gone and the next `make local` registers a new runner |
| `mirror-from-github.sh`: dry run, mirror, re-run, archived repositories skipped, pull-request refs preserved | Against a stubbed GitHub API and local file origins, into the real local Forgejo. Not against github.com |
| `mirror-from-github.sh` safety options (2026-11-25): `--only-existing` creates nothing; a forge-only commit, a forge-only branch, rewritten GitHub history and a moved tag are each refused with exit 3 and nothing lost; `--overwrite-forge` still deletes forge-only refs; a bad token or an error on a later GitHub page aborts non-zero | 28 assertions (including a mixed-case GitHub name mirrored into a lowercase forge repo through a mixed-case owner) against a throwaway Forgejo 15.0.12 (SQLite) in WSL, a stubbed GitHub API and local file origins. Not against github.com. This was one run of a harness that is not in this repository; the committed assertions for the same options are under [Checked, 2026-12-16](#checked-2026-12-16-the-mirrors-safety-contract-and-make-test) |
| `mirror-from-github.sh` against github.com (2026-11-26 and 2026-11-27) | Our own organisation into our own forge, on hardware we own, with `--only-existing`. On 26 November it was run by hand. The first run refused one repository, exactly as the safety options intend: the forge held 24 branches that GitHub no longer had. We bundled the forge copy, checked that every one of those commits still existed on GitHub, removed the branches, and the second run mirrored all 43 with nothing refused; a head comparison afterwards found 43 matching and none different. On 27 November the nightly timer ran it unattended for the first time: 62 repositories listed, 43 mirrored, 13 archived ones skipped, 6 not on the forge left alone, 0 refused, 0 failed. Heads were not compared after that run; they were after the 2026-11-29 run (see [Checked, 2026-11-29](#checked-2026-11-29)). Not with `--lfs` |
| `shellcheck` on `scripts/` and `cloud-init/bootstrap.sh` | Clean with shellcheck 0.11.0 (container) and 0.9.0 (the version the CI job installs from Debian bookworm). Re-run clean with 0.11.0 on 2026-11-25 after the fixes below |
| Secret tripwire catches keys, private addresses and valued env files, and no longer prints the secret it found | `scripts/check-no-secrets.sh`, positive and negative |

### Checked, 2026-11-25

| Checked | How |
|---|---|
| Jenkins (`CI_ENGINE=jenkins`): the controller starts and stays healthy inside its 1 GB heap and 2 GB container cap | `CI_ENGINE=jenkins WITH_CADDY=false make local`. The container reported healthy and the log said "Jenkins is fully up and running". The JVM ran with `-Xms256m -Xmx1g`; the container used 593 MiB idle and 854 to 884 MiB after a plugin install, a restart and a pipeline build, against the 2 GiB cap, with 0 restarts and `OOMKilled=false`. Idle plus one trivial build only, not a load test |
| `jenkins/Jenkinsfile.example` runs to completion on the built-in node | The Pipeline suite, Git and Gitea plugins installed with `jenkins-plugin-cli`, the file pushed to the local Forgejo, a "Pipeline script from SCM" job with a credential: build result SUCCESS, with checkout, Build, Test and the post step all run. It FAILED the first time; see the bugs below. Forgejo webhooks, Multibranch jobs and external agents were not exercised. The stack was then destroyed with `PURGE=1` |
| `bootstrap.sh` on a clean Ubuntu 24.04 host, started by cloud-init's real first-boot sequence | The module's `user_data` output rendered with Terraform (14,809 bytes) and delivered as NoCloud user-data. `cloud-init status` reported `done`, the log ended "bootstrap complete" on the first attempt, with no errors. Five containers up (Forgejo and PostgreSQL healthy, runner registered, Docker-in-Docker, Caddy). The swapfile, ufw rules, fail2ban, unattended-upgrades, the metadata-endpoint DROP rule and the sshd hardening drop-in were all in effect |
| `/root/forge-admin-credentials.txt` and the secret files | Present as `0600 root:root`, as are `/opt/forge/compose/.env`, `/etc/forge/backup.env` and `/var/lib/forge/last-success`; `/var/backups/forge` is `0700` |
| `forge-backup.timer` and `forge-backup.service` install, and the timer fires the service | Both installed and the timer enabled by `bootstrap.sh`. To avoid waiting for 03:30, a temporary drop-in moved the timer to about two minutes ahead (and was then removed): the service started with `TriggeredBy: forge-backup.timer`, `Result=success`, exit 0, and `last-success` was written |
| The off-site artifact is encrypted and read back | Pointed at an rclone `local` remote on the guest, no cloud bucket. Both artifacts begin with the age header, are not readable as tar, the `.sha256` sidecars verify, and the script's own size and md5 read-back passed for all four objects. Copied off the guest, they decrypt with the private key that never touched it (the data archive lists the seeded repository, the dump contains the `repository` table) and a wrong key is refused |
| `verify.sh`, both halves, against a real host | On-box half: 15 PASS after the backup had run. Remote half, run from the guest against its own address with `--host forge.internal --ip <addr>`: ports 80, 443 and 2222 open, 3000 and 5432 closed, TLS verified, health endpoint 200, API reachable, registration closed. It exposed two bugs in the check itself (below), and it correctly turned FAIL when registration was deliberately opened on the guest |
| The stack comes back after a reboot | After the first reboot all five containers were up again (the data survived, the backup state was still recent) and the on-box half passed 14 of 15; the one FAIL was "sshd allows password authentication", which two further reboots, one of them sampled every 3 s from boot, never reproduced (`passwordauthentication no` each time). That single failure was explained by the 2026-11-26 run: a SIGPIPE under `pipefail`, in the check itself, not on the host. See the bugs below. The second reboot was only probed early, while containers were still starting, so full recovery was observed once |
| Caddy (`WITH_CADDY=true`) terminates TLS and proxies to Forgejo | With the internal name `forge.internal`, which Caddy serves from its own CA (`tls internal` is automatic for this name; the log says `"issuer":"local"`), both on the guest's bootstrap and on a cold local `WITH_CADDY=true make local`: HTTP/2 with a certificate from "Caddy Local Authority", chain verified when its root is trusted and `unable to get local issuer certificate` when it is not, port 80 answers 308 to HTTPS, HSTS and nosniff headers set and the `Server` header removed, zstd compression, the Forgejo login page reached through the proxy, port 3000 bound to loopback only, and a clone and push over HTTPS through Caddy. **Let's Encrypt issuance was not tested**: it needs a public IP and a public DNS record, and none was created |
| `terraform init -backend=false`, `validate` and `fmt -check` for `aws/` and `azure/` | Terraform 1.17.2, lock files unchanged by `init`, all clean, and clean again after the fix below |
| `terraform plan` for `aws/` | Read-only. Without credentials it stops at "No valid credential sources found". With a read-only session it first failed (bug below); after the fix: `Plan: 16 to add, 0 to change, 0 to destroy`, exit 0, no state file written. **No `apply` was run and nothing was created** |

### Bugs found and fixed by the 2026-11-25 run

| What was wrong | How it showed | Fix |
|---|---|---|
| `jenkins/Jenkinsfile.example` called `cleanWs()`, a Workspace Cleanup plugin step that the Pipeline suite does not provide | The build FAILED after its stages passed: `No such DSL method 'cleanWs'` | It uses core `deleteDir()`, and the header now says the file needs the Pipeline and Git plugins, because the controller image ships with none |
| `WITH_CADDY=true make local` wrote the Caddy compose layer but never started Caddy | It printed "forge is up at https://forge.internal/" with nothing listening on 80 or 443 | `forgectl.sh local` now runs `up -d caddy` when `WITH_CADDY=true`; confirmed on a cold re-run |
| `verify.sh` failed `/api/v1/version` on every host this kit builds | The kit sets `REQUIRE_SIGNIN_VIEW`, so the answer is `Only signed in user is allowed to call APIs.` | That answer now counts as the API responding and refusing anonymous callers |
| `verify.sh` failed the registration check on a host where registration is off | Forgejo answers `/user/sign_up` with 200 and the text "Registration is disabled" in place of the form, so status 200 was read as "open" | The body decides: the disabled notice passes, the sign-up form fails. Both were exercised |
| `terraform plan` (and so `apply`) for `aws/` died with `Output refers to sensitive values` on `user_data_bytes`, which `validate` cannot see | The rendered user-data embeds the backup key, so even its length is tainted as sensitive | The output in `terraform/aws/outputs.tf` is marked `sensitive = true` |
| `ARCHITECTURE.md` said the host copy of user-data is scrubbed after first boot, which is only partly true | After a real first boot `cloud-config.txt` and `obj.pkl` under `/var/lib/cloud/instances/` still hold the whole bundle, root-only, like `backup.env` | The documentation and the comment in `bootstrap.sh` now say so. Behaviour is unchanged: deleting cloud-init's own state was judged riskier than an exposure equal to `backup.env`'s |

### Checked, 2026-11-26 — a real deployment to AWS, then destroyed

| Checked | How |
|---|---|
| `forgectl.sh deploy aws` end to end, from `terraform apply` to a passing verify | 16 of 16 resources created, matching `Plan: 16 to add`. The final converged run reported `Apply complete! Resources: 0 added, 0 changed, 0 destroyed`, then verify 9/9 remote and 15/15 on-box, exit 0. Four separate defects had to be fixed before this worked at all; see the bugs below |
| First boot on real Lightsail, through Lightsail's own launch-script mechanism | `cloud-init status` reported `done` on Ubuntu 24.04.5 (kernel 7.0.0-1014-aws). `/root/forge-admin-credentials.txt` was `0600 root:root`, with the swapfile, ufw, fail2ban, unattended-upgrades and the sshd hardening drop-in all in effect. A container reaching 169.254.169.254 timed out while outbound traffic worked |
| Lightsail's real user-data ceiling | Measured rather than taken from the documentation. Lightsail refused 15,065 bytes with `Your user data launch script exceeds the 16 KB limit`; disposable probe instances accepted 14,500 bytes and refused 14,950, so the real ceiling is about 14.6 KB. The kit now renders 11,648 bytes, and a Terraform precondition fails above 14,000 |
| Let's Encrypt (ACME) issuance against a public name, with a fresh ACME account | Account on the Let's Encrypt production directory (id redacted). Challenge `tls-alpn-01` on port 443, validated from 7 Let's Encrypt vantage points in about 3 s. Observed off-box against the client's own trust store: verify return code 0, `CN=forge-drill.<company domain>` (hostname redacted; the record has since been removed), serial redacted, EC prime256v1, notBefore Nov 26 01:17:32 2026 GMT, notAfter Feb 24 01:17:31 2027 GMT, chain leaf then `CN=YE2` then `CN=Root YE`. `curl` with no `-k` returned 200 over HTTP/2, and port 80 answered 308. **Renewal was not waited for** |
| The backup timer on its own real schedule | No hand trigger, no drop-in, unit file mtimes unchanged since boot. Predicted next fire 03:39:44 UTC; it fired at 03:39:47 UTC, inside the randomised delay, with `TriggeredBy: forge-backup.timer`, `Result=success`, exit 0 and CPU 1.231 s, and scheduled the next for 2026-11-27 03:34:52 UTC |
| The S3 code path of `backup.sh`, with a real bucket and the deployed IAM key | Both artifacts built, encrypted, uploaded, read back and size/md5 verified. Bucket versioning Enabled, SSE AES256, public access blocked. Objects listed independently of the script: `daily/forge-data-20261126.tar.age` 171,240 B, `daily/forge-db-20261126.sql.gz.age` 34,137 B, and the two `.sha256` sidecars at 94 and 95 B. A forced weekly copy also worked |
| `restore.sh` from S3 | `restore.sh --date 20261126 --tier daily` printed `RESTORE DRILL PASS` with 1 repository. Daily and weekly tiers both passed, and a wrong key is refused |
| `verify.sh --ssh`, both halves, against a public host | 9 of 9 remote and 15 of 15 on-box, exit 0. The remote half covered ports 80, 443 and 2222 open and 3000 and 5432 closed, a verified public TLS handshake, the health endpoint at 200, the API refusing anonymous callers, and registration closed |
| fail2ban actually banning | Banned after 4 probes from a distinct source address, after which the port answered `Connection refused`; the ban was then lifted. The jail as previously shipped never banned at all, however many probes arrived; see the bugs below |
| unattended-upgrades actually installing | `curl` and `libcurl` were downgraded by hand, then `unattended-upgrade -v` reinstalled them from `noble-security` and also upgraded the kernel packages |
| `forgectl.sh destroy aws`, and the account afterwards | `Destroy complete! Resources: 16 destroyed.` with Terraform state at 0 entries. Confirmed from the account afterwards: Lightsail back to the two pre-existing instances with no leftover key pairs, snapshots or disks; S3 back to its four pre-existing buckets; the backup IAM user, its inline policy and its access key all answering `NoSuchEntity`. Local state, tfvars, the deployment's IAM key, the SSH key and the throwaway age identity were shredded, and the public DNS record was deleted |

### Bugs found and fixed by the 2026-11-26 run

Four of these made `make aws` impossible, and none of them was visible to `terraform validate`, to `docker compose config`, or to a complete local Docker run.

| What was wrong | How it showed | Fix |
|---|---|---|
| **Lightsail never executed the cloud-config, so the AWS path had never worked.** Lightsail wraps user-data in its own `#!/bin/sh` launch script, so every `#cloud-config` line ran as a shell command | cloud-init ended in error with `part-001: 17: package_update:: not found`, and nothing was installed | A new `cloud-init/lightsail-launch.sh.tftpl` performs the same first boot as a shell script, and the module exports `launch_script` and `launch_script_bytes`. Azure still uses the cloud-config, which has never been run |
| The 16 KB user-data limit in Lightsail's documentation is really about 14.6 KB | `CreateInstance` refused a 15,065-byte script | Comment-only and blank lines are stripped before submission, saving about 4 KB, and a Terraform precondition fails above 14,000 bytes |
| Replacing the instance orphaned its static IP and reset the firewall to the Lightsail default of 22 and 80 open to 0.0.0.0/0, silently discarding `admin_cidrs` | Seen after a `terraform apply -replace` of the instance | The IP attachment and the firewall now carry `replace_triggered_by`, and all three were confirmed to be replaced together |
| The backup IAM policy lacked `s3:GetObjectVersion`, which rclone needs to read an object back on a versioned bucket | Every upload logged a 403 and survived only on rclone's retry | The verb was added; uploads now log no errors. `s3:DeleteObjectVersion` is still deliberately absent |
| fail2ban never banned anything on Ubuntu 24.04: the jail watched `sshd.service`, but the journal records the unit as `ssh.service` | `Total failed: 0` and no bans, however many probes arrived | `bootstrap.sh` sets `journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd` |
| The intermittent "sshd allows password authentication" failure of the 2026-11-25 run was in the check, not the host | `grep -q` after a pipe, under `pipefail`, killed the writer with SIGPIPE | Restructured. It now passes every time: 6 of 6, and again in both final runs |
| Caddy falls back to ZeroSSL when Let's Encrypt validation fails, and registers a ZeroSSL account under `ADMIN_EMAIL` without saying so, while this kit's documentation says Let's Encrypt | Five Let's Encrypt failures while the name was still NXDOMAIN (`urn:ietf:params:acme:error:dns ... NXDOMAIN`), then an unannounced ZeroSSL account | Both Caddyfiles pin `acme_ca` to the Let's Encrypt directory, so a validation failure stays a failure instead of quietly becoming a different CA. Verified by adapting each file: exactly one issuer, module `acme`, at that directory |

### Measured, 2026-11-26 — a load test on throwaway Lightsail instances, then deleted

Environment: AWS us-east-1, driven from the command line, Ubuntu 24.04. Three throwaway instances over one afternoon, all deleted the same day (computed cost about $0.24 in total): one `small_3_0` ($12, 2 GB, 2 vCPU) for the first test, then a `c_large_1_0` ($42, 4 GB, 2 vCPU, compute-optimized) and a second `small_3_0` for a follow-up. The stack on the `small_3_0` boxes was this kit at `c409cd7`, unmodified, with Forgejo Actions, plain HTTP, no Caddy and no backup timer, on the kit's Docker Compose files rather than its Terraform path. The load came from scripts running on the instance itself against loopback, so client and server shared the same two vCPUs. The repository was synthetic (231 MiB, 301 commits, repacked once). The CI jobs were a synthetic memory-and-hash job and a build of a public open-source TypeScript monorepo (install, build, typecheck). **We did not run our own build on the kit.**

| Measured | Result |
|---|---|
| Idle footprint of Forgejo, PostgreSQL, the runner and Docker-in-Docker on `small_3_0` | 690 MB used of 1,905 MB (maximum 714 MB), 1 MB of swap, about 0.02 vCPU of CPU, over a 557-second window with the kit's 2 GiB swapfile |
| Sustained CPU on `small_3_0` | Both vCPUs ran at about 99% with no throttling for the first hour, then dropped abruptly to 0.4 vCPU (20% of the box) and stayed there for as long as we kept loading it, over an hour. Two separate instances were throttled 60.9 and 60.5 minutes after creation, although the second had done about 25 more vCPU-minutes of work, so the onset followed the clock and not the work done. A burstable plan tested for under about 70 minutes looks unthrottled. Lightsail's burst-capacity metrics read about 0% for the whole test, including while the box ran at 99%, so they are not an early warning on this plan; guest CPU steal (above 30% sustained) and the CPU-utilization metric pinned near 20% were |
| Sustained CPU on `c_large_1_0` ($42) | Synthetic two-vCPU load for 150 minutes: 99.9% busy, 0.00% steal, flat throughput, no throttle. This is raw CPU only. No CI job ran on this plan and its memory under a job was not measured |
| Forge cost per request, 231 MiB repository | A full clone cost about 3.0 server CPU-seconds at every concurrency from 1 to 20 clones, with 0 failures. A small push cost about 0.92. Forgejo's memory peaked at 189 MB with 20 concurrent clones and 735 MB with 20 concurrent pushers. On the throttled box, 20 pushers making 10 pushes each took 650 seconds, with a median of 63 seconds per push |
| CI jobs on a throttled `small_3_0` | The public TypeScript build took 808 seconds, peaked at 899 MB in its container and 433 MB of swap, with no out-of-memory kill. A synthetic 1.5 GB job ran in 579 seconds using about 1 GB of swap. Two of those at once (`capacity: 2`) both succeeded, each taking 2.66 times as long, which is 0.75 times the throughput of running them one after the other, with swap full and no out-of-memory kill. A second runner slot adds nothing on this plan |
| Forge web UI latency on `small_3_0` | Idle: 71 ms median, 229 ms 95th percentile, measured on the box. While a build ran on the same throttled box: **1.3 to 6.9 seconds at the median**, depending on the test. 6.9 seconds came from a single 180-second window of 75 requests. 1.3 to 1.5 seconds came from whole jobs with three simulated users browsing continuously (1.5 as the kit ships, 1.3 with the CPU and memory limits we tried). At full speed, before the throttle, pages answered in 85 to 93 ms during a build. So the slowness is the throttle, not the missing container limits. The limits recovered 10 to 15% of the delay and made the build 7% slower when throttled and 31% slower at full speed, so we do not recommend them as the fix |
| CI log size | 0.6 KB and 3.4 KB compressed on disk for two quiet jobs, and a 17 MB database after four runs. A noisy job was not tested |

**Calculated from those measurements, on assumed demand.** These are our arithmetic, not things we observed. They assume three CI runs per developer per working day at 13 minutes each (the mean build time on our own CI is 13.25 minutes; the three runs a day is our assumption), 21 working days a month, one runner slot, and 60% utilisation of business hours.

| Calculated | Result |
|---|---|
| Developers one `small_3_0` carries, human-only | About 7 on throughput alone (a single runner slot at 819 build-minutes per developer-month). About 2 to 3 if you want the pages to stay quick during builds. That second figure rests on the 1.3 to 6.9 second range above and on no latency target we can justify, so treat the true span as 2 to 7 |
| Monthly cost, human-only, cash only | About $14 at 5 developers (one $12 instance plus about $2 of backup storage at the kit's default retention for 2.5 GiB) and about $27 at 10 (two $12 instances, the runner on its own, plus backup). Operator time is not priced. At 5 developers on one instance, builds would slow the forge's pages as above |
| At our own CI volume | Our CI runs about 270 builds and 3,590 build-minutes a month for one operator working with agents (99 builds over 11.1 days). If each developer generated that much, 5 developers would produce about 17,700 build-minutes a month, more than a $12 runner holds, and the calculation puts the runner on the $42 compute-optimized plan, about $57 a month in total |

The separate-runner topology behind the $27 and $57 figures was not built or tested, and the kit has no script for it. Everything above 10 developers, and every plan larger than those named here, is extrapolation.

### Checked, 2026-11-28

| Checked | How |
|---|---|
| `mirror-from-github.sh` keeps both tokens off every `curl` and `git` argument list (2026-11-28): `--only-existing` mirrors the branches and tags of an existing repository and leaves one that is not on the forge alone; a forge copy holding a branch GitHub does not have is refused (exit 3) with the forge unchanged; a bad GitHub token and a refused forge credential exit 1; a missing repository is created and mirrored; PATH shims record the arguments of every `curl` and `git` the script starts, and the record holds the expected API and git calls and none of the tokens, their base64 forms or an authorization header; tokens containing a quote, a backslash, a space and a leading dash still authenticate. The same scenarios against the version before the change give identical log lines, summaries, exit codes and forge refs, and fail only the argument-list assertions | `tests/mirror-from-github.test.sh`: 40 assertions against a throwaway Forgejo 15.0.12 (SQLite) in WSL, a stubbed GitHub API, a stub forge API for the odd tokens (Forgejo issues its own tokens) and local file origins (`https://github.com/` rewritten to them). git passes its header through `GIT_CONFIG_*` in the environment and has never put a token in a URL or an argument. This test does not touch github.com, and `--lfs` is not covered; the runs on a real host are in the rows below |
| The 2026-11-28 `mirror-from-github.sh` behaves exactly like the version before it, apart from how `curl` receives the header | A one-off comparison by the independent pass, not kept in the repository: 29 scenarios against a fresh Forgejo 15.0.12 per version. Exit codes were identical. Output and the full forge state after every scenario were identical except one line number in an error message and the two corrected `--help` lines. Every request the forge received (125 API requests with headers and bodies, 241 git requests) and every request the GitHub stub received (71) was identical. The argument lists of all 1,836 programs started were identical once the old `-H` header argument is replaced by `-K -`: on the old version 202 `curl` calls carried a token and a process-table sampler saw one 1,483 times; on the new version both counts are 0. The scenarios included paths the committed test did not cover then (see [Checked, 2026-12-16](#checked-2026-12-16-the-mirrors-safety-contract-and-make-test) for what it covers now): two GitHub pages, a user-owned forge, `--include-archived`, a refused forced update, `--overwrite-forge`, and `--lfs` as far as a stand-in for `git-lfs` that records its arguments. 23 tokens with quotes, backslashes, spaces, a leading dash, `$`, `%` and `#` arrived byte-exact, and 28 failing-request cases gave the same exit code and output on both versions |
| The 2026-11-28 `mirror-from-github.sh` against github.com, as a dry run on a real host | `--only-existing --dry-run` on our own forge host with our real organisation and tokens. The first attempt exited 1 after 10 s because the host could not resolve `api.github.com`; it reached neither API. The second attempt exited 0 in 3 s: 62 repositories listed, 43 "would mirror", 6 not on the forge, 13 archived skipped, and nothing cloned, fetched, pushed or created. A sample of the process table during that run caught 3 `curl` command lines, none holding a token; the run makes about 50 short calls, so this is a sample and not a count. On that day no real mirror had run with this version yet (the first is under [Checked, 2026-11-29](#checked-2026-11-29)), and the request form used to create a repository was not exercised on the host |
| `verify-heads.sh`: all heads equal (exit 0); the forge behind GitHub on one branch, a branch only on the forge, and a moved tag (each a diff, exit 3, ref name and 12-character SHAs printed); a ref whose name only ends with `refs/heads/...` is ignored; a repository absent on the forge; an archived repository skipped (and counted as absent only with `--include-archived`); a refused forge credential, a bad GitHub token, an empty repository list and an error on a later GitHub page (exit 1); `--user` and `--forge-owner`; `--status-file` equal to the printed summary and mode 644, and replaced with a `summary: failed ...` line (not left holding the previous success) when the run stops before a summary, including on a misspelt option, an empty or non-JSON later page, and SIGTERM, SIGINT, SIGHUP and a closed stdout; an error outranking a diff (exit 1); tokens absent from the `curl` and `git` argument lists; forge refs, repository files and repository list byte-identical before and after | `tests/verify-heads.test.sh`: 89 assertions against a throwaway Forgejo 15.0.12 (SQLite) in WSL, a stubbed GitHub API and local file origins, run from a native Linux checkout at the committed file modes. This test does not touch github.com; the runs against it are in the next row |
| `verify-heads.sh` against github.com (2026-11-28), by hand | Our own organisation against our own forge, read-only, twice. First run: exit 1 in 58 s, 62 listed, 39 matching, 3 different, 1 error, 6 absent on the forge, 13 archived skipped; the error was the host failing to resolve `github.com` for one repository. Second run ten minutes later, after the clean-up in the next row: exit 3 in 43 s, 40 matching, 3 different, 0 errors. The three differences: one was the repository the nightly mirror had refused; one was a repository we had pushed to that morning, after the mirror ran, and the script printed the SHAs of exactly those pushes; the third had three branches that exist only on GitHub and a different default branch, which we did not investigate (GitHub had seven hours to move after the mirror). On that day it had not yet run unattended: it was wired in after our nightly mirror, and its first run inside the service was due on 2026-11-29 (result under [Checked, 2026-11-29](#checked-2026-11-29)), so the heads of an unattended mirror had not yet been compared straight after the run |
| The nightly mirror of 2026-11-28 (its second unattended run) refused one repository, and the refusal was cleared by hand | 62 repositories listed, 42 mirrored, 1 refused, exit 3. The forge held two branches GitHub no longer had: both were the heads of pull requests that had been squash-merged and whose branches were then deleted on GitHub. We bundled the forge copy (`git bundle verify`: complete history), confirmed both commits still existed on GitHub as pull-request heads, and deleted the two forge branches with `--force-with-lease` pinned to their SHAs. The forge went from 85 heads and tags to 83 and no other ref changed. The mirror had not run since, so "no longer refused" was not yet observed on that day; the next nightly run observed it (see [Checked, 2026-11-29](#checked-2026-11-29)) |
| The runnable scripts are executable on a native Linux clone | A clone onto a Linux filesystem (tmpfs in WSL) after the fix below: mode 755 on disk for the nine runnable scripts in `scripts/` and for `cloud-init/bootstrap.sh`, 644 for `scripts/lib.sh`; `./scripts/check-no-secrets.sh` exit 0, `./scripts/forgectl.sh` prints its usage and exits 0, `make lint` exit 0. shellcheck was not installed in that environment, so `make lint` ran only its `bash -n` step there |
| The repository's history holds no secret | gitleaks 8.21.2 with `--redact` over every commit reachable from every ref, pull-request refs included (13 commits at the time), with and without merge diffs, and over the commit messages: no findings. The 8 patterns of `scripts/check-no-secrets.sh` over every added line (4,787), every one of the 86 distinct blobs and every commit message: 0 hits. Both scanners detected planted fake keys in a scratch repository, so a clean result is not a broken scanner. The independent pass repeated all of it on its own clone, added 17 broader patterns (SSH keys, JWTs, vendor token prefixes, account identifiers, URLs with credentials), and rescanned after the next commit landed (14 commits, 90 blobs): 0 again. History holds 46 distinct paths, the same 46 tracked then, none of them a key, state or valued env file. GitHub's own secret scanning and push protection were switched on the same day. Not covered: objects that exist only on the hosting side and are unreachable from any ref |

### Bugs found and fixed by the 2026-11-28 runs

| What was wrong | How it showed | Fix |
|---|---|---|
| Every file in the repository was committed as mode 100644, so none of the scripts was executable on a Linux clone | `./scripts/check-no-secrets.sh`, `make lint` and the documented `scripts/mirror-from-github.sh` call all failed with `Permission denied` (exit 126) on a native Linux checkout. It surfaced when a new test that passed 28 of 28 from a Windows-mounted checkout, where every file looks executable, failed 21 of 28 from a native one | The nine runnable scripts in `scripts/` and `cloud-init/bootstrap.sh` are committed as 100755 (`scripts/lib.sh` stays 100644: it is only sourced). New scripts and tests are committed as 100755, and both tests stop at once with a clear message if the script under test is not executable |
| `mirror-from-github.sh` passed the GitHub and forge tokens to `curl` as `-H` arguments, where a process listing can show them, while its own header said credentials never appear on a command line | Found in review. Recorded afterwards: 202 `curl` calls carrying a token in a 29-scenario run of the old version | The header goes to `curl` on stdin (`curl -K -`) at all three call sites, and the header comment now says what is true. `verify-heads.sh` was written the same way. git already took its header from the environment |

### Defects left open on 2026-11-28, since fixed

Found by the same reviews and still open on that day. Both rows below have since been fixed, so this section lists no open defect. Open work is in [TODO.md](TODO.md).

| Defect | Effect |
|---|---|
| `verify-heads.sh`: `--status-file=PATH` written as one word | Fixed in the source tree on 2026-12-03 (see [Checked, 2026-12-03](#checked-2026-12-03-one-word-options-and-a-dash-leading-status-path)). It was rejected as an unknown argument and an existing status file was not replaced |
| `verify-heads.sh`: a status path that starts with a dash | Fixed in the source tree on 2026-12-03 (same section). `mktemp` and `mv` read the path as an option, so the file could not be written |

### Checked, 2026-11-29

The first nightly run after the two changes of 2026-11-28 (the token header on `curl`'s standard input, and the heads check wired in after the mirror). Everything below ran inside our own nightly service, with the kit installed at main `cfa0c3a`, and was read back the same morning. All times are UTC.

| Checked | How |
|---|---|
| The nightly service, end to end | The timer fired at 09:31:27 and the service finished at 09:32:23, about 56 seconds, result success, exit status 0. Its exit line was `forge-mirror exit: mirror_rc=0 heads_rc=0`: the mirror and the heads check each returned 0 and the service reported both |
| `mirror-from-github.sh` with the token header on standard input, its first real (not dry-run) run | Run by the service as `--only-existing`. Summary: `listed=62 mirrored=43 skipped_archived=13 not_on_forge=6 refused=0 failed=0 dry_run=0`. Until now this version had only run as a dry run on a real host (2026-11-28) and against a throwaway Forgejo in the tests |
| The repository refused on 2026-11-28 mirrors cleanly after its clean-up | It was not refused. Its default branch moved forward as an ordinary fast-forward, not a forced update, and two new branches were created |
| `verify-heads.sh`, its first unattended run | Run by the same service straight after the mirror. Summary: `listed=62 match=43 diff=0 error=0 absent_on_forge=6 skipped_archived=13 at=2026-11-29T09:32:23Z`. The status file and the heads log were both written at that time and agree. Both the mirror (`mirrored=43`) and the heads check (`match=43`) counted 43, and the heads check found no difference and no error straight after the mirror |
| No token material in the service's output | A search for token prefixes, an access-token user in a URL, `Authorization` headers and URLs carrying credentials over the service's journal since 2026-11-28 (2,205 lines), the last-run log, the heads log and both status files found nothing. This checks what was written down. No mirror process was running when the check was made, so the process list of a live run was not observed |

### Checked, 2026-12-01

Three open defects of `mirror-from-github.sh` were fixed in the source tree: a later GitHub page that is empty, not JSON or a JSON object is now a listing error (exit 1, nothing cloned or pushed); an unreachable forge exits 1 with a clear line instead of curl's code (6, 7 or 52), including under `--dry-run` for an organisation owner (a `--dry-run` with `--owner-type user` makes no forge call, so it still reports what it would mirror); `--help` prints only the header comment. The copy that runs our nightly (main `cfa0c3a`) does not have these changes until it is redeployed. Nothing here was run against github.com or a real forge.

| Checked | How |
|---|---|
| Both test suites before and after the change | From a `git archive` of each tree extracted onto WSL's native filesystem, run as root against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins. Before (main `f54271f`): `tests/mirror-from-github.test.sh` 40 passed, 0 failed; `tests/verify-heads.test.sh` 89 passed, 0 failed. After: `tests/mirror-from-github.test.sh` 116 passed, 0 failed (76 new); `tests/verify-heads.test.sh` 94 passed, 0 failed (5 new). Every earlier assertion is unchanged and still passes |
| The new mirror assertions fail on the old script | The new test file run against the old `mirror-from-github.sh` (main `f54271f`): 90 passed, 26 failed. The failures are the empty-page, JSON-object-page, unreachable-forge and `--help` cases; the non-JSON and HTTP 500 page cases pass on both, as they should. Against a page 2 that answers with an error document on every page the old script never finished: the listing loop did not end, so the test run now gives the script 120 seconds and fails the assertion (exit 124) |
| shellcheck, `bash -n`, no-secrets tripwire | shellcheck 0.11.0 (container) over `scripts/*.sh`, `cloud-init/bootstrap.sh` and `tests/*.sh`: no findings. `bash -n` on every script and test: clean. `scripts/check-no-secrets.sh`: PASS |
| Not checked | The fixes were not run against github.com or a real forge, and no timeout or mid-run outage was simulated: the closed-port test covers a refused connection only |

### Checked, 2026-12-01: control characters in credentials

Both scripts now refuse a `GITHUB_TOKEN`, `FORGE_TOKEN` or `FORGE_USER` that contains a control character (line feed, carriage return, tab and the rest of `[[:cntrl:]]`) before any `curl` or `git` is started. The check is a new function in `scripts/lib.sh`, `require_single_line`; each script calls it right after its "variable is set" checks and exits 1 with a line that names the variable and never its value. In `verify-heads.sh` the exit happens after the status file is known, so the failure line (`failed reason=aborted`) replaces an earlier success line. Each script also checks that `lib.sh` has the new function and says "lib.sh is older than this script" if it does not. The copy that runs our nightly (main `16956af`) does not have the check until `lib.sh` and both scripts are redeployed together; a new script next to an old `lib.sh` stops with the message above rather than skipping the check. Nothing here was run against github.com or a real forge, and no real token was used.

| Checked | How |
|---|---|
| Both suites before and after | From a `git archive` of each tree extracted onto WSL's native filesystem, run as root against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins. Before (main `16956af`): `tests/mirror-from-github.test.sh` 116 passed, 0 failed; `tests/verify-heads.test.sh` 94 passed, 0 failed. After: 198 passed, 0 failed (82 new) and 216 passed, 0 failed (122 new). Every earlier assertion is unchanged and still passes |
| The new assertions fail on the old scripts | The new test files run against the old scripts and old `lib.sh` (main `16956af`): the mirror suite 160 passed, 38 failed; the heads suite 163 passed, 53 failed. In both, a token of the form line feed plus an unquoted `url = ...` line made the old script's `curl` fetch that URL (the listener counted 1 hit in each of the two cases that carry it); the quoted form is rejected by curl as malformed and was not fetched. A run started with `nohup` ignores SIGHUP and fails the heads suite's SIGHUP case, so the suites were run without it |
| New tests, both suites | In each suite, a token ending in a line feed, a token holding a line feed followed by a `url = "..."` line that points at a local listener, a carriage return and a tab, for each of the three variables: exit 1, the message names the variable, the token text is in neither stdout nor stderr, no `curl` or `git` was started (PATH shims record every call), and the listener counted 0 hits. In the heads suite the status file holds the failure line and an earlier success line is gone. A third case in each suite runs the new script beside a `lib.sh` cut before the new function and expects the guard's message. The earlier odd-token cases (quote, backslash, space, leading dash) are unchanged and still authenticate |
| shellcheck, `bash -n`, no-secrets tripwire | shellcheck 0.11.0 (container) over `scripts/*.sh`, `cloud-init/bootstrap.sh` and `tests/*.sh`: no findings. `bash -n` on every script and test: clean. `scripts/check-no-secrets.sh`: PASS |
| Not checked | Other control characters than line feed, carriage return and tab were not tried one by one; the test relies on the shell's `[[:cntrl:]]` class. A non-ASCII token was not tried |

### Checked, 2026-12-03: one-word options and a dash-leading status path

`verify-heads.sh` now accepts every option that takes a value in one word as well as two: `--status-file=PATH`, `--github=ORG`, `--forge-url=URL` and `--forge-owner=NAME`. The one-word form is split into two words before the early scan for `--status-file`, so `--status-file=PATH` writes the summary and, on a run that fails, replaces an earlier success line just as `--status-file PATH` does. A `--status-file` with no value, an empty value or a value that starts with `--` is refused (exit 1) with a message, and no file is written for it. A status path that starts with `-` is written as `./PATH`; absolute paths and paths with spaces are used as given. The two-word forms, the exit codes, the summary and failure lines, the mode and the atomic rename are unchanged, and `lib.sh` is not touched, so a redeploy is this one file. `mirror-from-github.sh` still takes only the two-word form (in [TODO.md](TODO.md)). The copy that runs our nightly does not have this change until it is redeployed. Nothing here was run against github.com or a real forge.

| Checked | How |
|---|---|
| Both suites after the change | From a `git archive` of the branch extracted onto WSL's native filesystem, run as root against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins: `tests/verify-heads.test.sh` 267 passed, 0 failed (51 new); `tests/mirror-from-github.test.sh` 198 passed, 0 failed (unchanged). Every earlier assertion is unchanged and still passes |
| The new assertions fail on the old script | The new test file run against the previous `verify-heads.sh` (main `8e5cd64`): 239 passed, 28 failed, all of them in the new cases |
| New tests | `--status-file=PATH` on success (summary, mode 644, no temp file) and on a bad GitHub token (the old success line replaced); `--github=`, `--forge-url=` (with a trailing slash), `--forge-owner=` and `--status-file=` together with no two-word option; a value holding `=`; `--statsu-file=x --status-file P` (exit 1, P holds the failure line, no file `x`); `--status-file ""`, `--status-file=`, a trailing bare `--status-file`, `--status-file --user` and `--status-file=--user` (exit 1, a message, no file created in the working directory); a trailing bare `--github`; `--status-file -status` from a scratch directory, on success and on a bad GitHub token (`./-status` written, no temp file left), and `--status-file=-status2`; a path with a space |
| shellcheck, `bash -n`, no-secrets tripwire | shellcheck 0.11.0 (container) over `scripts/*.sh`, `cloud-init/bootstrap.sh` and `tests/*.sh`: no findings. `bash -n` on the changed script and test: clean. `scripts/check-no-secrets.sh`: PASS |

### Checked, 2026-12-04: signals during a run

Two open defects of `verify-heads.sh` were fixed in the source tree on 2026-12-04 (main `84c64a9`). A signal sent to the script's process group during a git call now reaches git: git runs under `timeout --foreground`, which keeps it in the script's group, where plain `timeout` moved it into a group of its own and left it running after the script had gone. And a signal that arrives while the finished summary is being renamed into place no longer turns a real success into `failed reason=aborted`: from just before the status write, HUP, INT, PIPE and TERM are only recorded, the file keeps this run's success line, and the script then exits 128+N. The commit changed `scripts/verify-heads.sh` and its test and nothing else, so a redeploy is this one file. It was not recorded here at the time: every figure below was measured on 2026-12-08 from main `ef20059`, in WSL2 Ubuntu 26.04 as root (bash 5.3.9, git 2.53.0, curl 8.18.0, Docker Engine 29.1.3). Nothing here was run against github.com or a real forge.

| Checked | How |
|---|---|
| Both suites on main | From a `git archive` of the tree extracted onto WSL's native filesystem, against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins: `tests/verify-heads.test.sh` 287 passed, 0 failed (20 new) in each of five runs, three with uutils timeout 0.10.0 and two with GNU timeout 9.7 first on PATH; `tests/mirror-from-github.test.sh` 198 passed, 0 failed (unchanged). The tree before the change (main `4485b9f`) gave 267 passed, 0 failed for the heads suite. The test file only gained lines |
| The new assertions fail on the old script | The heads test has no switch for the script under test, so the previous `verify-heads.sh` (main `4485b9f`) was put into a second export of main and main's test run against it: 280 passed, 7 failed in each of four runs (three with uutils timeout, one with GNU), all seven in the new cases. Six are the group signals: after TERM, HUP and INT the stand-in for git was still running 2 s later, and the script's exit came 2.01 s, 2.01 s and 30.00 s after the signal. The 2.01 s is a floor set by the test, which times the exit only after it has watched the child for up to 2 s, so only INT shows a measured wait (the stand-in sleeps 30 s). The seventh is the rename: TERM left `summary: failed reason=aborted` in the status file in place of the success line. The other 13 new assertions (exit codes, the failure line after a signal during git, a fresh `at=`, no temp file left) pass on both scripts |
| Timings on main | From the suite's debug output, the same under both timeouts: TERM, HUP and INT sent to the group each ended the script 0.05 s after the signal, with exit 143, 129 and 130 and no stand-in for git left 2 s later. TERM sent to the script alone during a rename that takes 2 s: exit 143 after 1.97 s, with this run's success line in the file |
| What `--foreground` costs when the 120 s limit expires | Measured outside the suite, with the script's own form of the call (`GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 timeout --foreground 120 git ls-remote --refs URL`) against a local HTTP listener that sends 2,000 bytes/s for 150 s and then goes silent with the socket open. `timeout` exited 124 at 120.0 s and ended `git ls-remote` only: `git remote-http` and `git-remote-http` were still running, and ended at 213.6 s (GNU timeout) and 213.7 s (uutils), 94 s past the limit and about 64 s after the listener went silent. Against a listener that kept sending, both were still running at 330 s, 210 s past the limit, when we stopped watching and killed them. The same call without `--foreground` left no process at 120.0 s under either timeout. A listener that went silent straight after the response headers never reached the limit: git and its helper ended together at 60.1 s (exit 128), on the low-speed limit. So the fix has a price: a signal to the group reaches git, but the helper of a git call that runs into the 120 s limit outlives it for as long as the server keeps sending more than 1000 bytes/s, and then for up to about 60 s more. Open in [TODO.md](TODO.md) |
| No-secrets tripwire | `scripts/check-no-secrets.sh`: PASS |
| Not checked | A signal sent to the script alone during a git call, which still waits for that call to return; that figure in the script's header was not re-measured. PIPE in either case, and HUP or INT during the rename: the test sends TERM, HUP and INT to the group and TERM during the rename. The helper measurement used plain HTTP on loopback only, not `git-remote-https` and not a real server, and was not run through `verify-heads.sh` itself. shellcheck was not re-run for this entry, which changes no script or test. Whether the copy that runs our nightly has the change was not read |

### Checked, 2026-12-16: the mirror's safety contract, and `make test`

What `mirror-from-github.sh` promises about work that exists only on the forge is now asserted by the committed suite, and `make test` runs every suite under `tests/`. No script changed: this adds tests, a Makefile target and documentation. The assertions were written from the script's header and its ref comparison. Run in WSL2 Ubuntu 26.04 as root (bash 5.3.9, git 2.53.0, curl 8.18.0, Docker Engine 29.1.3, GNU Make 4.4.1). Nothing here was run against github.com or a real forge.

| Checked | How |
|---|---|
| `make test` | From a `git archive` of the tree extracted onto WSL's native filesystem, against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins: exit 0, with `tests/mirror-from-github.test.sh` 329 passed, 0 failed (131 new) and `tests/verify-heads.test.sh` 287 passed, 0 failed (unchanged). The mirror test file only gained lines, and all 198 earlier assertions are still in it and pass. No container or volume was left behind |
| Refusals | Each reason the suite could build, compared as the exact set of lines printed: `only-on-forge` (a branch and a tag), `forge-commit-unknown-to-github` (a commit made only on the forge on a shared branch; rewritten GitHub history seen by a fresh clone), `forge-X-not-ancestor-of-github-Y` (the same rewrite seen by a kept working mirror; a tag moved back) and `github-not-a-commit` (GitHub's tag on a blob and on a tree). Every one exits 3, pushes nothing and leaves every ref on the forge as it was. With one repository failed and another refused the exit code is 1 |
| What is not refused | A plain fast-forward, with an annotated tag on both sides. A tag that moves forward to a descendant: no commit is lost, and the forge's tag follows. The forge's own `refs/pull/*`, which are kept; GitHub's are not pushed |
| Options | `--dry-run` pushes nothing. `--only-existing` still pushes to repositories already on the forge, but creates none; with the organisation absent from the forge it pushes nothing. In both of those no-push cases the only forge API requests are GETs, and no repository or organisation is created. `--overwrite-forge`, alone and with `--only-existing`, removes a forge-only branch and lands rewritten history on a repository that is refused without it. `--include-archived` mirrors what is skipped by default. `--owner-type user` creates through `/user/repos`. Lists of 100, 101 and 250 names arrive whole, each name once. A mixed-case GitHub name reaches a lowercase forge repository through a mixed-case owner. `--lfs` with a stand-in that records its arguments: fetch, then `push --mirror`, then LFS push, and a failed fetch pushes nothing |
| The new assertions fail on a broken script | 15 altered copies of the script, one change each, run through the same suite: each failed at least one new assertion. They include a ref comparison that always passes (43 new assertions failed), no ancestor check (12), GitHub's pull-request refs not removed (1), archived repositories not skipped (2), `--overwrite-forge` ignored (8) and paging stopped after page 1 (7) |
| `make test` and `make lint` fail when they should | With a deliberately failing suite added, `make test` still ran the other two, named the failed one and exited non-zero. With `docker` hidden from PATH it exited non-zero and reported both suites as not run. `make lint` now covers `tests/*.sh`: clean, with shellcheck 0.11.0 (container) too, and non-zero with a syntax error or a shellcheck finding put into a copy of a test file. `scripts/check-no-secrets.sh`: PASS |
| Not checked | The `unreadable` refusal reason: the check before it already catches what would lead there, and the suite has no case for it. A forge whose refs cannot be listed after its API has answered. Real `git-lfs` |

### Checked, 2026-12-19: one-word options in the mirror script

`mirror-from-github.sh` now accepts every option that takes a value in one word as well as two: `--github=ORG`, `--forge-url=URL`, `--forge-owner=NAME`, `--owner-type=org|user` and `--workdir=DIR`. The one-word form is split into two words before the arguments are parsed, the way `verify-heads.sh` has done since 2026-12-03, so everything after that is unchanged. The value is everything after the first `=`, so a value may hold `=`. An empty one-word value (`--github=`) behaves exactly as an empty second word (`--github ""`): `--github`, `--forge-url` and `--owner-type` fail with the same message and exit code, and `--forge-owner` and `--workdir` fall back to their defaults. The word after a two-word value option is still taken as its value even when it looks like `--name=value`. The flag options (`--user`, `--include-archived`, `--lfs`, `--dry-run`, `--only-existing`, `--overwrite-forge`) take no value: `--dry-run=1` and the like are still rejected as unknown arguments, and so is an unknown `--foo=bar`. The two-word forms, the exit codes and the log lines are unchanged, and `lib.sh` is not touched, so a redeploy is this one file. The copy that runs our nightly does not have this change until it is redeployed. Run in WSL2 Ubuntu 26.04 as root (bash 5.3.9, git 2.53.0, curl 8.18.0, Docker Engine 29.1.3, GNU Make 4.4.1). Nothing here was run against github.com or a real forge.

| Checked | How |
|---|---|
| `make test` | From an export of the branch extracted onto WSL's native filesystem, against a throwaway Forgejo 15.0.12 container (SQLite) from the pinned image, a stubbed GitHub API and local file origins: exit 0, with `tests/mirror-from-github.test.sh` 446 passed, 0 failed (117 new; the tree before the change gave 329 passed, 0 failed) and `tests/verify-heads.test.sh` 287 passed, 0 failed (unchanged). The mirror test file only gained lines. No mirror test container was left behind |
| New tests | Each pair runs the two-word form and then the one-word form from the same clean state (the forge repository deleted, the work directory removed) and compares the exit code, the normalised output and the branches and tags on the forge: all five options in one word; each option alone in one word, with `--forge-url` given a trailing slash; `--owner-type=user` with a user as forge owner; a `--workdir` value holding `=`; each option with an empty one-word value. Also: the messages for `--github=` and `--owner-type=`; `--forge-owner --owner-type=user` takes `--owner-type=user` as the owner; each of the six flags with `=1`, and `--foo=bar`, exits 1 as an unknown argument and starts no `curl` or `git`. Forgejo's `remote:` hints are left out of the output comparison, because it does not print them on every push |
| The new assertions fail without the change | The new test file run against the script with only the argument split removed: 410 passed, 36 failed, all of them in the new cases |
| shellcheck, no-secrets tripwire | shellcheck 0.11.0 (container) over `scripts/*.sh` and `tests/*.sh`: no findings. `scripts/check-no-secrets.sh`: PASS |

### Not checked

| **Not** checked | |
|---|---|
| Azure, in any form | `azure/` passes `fmt` and `validate`, but no `plan` and no `apply` has ever been run against it, and its first boot still relies on the cloud-config that Lightsail proved is not executed everywhere. Treat the Azure path as unverified, not merely untested. We do not run anything on Azure, so we do not test or maintain this path; it stays in the kit for anyone who wants to finish it |
| The `GLACIER_IR` lifecycle transition | The rule for `weekly/` at 30 days is present and correct in the bucket's configuration. The objects were hours old, so the transition cannot have happened and only the configuration is verified |
| Certificate renewal | Issuance was verified against Let's Encrypt. The renewal at about 60 days was not waited for |
| `Persistent=true` catch-up after downtime | The timer was observed firing on its own schedule, not catching up after a missed window |
| The Azure Blob code path of `backup.sh` | S3 and rclone's local backend are both exercised; Azure Blob is not. The "remote reports no checksum" branch was exercised only with `VERIFY_FULL=1` and `docker` stubbed |
| Jenkins with Caddy (`Caddyfile.jenkins`), Multibranch and Forgejo webhooks, external agents, and the "needs 4 GB" sizing under load | Controller plus one trivial build only. The `acme_ca` pin added to `Caddyfile.jenkins` was adapted but never served |
| `mirror-from-github.sh` with `--lfs`, and with an organisation of more than one page of repositories (more than 100) | Needs a GitHub token. The github.com runs above listed 61 and 62 repositories, which is one page. Up to three pages (250 names) have been exercised, only against a stubbed GitHub API |
| The process list during a real mirror run with the 2026-11-28 `mirror-from-github.sh`, and anything that reads the two status files | The 2026-11-29 service run was checked afterwards (see [Checked, 2026-11-29](#checked-2026-11-29)), but nobody looked at the process table while it ran. The only process table sampled so far is the dry run of 2026-11-28 (3 `curl` command lines of about 50 calls, none holding a token). Nothing reads the mirror's or the heads check's status file, so a failed or mismatched run raises no alert; someone has to look |
| Real `git-lfs` | `--lfs` has only been exercised with a stand-in that records `git lfs fetch --all` and `git lfs push --all`. `git-lfs` itself has never run in any test of this kit |
| The tests in the kit's own CI | `.forgejo/workflows/ci.yml` does not run or lint anything under `tests/`. `make test` and `make lint` do, and have been run by hand only |
| The original 28 safety-option assertions of 2026-11-25 | The harness that ran them, and their text, are not in this repository. `tests/mirror-from-github.test.sh` has its own assertions for every property that row names, written from the script; whether they match the original 28 one for one cannot be checked |
| Docker Desktop's engine, macOS, and running as a non-root user in the `docker` group | Every run above used WSL's engine as root, and both the QEMU guest and the Lightsail instance ran everything as root, so the `chown` fallback in `register-runner.sh` was never taken |
| Upgrades between pinned image versions, and restores of a database larger than a few MB | Not attempted |
| Anything under sustained real multi-user load | Not checked. The load test above used scripted users and synthetic repositories on one instance at a time |
| Hosts and runners beyond what was named | No `medium_3_0`, `large_3_0` or other forge host was tested, and no compute-optimized plan above `c_large_1_0`. No CI job ran on any compute-optimized plan. A separate runner machine was not built. The per-developer and monthly figures for them are calculations |
| A build of our own on the kit | Not run. The only real build was a public open-source TypeScript monorepo. How much memory and CPU a production monorepo build needs is unmeasured, so the 4 GB floor for heavier builds is still an assumption |
| Beyond the load test's limits | Nothing past 152 minutes on any instance, nothing after stopping and starting an instance (whether the unthrottled first hour comes back is unknown), and no CPU-weight or priority setting for the build container as a way to protect the forge's pages |
| The forge as a real user would see it | No Caddy and no TLS in the load test, page timings from a remote browser only for a few small windows (idle, and one build), not for whole jobs, no transfer billing for checkouts through the public URL, no backup run under load, and no repository made of many small unpacked pushes |

## License

[MIT](LICENSE). Free to use, modify and redistribute, including commercially, with the
copyright notice kept. No warranty — read the verification table above before you trust any
of it with something that matters.
