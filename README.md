# homelab-automation

Reusable scripts for setting up and hardening homelab servers.

## Contents

| Path | Purpose |
|---|---|
| `scripts/bootstrap.sh` | Sets up, hardens and checks an Ubuntu Server install as a Docker host |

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

## Secrets

Never commit passwords, private keys, tokens or `.env` files. Commit a `.env.example` with placeholder values instead.
