# homelab-automation

Reusable scripts for setting up and hardening homelab servers.

## Contents

| Path | Purpose |
|---|---|
| `scripts/bootstrap.sh` | Sets up, hardens and checks an Ubuntu Server install as a Docker host |
| `scripts/setup-runner.sh` | Lets GitHub Actions deploy an app to a server, using a restricted runner |
| `scripts/setup-backup.sh` | Schedules a nightly, tested backup of an app's PostgreSQL database |
| `scripts/pull-backups.ps1` | Copies those backups to a Windows PC |

## bootstrap.sh

The script checks each step below, shows what is `[OK]` or `[MISSING]`, and asks before fixing anything:

- Installs updates and enables automatic security updates.
- Limits SSH to one user with key login. Password and root logins are disabled.
- Enables the firewall and allows inbound SSH only from the subnet you choose.
- Removes the user from the `lxd` group, which can amount to root access.
- Makes sure AppArmor is on, ignores network redirects and caps log size.
- Keeps the clock in sync, including after a VM has been paused.
- Frees the memory reserved for kernel crash dumps. Remove the `crash_memory` step if you need those.
- Installs Docker Engine and Docker Compose from Docker's apt repository.

You can run it again at any time. Only missing steps are applied, followed by a second check.

It also shows a `[WARN]` for things it won't change for you: a pending reboot, a wrong clock, a disk over 80% full, and ports open on all addresses. Warnings don't affect the exit code.

### Requirements

- Ubuntu Server with OpenSSH installed.
- An existing non-root user with `sudo` access.
- An SSH key pair on the machine you connect from. To create one, run `ssh-keygen -t ed25519`.

### Options

| Option | Required | Description |
|---|---|---|
| `--user` | Yes | Existing user who will be allowed to log in over SSH |
| `--ssh-key` | Yes | Path on the server to that user's **public** key file |
| `--ssh-from` | Yes | IPv4 subnet allowed to connect over SSH, such as `192.168.1.0/24` |
| `--check` | No | Report only. Exits with code 1 if anything is missing |
| `--yes` | No | Fix missing steps without asking, for use in automation |

### Usage

Replace the values in `<angle brackets>` with your own.

1. Copy the script and your public key to the server:

   ```
   scp scripts/bootstrap.sh <public-key-file> <user>@<server>:
   ```

2. Connect to the server and run the script:

   ```bash
   sudo bash bootstrap.sh --user <user> --ssh-key <public-key-file> --ssh-from <subnet>
   ```

3. Keep that session open and test key login from a second terminal:

   ```
   ssh -i <private-key-file> <user>@<server>
   ```

Make sure `--ssh-from` includes the machine you connect from. If it doesn't, the firewall will block new SSH connections and you will need console access to fix it.

### Docker and the firewall

Ports published by Docker bypass `ufw`. Bind them to a specific address in Compose, such as `<server-ip>:8080:8080`, or don't publish them.

## setup-runner.sh

Run this once per app, on a server that `bootstrap.sh` has set up:

```bash
sudo bash scripts/setup-runner.sh --repo <owner>/<app> --env-file <path-to-.env>
```

It asks for a runner token, which lasts one hour. Get one from the app repo's **Settings > Actions > Runners > New self-hosted runner**.

| Option | Required | Description |
|---|---|---|
| `--repo` | Yes | GitHub repo of the app. It must be public, because the server clones it without a login |
| `--env-file` | First time | The app's `.env` file, copied to `/opt/<app>` |
| `--deploy-script` | No | Path to the deploy script in the app's repo. Defaults to `scripts/deploy.sh` |

Each app gets its own runner and user. That user can't log in or use Docker, and its only `sudo` right is `deploy-<app>`, so one app's pipeline can't deploy another.

The app's repo needs:

- A deploy script that takes a commit hash. It runs as root, so it must check its input.
- A workflow job with `runs-on: [self-hosted, deploy]` that runs `sudo /usr/local/sbin/deploy-<app> "$GITHUB_SHA"`.
- Protection against untrusted pull requests, because a workflow can ask for any runner.

Run the script again after changing the app's deploy script, because the server uses its own installed copy.

## Backups

Run this once per app, on the server:

```bash
sudo bash scripts/setup-backup.sh --app <app> --db-user <user> --db-name <name> --reader <user>
```

Every night at 03:00, a systemd timer dumps the database, restores the dump into a throwaway container to prove it works, and saves it in `/var/backups/postgres/<app>`. Backups older than 14 days are deleted. Change these with `--time` and `--keep-days`.

Then copy them somewhere else. On a Windows PC with SSH key access as the `--reader` user:

```powershell
.\scripts\pull-backups.ps1 -Server <server> -App <app> -Install
```

This copies new backups to `Backups\<app>` in your home folder every night at 04:30, and checks each file against its hash. Use `-At` to change the time, which is the PC's local time. If the PC is asleep, it runs when it wakes. It fails if the newest backup is over 48 hours old. Results go to `pull.log` in the same folder.

| Task | Command |
|---|---|
| Back up now | `sudo systemctl start backup-postgres-<app>` |
| See the last result | `journalctl -u backup-postgres-<app> -n 20` |
| See the next run | `systemctl list-timers` |

### Restore

This **replaces the data in the live database** with the backup. From `/opt/<app>` on the server, stop whatever uses the database, then:

```bash
sudo docker compose exec -T db pg_restore -U <user> -d <name> \
  --clean --if-exists --single-transaction < <file.dump>
```

If anything goes wrong, `--single-transaction` leaves the database as it was.

## Secrets

Never commit passwords, private keys, tokens or `.env` files. Commit a `.env.example` with placeholder values instead.
