# asl-misc-scripts

Lightweight, copy-pasteable scripts for AllStarLink admins and operators. Setup, provisioning, and maintenance tasks that run anywhere with `curl | interpreter`—no clone required. Shell, Ruby, Perl, and more.

## License

All scripts and other code in this repository are free software distributed under the **GNU General Public License version 2 or later** (GPL-2.0-or-later). You may copy, redistribute, and modify them under the terms of the GPL. The full license text is in [LICENSE](LICENSE).

Copyright © 2026 Jory A. Pratt, W5GLE

## Scripts

Run directly from GitHub with curl. Copy the line for the script you need.

| Script | Root | ASL3 | Experimental | Notes |
|--------|------|------|--------------|-------|
| `asl-debian-setup.sh` | yes | — | no | Debian 12/13 repo + optional install |
| `setup-asl3-gps.rb` | yes | yes | no | Interactive APRS setup (native gpsd for mobile) |
| `check-asl3-gps.rb` | yes | yes | no | Read-only APRS/GPS diagnostic |
| `setup-asl3-tlb.rb` | yes | yes | **yes** | TheLinkBox / chan_tlb |
| `setup_ssh_key.pl` | no | — | no | Run as your user, not root |
| `setup_gitconfig.pl` | no | — | no | Run as your user |
| `configure_ssh.pl` | no | — | no | Run as your user |
| `create_gpg_key.pl` | no | — | no | Run as your user |
| `setup_certbot.pl` | yes | — | no | Let's Encrypt |
| `cleanup_old_logs.rb` | yes† | — | no | †sudo for protected logs |
| `fasterAsteriskSounds.sh` | yes | yes | no | Speed up stock prompts into custom sounds dir |
| `write_node_callsigns.sh` | yes | yes | no | Speak callsigns instead of node numbers |
| `monitor-asl3-keyed.rb` | yes | yes | no | Disconnect links keyed longer than 3 minutes; blacklist repeat offenders |

**Do not** run the Perl user tools (`setup_gitconfig`, `configure_ssh`, `create_gpg_key`, `setup_ssh_key`) as bare `root` — use your normal account, or `sudo -u $USER` so files land in your home directory.

### asl-debian-setup.sh

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/asl-debian-setup.sh | sudo sh
```

Configures the AllStarLink repository on Debian 12/13 (amd64 or arm64), then optionally installs ASL3, ASL3 plus `asl-web-ui` (Trixie only), or an appliance package (VM, PC, Raspberry Pi, or Arduino UNO Q on Trixie). With no controlling terminal the repo is still added and the script prints the matching `apt install` command.

### setup-asl3-gps.rb

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup-asl3-gps.rb | sudo ruby
```

Interactive setup for **APRS-IS position beacons** on an ASL3 node via Asterisk `app_gps`. Run from a TTY as root (`sudo ruby` or the curl one-liner above). The script walks through prompts, shows a full configuration summary (with PHG values decoded), and asks for confirmation before writing anything.

#### Station modes

| Mode | GPS hardware | gpsd installed? | Position source |
|------|--------------|-----------------|-----------------|
| **Fixed** | No | No | Fixed `lat` / `lon` / `elev` in `gps.conf` |
| **Mobile** | USB dongle | Yes (if not already) | Live GPS via native `gpsd_host` / `gpsd_port`; fallback lat/lon when unlocked |

Both modes support **radioless** nodes (hubs, links, GPS-only trackers): skip RF frequency and tone, set `freq = 0.0` / `tone = 0.0`, and use a plain map comment. Mobile + radioless still installs gpsd so APRS tracks the dongle without pretending the node has RF.

#### What the script configures

**Always (fixed and mobile):**

- `/etc/asterisk/gps.conf` — callsign/SSID, APRS-IS passcode (computed; masked as `*****` on screen), server region, beacon interval, map icon, PHG power/height/gain/dir, comment, lat/lon/elev
- `/etc/asterisk/modules.conf` — enables `app_gps.so` if still set to `noload`
- Restarts Asterisk

**Mobile only:**

- Requires `asl3-asterisk` 3.11.0 or newer (`app_gps` native `gpsd_host` support)
- Installs `gpsd` and `gpsd-clients` if missing
- `/etc/default/gpsd` — USB device (default `/dev/ttyACM0`)
- `gps.conf` uses native `gpsd_host = 127.0.0.1` / `gpsd_port = 2947` (no `comport` / NMEA PTY bridge)
- Asterisk systemd drop-in so the node starts after `gpsd.service`
- Shared GPS on `127.0.0.1:2947` for saytime, SkywarnPlus-NG, `cgps`, and similar clients
- Removes any legacy `gpsd-nmea-bridge` / `/dev/rptgps` pieces if present

**Not changed:** `rpt.conf` (APRSStt is separate; not required for standard beacons).

#### Prompts and clarity

- **Decimal precision** — tells you how many places to use: lat/lon (4), elevation in meters MSL (1, not HAAT), MHz (3), tone Hz (1)
- **PHG fields** — shows the full 0–9 digit tables; enter a digit or a real-world value (watts, feet HAAT, dBi, degrees); reports what APRS maps will actually display
- **Elevation vs HAAT** — `elev` is meters above sea level; antenna height above terrain is the separate PHG `height` digit
- **Re-run safety** — backs up existing `gps.conf` to `gps.conf.bak`; abort at the final confirmation leaves the system unchanged

#### Defaults by mode

| Setting | Fixed | Mobile |
|---------|-------|--------|
| SSID | `-1` | `-10` |
| Beacon interval | 1800 s | 180 s |
| Map icon | `-` (house) | `>` (car) |
| PHG power/height/gain | 3 / 5 / 3 | 2 / 1 / 1 |

#### After setup

```text
asterisk -rx 'gps show status'
```

Mobile: `cgps -s`. Map: `https://aprs.fi/#!call=YOURCALL-SSID`

### check-asl3-gps.rb

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/check-asl3-gps.rb | sudo ruby
```

Read-only diagnostic for APRS/GPS on an ASL3 node: `gps.conf`, `app_gps` module state, `gps show status`, and GPS source checks for native gpsd, remote gpsd, or legacy serial `comport`. Warns if legacy `/dev/rptgps` bridge pieces remain. Requires **root** (`sudo ruby`) to query the Asterisk CLI. Exits non-zero if critical issues are found. Safe to run anytime; does not change configuration.

### setup-asl3-tlb.rb

> **Experimental and untested.** New script; not yet validated on production ASL3 nodes. Review generated config and test on a non-critical system first.

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup-asl3-tlb.rb | sudo ruby
```

Interactive setup for **TheLinkBox (chan_tlb)** on an ASL3 node. TLB bridges AllStar to EchoLink, IRLP, conferences, and other RTP peers. ASL3 includes `chan_tlb` but ships with it disabled in `modules.conf`.

**What the script does:**

- Enables `load => chan_tlb.so` in `/etc/asterisk/modules.conf`
- Writes `/etc/asterisk/tlb.conf` (`[tlb0]` + remote `[nodes]` peers)
- Backs up prior config under `/var/asl-backups/tlb-setup/`
- Opens UDP ports in **firewalld** default zone when active (on ASL3 this is usually `allstarlink`; permanent rules, idempotent re-runs)
- Optionally installs a periodic disconnect/reconnect cron (stability workaround reported on [community.allstarlink.org](https://community.allstarlink.org/t/tlb-conf-configuration/23504))
- Restarts Asterisk

**Non-interactive example:**

```sh
ASL_NODE=63001 ASL_CALL=W5GLE-R \
TLB_PEERS='1001=REF9550,44.190.8.10,44966,ULAW' \
TLB_KEEPALIVE=1 TLB_KEEPALIVE_PRIV=1001 \
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup-asl3-tlb.rb | sudo ruby
```

**Remote TLB server:** allow this node in `tlb.acl` and set `RTP_Port` to match. Do **not** change `rxchannel` to `tlb/tlb0` on a normal SimpleUSB node unless you intend a TLB-dedicated setup ([tlb.conf manual](https://allstarlink.github.io/config/tlb_conf/)).

**Connect test:**

```text
asterisk -rx 'rpt connect YOURNODE 1001'
```

### setup_ssh_key.pl

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup_ssh_key.pl | perl
```

Generates an SSH key (Ed25519 or RSA) and optionally copies it to a remote system.

### setup_gitconfig.pl

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup_gitconfig.pl | perl
```

Interactive Git configuration (user name, email, editor, colors, etc.).

### setup_certbot.pl

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/setup_certbot.pl | sudo perl
```

Install and configure certbot on Debian (Let's Encrypt, auto-renewal, certificates).

### create_gpg_key.pl

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/create_gpg_key.pl | perl
```

Create a secure GPG key (RSA or Ed25519) with optional expiration.

### configure_ssh.pl

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/configure_ssh.pl | perl
```

Configure SSH client (host entries, keep-alive, jump hosts, agent forwarding).

### cleanup_old_logs.rb

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/cleanup_old_logs.rb | sudo ruby
```

Deletes **regular files** under `/var/log` whose modification time is older than three days (default). Directories, symlinks, and other non-file entries are left alone; `/var/log/journal` is excluded by default. Use `--dry-run` to preview, `--days N` to change retention, and `--exclude PATH` for additional skip paths. Exits non-zero if permission errors occur. Run with `sudo` when you need permission to remove protected logs. Intended for periodic maintenance (for example from cron), not for interactive confirmation.

Preview first:

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/cleanup_old_logs.rb | sudo ruby - --dry-run
```

(Ruby needs `-` so the script is read from the pipe and `--dry-run` goes to ARGV. `ruby -- --dry-run` fails looking for a file named `--dry-run`.)

### fasterAsteriskSounds.sh

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/fasterAsteriskSounds.sh | sudo bash -s
```

Speeds up stock Asterisk English prompts (default **1.1×** tempo) and writes overrides under `/usr/local/share/asterisk/sounds` so package upgrades of `/usr/share/asterisk/sounds/en` are never overwritten. ASL3 plays these first when `sounds_search_custom_dir = yes` (default).

**Requires:** `sox`, root (or write access to `DEST_DIR`).

**Options:**

| Flag / env | Purpose |
|------------|---------|
| `--dry-run` | Count files without writing |
| `--tempo N` | Tempo multiplier (default `1.1`) |
| `--no-silence` | Skip leading/trailing silence trim |
| `SOURCE_DIR` / `DEST_DIR` | Override input/output trees |

Preview:

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/fasterAsteriskSounds.sh | sudo bash -s -- --dry-run
```

### write_node_callsigns.sh

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/write_node_callsigns.sh | sudo bash -s
```

Builds per-node `.gsm` prompts so app_rpt telemetry speaks **callsigns** instead of node numbers (original by N5LSN; parallel/resume updates for ASL3). Reads `astdb.txt` from `/var/lib/asterisk` or `/var/log/asterisk` and writes under `/usr/share/asterisk/sounds/en/rpt/nodenames`.

**Requires:** `sox`, ASL3 sound letter/digit files, root for the default destination.

**Common usage:**

```sh
# First full build (no prompt)
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/write_node_callsigns.sh | sudo bash -s -- -a -f

# Only new/changed nodes
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/write_node_callsigns.sh | sudo bash -s -- -f

# Rebuild one node
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/write_node_callsigns.sh | sudo bash -s -- -n 40000 -r
```

Useful flags: `-j N` (parallel sox jobs), `-i` (append “node” + number after callsign), `-r` (force regenerate), `-v` (verbose), `-d PATH` / `-s PATH` (custom dest / astdb dir).

### monitor-asl3-keyed.rb

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/monitor-asl3-keyed.rb | sudo ruby
```

Watches local ASL3 nodes and disconnects an adjacent linked node that stays keyed for more than **3 minutes** (default). Uses `rpt show variables` / `RPT_ALINKS` to see which neighbor is keyed (`…K`), then drops that link with `rpt cmd <node> ilink 1 <remote>` (`ilink 11` for a permanent link). Local RF key-ups are logged only; the node timeout timer still handles a stuck local mic.

Each timeout disconnect is recorded. If the same remote is dropped **more than three times in 24 hours**, it is blacklisted on that host and disconnected whenever it reconnects. The listing stays until the remote reports they have control of their node and a local operator clears it. Use `--list` to review the history and `--unblacklist NODE` after that report.

Requires **root** and a running Asterisk/app_rpt. Continuous mode polls every **4 minutes**. Use `--once` from cron on the same cadence, `--dry-run` to preview, `--timeout` to change the limit, `--interval` to change the poll time, `--node` to watch selected local nodes, and `--exclude` to protect a remote node.

Preview first:

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/monitor-asl3-keyed.rb -o monitor-asl3-keyed.rb
sudo ruby monitor-asl3-keyed.rb --dry-run --once
```

Install as a service:

```sh
sudo ruby monitor-asl3-keyed.rb --install
```

Or run it from root cron every 4 minutes. Put the script on disk first, then add one crontab line. `--once` keeps keyed timers and the blacklist in `/var/lib/monitor-asl3-keyed/state.json` between runs. Use cron or the systemd service, not both.

```sh
curl -sSL https://raw.githubusercontent.com/hardenedpenguin/asl-misc-scripts/refs/heads/main/monitor-asl3-keyed.rb -o /tmp/monitor-asl3-keyed.rb
sudo install -m 755 /tmp/monitor-asl3-keyed.rb /usr/local/sbin/monitor-asl3-keyed.rb
sudo ruby /usr/local/sbin/monitor-asl3-keyed.rb --dry-run --once
sudo crontab -e
```

Single-node host, such as crazytrain with local node `546050`:

```cron
*/4 * * * * /usr/bin/ruby /usr/local/sbin/monitor-asl3-keyed.rb --once --node 546050 >> /var/log/monitor-asl3-keyed.log 2>&1
```

Hub host, such as crazyman with local nodes `546051`, `546055`, and `546056`. Repeat `--node` for each local node, or omit `--node` to watch every node `rpt localnodes` reports:

```cron
*/4 * * * * /usr/bin/ruby /usr/local/sbin/monitor-asl3-keyed.rb --once --node 546051 --node 546055 --node 546056 >> /var/log/monitor-asl3-keyed.log 2>&1
```

Review or clear a blacklist:

```sh
sudo ruby monitor-asl3-keyed.rb --list
sudo ruby monitor-asl3-keyed.rb --unblacklist 546055
```
