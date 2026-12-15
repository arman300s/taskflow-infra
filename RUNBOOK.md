# TaskFlow – runbook: releases, failures, recovery

What protects the service, what to do when something breaks, and how to rehearse it.
Commands run from the repository root on the laptop that has `~/.oci/config`, the vault
password and the SSH keys (see README), unless they say "GitHub".

## 1. Layers of protection

| # | What breaks | What happens automatically | What you do |
|---|---|---|---|
| 1 | API process crashes or is killed | systemd `Restart=always` starts it again in 3 s | nothing |
| 2 | API process hangs (runs, but does not answer) | `taskflow-healthcheck.timer` checks `/health` every minute, restarts after 3 failed tries; also resets a unit that hit its start limit | nothing |
| 3 | A bad release (crashes, or reports a wrong version) | `scripts/release.sh` waits for `/health` with the new version; if it does not come, the previous release is switched back and the pipeline turns red | fix the code, push again |
| 4 | A release works but is wrong (a bug found later) | – | **rollback**: GitHub → Actions → *Deploy API* → *Run workflow* → `rollback`, or `make rollback` |
| 5 | The physical host of a VM fails / maintenance | Oracle restarts the VM on a healthy host (`recovery_action = RESTORE_INSTANCE`); systemd starts every service at boot | nothing |
| 6 | A VM is broken or deleted | – | `make recover` |
| 7 | Data is lost or damaged | daily off-site backup (02:00 db, 02:10 app) to the OCI bucket | `make restore` (or `FORCE=1`) |
| 8 | Nobody notices an outage | GitHub *Uptime* workflow checks `/`, `/api/health`, `/status/` every 15 minutes from outside, opens an issue labelled `outage` (GitHub e-mails it) and closes it when the site is up again | read the issue, follow this runbook |

## 2. Releases

```
push to main (app/taskflow_api.py changed)
  -> CI: API tests, shellcheck, ansible syntax, tofu validate, docker build
  -> "Deploy API" waits: Actions -> the run -> Review deployments -> Approve   <- the rollout button
  -> scripts/release.sh deploy as automation_bot over SSH:
       /opt/taskflow/releases/v<VERSION>-<commit>/   new release
       current  -> new release   (atomic symlink switch, previous -> the old one)
       systemctl restart taskflow, wait up to 30 s for /health = new version
       failed? -> current -> old release, restart, pipeline red
  -> check through Nginx from the internet, list of releases in the run summary
```

- The last 5 releases stay on the server; the live and the previous one are never removed.
- A release is always one commit: `make deploy` refuses uncommitted changes of the API.
- `make releases` (or the run summary) shows them: `*` live, `-` previous.
- Rollback without a name goes to `previous`; running it twice is an undo.
- Before `make config` / `make up` run `git pull`: Ansible installs the commit that is checked out
  and would otherwise put an older release live again.

### Rollback

| Where | How |
|---|---|
| GitHub | Actions → *Deploy API* → *Run workflow* → action `rollback` (release empty = previous, or e.g. `v1.1.0-68c71ed`) → approve |
| Laptop | `make rollback` or `make rollback RELEASE=v1.1.0-68c71ed` |
| On the server (no laptop, no GitHub) | `ssh automation_bot@<tf-app>` then `ln -sfn /opt/taskflow/releases/<name> /opt/taskflow/current && sudo systemctl restart taskflow` |

## 3. Scenarios

### The site is down (outage issue, or `/api/health` does not answer)
1. `ssh tf-web` – does the VM answer at all? If not → *VM is gone or does not boot*.
2. `systemctl status nginx taskflow` and `journalctl -u taskflow -n 50`.
3. Since the last release? → rollback (section 2).
4. `sudo systemctl restart taskflow nginx`.

### A VM does not boot / is gone / is broken beyond repair
```bash
make recover
```
- OpenTofu creates only the missing VM(s), with the same private IPs (inventory and Nginx stay
  valid), and writes the new public IP into `ansible/inventory/hosts.yml`.
- Ansible sets the new VM up from plain Ubuntu (smoke tests are skipped here).
- `restore.yml` brings back the data **only where it is missing** (empty database / no tasks.json),
  so the servers that survived keep their newer data.
- Smoke tests at the end.
- **Commit and push `ansible/inventory/hosts.yml`** – the deploy pipeline and the uptime check
  read the address from it (nothing to change in GitHub settings).
- A VM that only hangs: OCI console → Instances → the VM → *Reboot* (or *Force reboot*) first;
  `make recover` if it does not come back.

`make recover` is safe on a healthy system: nothing to create, Ansible changes nothing, restore skips.

### Data is wrong (bad import, deleted tasks)
```bash
make restore FORCE=1                                                   # newest backup
cd ansible && ansible-playbook restore.yml -e force=true -e backup_name=2026-12-15_0200   # a dated one
```
Backups in the bucket: `db/taskflow_<date>.sql.gz`, `app/tasks_<date>.json.gz` and `*/latest.*`.
The bucket keeps every version of an object, so even an overwritten `latest` can be recovered
in the OCI console (bucket → object → *View object versions*).

### Everything is gone (all servers, the network)
`make up` (servers from nothing), then `make restore`. `make down` / `make rebuild` never delete
the backup bucket (`tofu destroy -exclude`, and `prevent_destroy` stops a plain `tofu destroy`).
To really delete everything at the end of the course: empty the bucket in the OCI console, remove
the `prevent_destroy` block in `tofu/backup.tf`, then `cd tofu && tofu destroy`.

## 4. Drills – rehearse before the defence

Run each, measure the time to recovery, keep the output in `final/logs/`.

| Drill | Command | Expected |
|---|---|---|
| Crash | `ssh tf-web 'sudo pkill -9 -f taskflow_api.py'`, then `curl http://<web>/api/health` in a loop | answers again within ~5 s |
| Hang | `ssh tf-web 'sudo pkill -STOP -f taskflow_api.py'` | restarted by the timer within ~2 min (`journalctl -u taskflow-healthcheck`) |
| Bad release | set `VERSION` but break the code (e.g. a syntax error), commit, push, approve | pipeline red, "automatic rollback", old release still live |
| Rollback | after a good release: Actions → Deploy API → rollback | previous release live in seconds |
| Lost data | `ssh tf-web 'sudo rm /var/lib/taskflow/tasks.json'`, then `make restore` | tasks back from the last backup |
| Lost VM | terminate tf-db in the OCI console, then `make recover` | new tf-db, data restored, smoke tests green |
| Outage alert | `ssh tf-web 'sudo systemctl stop nginx'`, Actions → Uptime → Run workflow | red run + `outage` issue; start nginx, run again → issue closed |

## 5. One-time setup in GitHub

1. **Settings → Environments → New environment** `production`
   - *Required reviewers*: yourself (this is the approval button)
   - *Deployment branches*: `main` only (optional, recommended)
2. **Settings → Secrets and variables → Actions → New repository secret**
   `DEPLOY_SSH_KEY` = the whole private key `~/.ssh/taskflow_automation_ed25519`
   (`cat ~/.ssh/taskflow_automation_ed25519 | pbcopy` on the Mac).
   The key belongs to `automation_bot`: SSH key only, sudo only for `systemctl restart taskflow`
   and nginx reload – the pipeline cannot do anything else on the servers.
3. The server address is **not** a setting: the workflows read it from the committed
   `ansible/inventory/hosts.yml`, which OpenTofu regenerates after every rebuild.

Scheduled workflows of a public repository are paused by GitHub after 60 days without commits –
re-enable *Uptime* in the Actions tab if that happens.
