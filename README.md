# PIA WireGuard Setup and Monitoring for Firewalla

This repository contains two scripts for automating the setup, token/server-list maintenance, and health monitoring of **Private Internet Access (PIA) WireGuard VPN** profiles on Firewalla (`pi@Firewalla`): `pia-firewalla.sh` and `pia-wg-health.sh`.

## Scripts Overview

### `pia-firewalla.sh` — Register or Reuse PIA WireGuard Profiles

Wraps `pia-wg.sh -r -c` to register (or reuse) a PIA WireGuard configuration and atomically write Firewalla VPN client files (`<ID>.json` and `<ID>.settings`, `0600` permissions) into `/home/pi/.firewalla/run/wg_profile`.

#### Features

- **Interactive bootstrap & region selector**: Prompts to install `pia-wg` on a TTY when missing (`.tar.gz` archive with optional `PIA_WG_SHA256` verification or `git` clone); presents a multi-column numeric region menu on a TTY when `--region` and `--from-conf` are omitted (ANSI colors on `stderr` when `NO_COLOR` is unset); supports `--list-regions` and `--region <id|country>` (exact match first, then substring).
- **Direct server-list refresh**: Checks `SERVER_LIST` age (`SERVER_LIST_MAX_AGE_DAYS`, default `7` days) and refreshes directly from PIA's v6 JSON endpoint (not via `pia-wg.sh`), validating WireGuard region count with `jq` before same-filesystem atomic replacement (`mktemp "$SERVER_LIST.XXXXXX"`).
- **Profile ID derivation, ownership & rename preservation**: Sanitizes IDs to `<=11` chars (`[A-Za-z0-9_]`) with a 4-character SHA-256 collision suffix or reuses an existing ID matching `displayName` (newest `.settings` on duplicates). Refuses overwrites of differently named profiles unless `--id` is passed. Preserves app renames across re-runs, updating `displayName` only when `--name` is explicit or the existing name starts with `"PIA "`.
- **Rejected-token retry & rollback safety**: Backs up `pia.conf` before registration and restores it on failures or signals (`SIGINT`/`SIGTERM`/`SIGHUP`) until registration succeeds. On a `"bad token"` failure, retries once using `PIA_PASSWORD` from `pia-wg.conf` or an interactive TTY prompt (without saving it), using `TOKEN_MOVED` so unrelated runs cannot race and restore a rejected token.
- **DNS & endpoint handling**: Validates required WireGuard keys and `host:port` syntax (`1–65535`); optionally appends missing DNS resolvers as `/32` (or `/128`) CIDRs in `allowedIPs` (`INCLUDE_DNS_CIDR=1`).
- **Locking & hygiene**: Uses `set -euo pipefail`, `umask 077`, clears inherited `CONFIG`, serializes registration with `flock` (`/dev/shm/pia-firewalla.lock`), keeps `pia-wg.conf` untouched unless `MANAGE_PIA_WG_CONF=1` (restoring on `EXIT`, including symlinks), cleans temp files/dirs on `EXIT`, and redacts tokens, `bearer`/`Basic` auth headers, and `PrivateKey` lines in failure output.

#### Usage

```bash
chmod 0755 /home/pi/pia-firewalla.sh
/home/pi/pia-firewalla.sh --list-regions
/home/pi/pia-firewalla.sh --region <id|country> [--id <ID>] [--name <NAME>]
/home/pi/pia-firewalla.sh --from-conf --id <ID> [--name <NAME>]
```

After writing a new profile manually, toggle the VPN client off and on in the Firewalla app to load it.

---

### `pia-wg-health.sh` — Monitor, Regenerate, and Live-Apply WireGuard Profiles

Monitors active `vpn_*` WireGuard interfaces (handshake age and ping) and optionally regenerates and hot-reloads unhealthy profiles without dropping routes or clearing interface `fwmark`/listen settings.

#### Features

- **Health checks**: Evaluates `MAX_AGE_SEC` (default `300`) and ping reachability (`1.1.1.1`, count `1`, timeout `2s`) per `vpn_*` interface.
- **WAN-gated, scoped auto-regeneration**: Defaults to `ALLOW_AUTO_REGEN=1` and `AUTO_REGEN_PROFILES=""` (all active `vpn_*` interfaces); set `AUTO_REGEN_PROFILES` to restrict eligibility. Checks WAN reachability before regenerating so ISP outages do not trigger pointless re-registrations.
- **Dynamic target resolution**: Resolves region/name from `<profile>.settings` `displayName` + `--list-regions` (fails closed on `0` or `>1` matches).
- **Safe live apply**: Runs `REGEN_SCRIPT` under `timeout 180` (`--region <region> --id <profile> --name <name>`), applies `<profile>.json` via `wg addconf` (preserving `fwmark`/listen port), prunes stale peers, and swaps IP addresses add-before-delete.
- **Lock & state isolation**: Uses `/dev/shm/pia-wg-health.self.lock` (fd `8`) to avoid colliding with cron's outer `flock`, exports `HOME="${HOME:-/home/pi}"` for `env -i`, and stores `0600` state/cooldown files in `/dev/shm/pia-wg-state`.
- **Token handling**: Delegates rejected-token retry/fallback to `pia-firewalla.sh` rather than preemptively deleting `$PIA_DIR/token`.

#### Usage

```bash
chmod 0755 /home/pi/scripts/pia-wg-health.sh
mkdir -p /dev/shm/pia-wg-state && chmod 0700 /dev/shm/pia-wg-state
bash -n /home/pi/pia-firewalla.sh
bash -n /home/pi/scripts/pia-wg-health.sh

# Dry check (no auto-regen)
env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/home/pi \
  ALLOW_AUTO_REGEN=0 /home/pi/scripts/pia-wg-health.sh

# Scoped auto-regen check
env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/home/pi \
  ALLOW_AUTO_REGEN=1 AUTO_REGEN_PROFILES="Switzerland CHStreaming USEastStrea USWestStrea" \
  /home/pi/scripts/pia-wg-health.sh
```

---

## Environment Overrides

| Variable | Script | Default | Purpose |
| :--- | :--- | :--- | :--- |
| `WG_PROFILE_DIR` | Both | `/home/pi/.firewalla/run/wg_profile` | Firewalla `.json`/`.settings` directory |
| `CONF_PATH` | `pia-firewalla.sh` | `/home/pi/.config/pia-wg/pia.conf` | WireGuard config path |
| `PIA_WG_DIR` | `pia-firewalla.sh` | `/home/pi/pia-wg` | Directory containing `pia-wg.sh` |
| `PIA_WG_REPO_URL` | `pia-firewalla.sh` | `""` | Default `.tar.gz` or `.git` URL for interactive install |
| `PIA_WG_SHA256` | `pia-firewalla.sh` | `""` | Expected SHA-256 hex digest for tarball installs |
| `REF_SETTINGS` | `pia-firewalla.sh` | `$WG_PROFILE_DIR/07F6_07F64.settings` | Template for new `.settings` files |
| `KEEPALIVE` | `pia-firewalla.sh` | `25` | `PersistentKeepalive` seconds |
| `INCLUDE_DNS_CIDR` | `pia-firewalla.sh` | `1` | Append missing DNS resolvers as CIDRs |
| `PIA_CONFIG_FILE` | `pia-firewalla.sh` | `$(dirname "$CONF_PATH")/pia-wg.conf` | Base `pia-wg.conf` path |
| `SERVER_LIST` | `pia-firewalla.sh` | `$(dirname "$CONF_PATH")/data_new.json` | PIA regions JSON |
| `SERVER_LIST_MAX_AGE_DAYS` | `pia-firewalla.sh` | `7` | Refresh threshold in days (`0` disables) |
| `PIA_TOKEN_FILE` | `pia-firewalla.sh` | `/home/pi/.config/pia-wg/token` | Cached PIA token path |
| `MANAGE_PIA_WG_CONF` | `pia-firewalla.sh` | `0` | Rewrite `LOC=` in `$PIA_WG_DIR/pia-wg.conf` when `1` |
| `MENU_COLS` | `pia-firewalla.sh` | auto | Interactive region menu columns (up to 5) |
| `NO_COLOR` | `pia-firewalla.sh` | unset | Disable ANSI color output |
| `LOCK_FILE` | Both | `/dev/shm/pia-firewalla.lock` / `/dev/shm/pia-wg-health.self.lock` | `flock` path |
| `STATE_DIR` | `pia-wg-health.sh` | `/dev/shm/pia-wg-state` | Failure/cooldown state directory |
| `REGEN_SCRIPT` | `pia-wg-health.sh` | `/home/pi/pia-firewalla.sh` | Generator invoked on regen |
| `ALLOW_AUTO_REGEN` | `pia-wg-health.sh` | `1` | Enable auto-regeneration |
| `AUTO_REGEN_PROFILES` | `pia-wg-health.sh` | `""` | Space-separated allowlist (empty = all) |
| `MAX_AGE_SEC` | `pia-wg-health.sh` | `300` | Max handshake age in seconds |
| `MAX_FAILS_BEFORE_REGEN` | `pia-wg-health.sh` | `3` | Consecutive failures before regen |
| `REGEN_COOLDOWN_SEC` | `pia-wg-health.sh` | `3600` | Minimum seconds between regens |
| `PING_TARGET` / `PING_COUNT` / `PING_TIMEOUT_SEC` | `pia-wg-health.sh` | `1.1.1.1` / `1` / `2` | Ping probe parameters |

---

## Cron Setup (Firewalla)

Add to `~/.firewalla/config/user_crontab` and merge via Firewalla's `update_crontab.sh` (Firewalla uses `crontab` + `flock`, not `systemd`):

```cron
*/5 * * * * /usr/bin/flock -n /dev/shm/pia-wg-health.lock env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ALLOW_AUTO_REGEN=1 /home/pi/scripts/pia-wg-health.sh 2>&1 | /usr/bin/logger -t pia-wg-health -p local0.info
```

For unattended token re-login on `"bad token"` rejections, set `PIA_PASSWORD` in `pia-wg.conf` (`chmod 600`); otherwise interactive runs prompt without saving.

---

## Troubleshooting

### Cron & Log Checks

- **Journald (when available):**
  ```bash
  journalctl -t pia-wg-health -n 100 --no-pager
  ```
- **Syslog / Firewalla fallback (when `journalctl` is absent):**
  ```bash
  grep -i 'pia-wg-health' /var/log/syslog /var/log/messages 2>/dev/null | tail -n 100
  ```
- **State & lock inspection:**
  ```bash
  ls -la /dev/shm/pia-wg-state /dev/shm/pia-wg*.lock
  head -n 5 /dev/shm/pia-wg-state/*.state /dev/shm/pia-wg-state/*.last_regen 2>/dev/null
  ```

### WireGuard Verification

Run `wg show` subcommands separately (combining them fails on this `wg` build):

```bash
sudo -n wg show vpn_CHStreaming latest-handshakes
sudo -n wg show vpn_CHStreaming endpoints
sudo -n wg show vpn_CHStreaming transfer
```

- **RDAP egress check (from Firewalla shell):**
  ```bash
  curl -sS "[https://rdap.db.ripe.net/ip/147.90.236.29](https://rdap.db.ripe.net/ip/147.90.236.29)" | jq '{handle, name, country}'
  ```

---

## License

This project is licensed under the MIT License.

## Contributions

Pull requests and improvements are welcome.

## Related Resources

- [Private Internet Access WireGuard Setup](https://www.privateinternetaccess.com/)
- [Firewalla](https://firewalla.com/)
- [PIA WireGuard shell scripts (`pia-wg`)](https://github.com/triffid/pia-wg)

## Download Instructions

1. Open the repository on GitHub and select `README.md`.
2. Click **Raw**, then save the file.

Or clone locally:

```bash
git clone [https://github.com/JasonMeudt/Firewalla-pia-wireguard.git](https://github.com/JasonMeudt/Firewalla-pia-wireguard.git)
cd Firewalla-pia-wireguard
```
