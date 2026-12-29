# Command reference

Every `trackex-hub` command and flag, as of version 1.2.0. Run `trackex-hub --help` for the same list from the program itself, and `trackex-hub --version` for the version (`trackex-hub 1.2.0`).

## How commands find the config

```text
trackex-hub [--config <path>] <command>
```

`--config <path>` goes before the command. Without it the hub reads the default config for the platform:

| Platform | Default config |
| --- | --- |
| macOS | `~/Library/Application Support/Trackex Hub/config.toml` |
| Linux, after `trackex-hub setup` | `~/.local/share/trackex-hub/config.toml` (below `$XDG_DATA_HOME` if you set it) |
| Linux, Debian package | `/etc/trackex-hub/config.toml` |

`setup` and `setup --uninstall` never take `--config`: they always use the per-user config. Every key in the file is explained in [configuration.md](configuration.md).

Which prefix to type depends on how you installed the hub:

| Install | Prefix for every command below |
| --- | --- |
| pipx | none: `trackex-hub status` |
| Mac app | `"/Applications/Trackex Hub.app/Contents/MacOS/trackex-hub" status` |
| Debian | `sudo trackex-hub status` |
| Docker | `docker compose exec hub trackex-hub status` |

## Commands at a glance

| Command | What it does |
| --- | --- |
| [`setup`](#setup) | Write a config, install and start the service, print a pairing QR code (pipx installs) |
| [`setup --uninstall`](#setup---uninstall) | Stop and remove the service |
| [`init`](#init) | Write a config only (the Debian package and the Docker kit use it) |
| [`serve`](#serve) | Run the HTTPS server in the foreground |
| [`invite`](#invite) | Make a single-use pairing invitation, or cancel the unused ones |
| [`status`](#status) | Print the hub's state as one line of JSON |
| [`devices`](#devices) | List paired phones and watches |
| [`revoke`](#revoke) | Stop one device from uploading or reading |
| [`migrate`](#migrate) | Apply pending database changes |
| [`backup`](#backup) | Write a consistent copy of the database |
| [`export`](#export) | Write a range of days as GPX |
| [`new-identity`](#new-identity) | Make a new certificate and key when one of them is lost |
| [`remove-data`](#remove-data) | Delete the config, database and certificate directory |
| [`recovery`](#recovery) | Offline recovery of a managed history |
| `--version`, `--help` | Print the version, print the usage text |

An unknown command or flag prints the usage text and exits with status 2. A command that fails exits with status 1. Errors go to standard error.

## setup

```sh
trackex-hub setup [--port <n>] [--advertise-host <host>]
```

Sets the hub up for your user in one step: writes a config if there is none, installs the service (a LaunchAgent on macOS, a systemd user service on Linux), starts it, waits until it answers (up to 90 seconds) and prints a pairing QR code. It is safe to run again. It refuses to run as root, because the service accepts connections from the network. See [install-pipx.md](install-pipx.md#step-4-set-it-up) for the full walk-through.

| Flag | Default | Meaning |
| --- | --- | --- |
| `--port <n>` | `8443` | The port, 1 to 65535. Used only when the config is first written; once a config exists the flag is ignored with a note. To change the port later, edit it in `bind` and run `trackex-hub setup` |
| `--advertise-host <host>` | this computer's private address | The host name or address phones connect to. No scheme, port or path. Ignored like `--port` once a config exists |

Example, on a computer with the LAN address `192.168.1.20`:

```sh
trackex-hub setup --advertise-host 192.168.1.20 --port 9443
```

Expected output (the QR code is drawn before the last lines):

```text
installed and started the hub service
the hub is ready at https://192.168.1.20:9443
...QR code...
{"hub_url":"https://192.168.1.20:9443","tls_pin":"<64 hex digits>","code":"<single-use code>","expires_at":"2026-01-01T12:15:00Z"}
trackex-hub: certificate fingerprint 9F 2C 41 D0 <28 more pairs>
Next: scan the code with Trackex on the phone. Another code: trackex-hub invite --qr. State: trackex-hub status. Remove: trackex-hub setup --uninstall (keeps the data).
```

The service progress message goes to standard error. On a second run it reads `the hub service is already installed`. If your session cannot reach systemd's user manager, `setup` prints one `sudo` command to run instead and asks you to run `setup` again afterwards.

## setup --uninstall

```sh
trackex-hub setup --uninstall [--delete-data]
```

Stops and removes the service. Your data stays unless you add `--delete-data`, which also deletes the data folder (history, certificate, config). Take a backup first ([maintenance.md](maintenance.md#back-up)). It refuses while any hub still uses the data, and it names the reason when it refuses.

```text
stopped and removed the hub service (/home/you/.config/systemd/user/trackex-hub.service)
kept the data in /home/you/.local/share/trackex-hub (setup --uninstall --delete-data removes it)
```

## init

```sh
trackex-hub [--config <path>] init [--port <n>] [--advertise-host <host>] [--database <path>]
```

Writes a config for a hub on your LAN and nothing else. The Debian package runs it for you, and so does the Docker kit on its first start. It never replaces an existing config: it stops with `<path> already exists; init never replaces a config`.

| Flag | Default | Meaning |
| --- | --- | --- |
| `--port <n>` | `8443` | The port |
| `--advertise-host <host>` | this machine's private address; fails if none is found | The host name or address phones connect to |
| `--database <path>` | `/var/lib/trackex-hub/trackex.sqlite` on Linux, `trackex.sqlite` in the macOS data folder on a Mac | Where the database lives |

If the advertised address belongs to this machine and is private, the hub listens on that address only. For a host name, or an address this machine does not hold, it listens on all interfaces and accepts only private source addresses (`lan = true`). In that case `init` prints a warning that you must never put a proxy in front of the hub.

```text
wrote /etc/trackex-hub/config.toml
hub address for phones: https://192.168.1.20:8443
next: trackex-hub --config '/etc/trackex-hub/config.toml' serve, then in another terminal trackex-hub --config '/etc/trackex-hub/config.toml' invite --qr
```

## serve

```sh
trackex-hub serve
```

Runs the HTTPS server in the foreground until you press Ctrl+C or the process gets SIGTERM. Services run this for you. An ordinary hub migrates on startup, taking a snapshot before migration if [`backup_before_upgrade`](configuration.md#backup_before_upgrade) is enabled. Managed hubs require [offline migration](maintenance.md#managed-schema-upgrades). The server creates its certificate on first start and logs one line when it listens:

```text
trackex-hub: listening on https://192.168.1.20:8443 (tls_pin <64 hex digits>), LAN mode: private source addresses only
```

`GET /readyz` on the same port answers whether the database is ready. If the address in `bind` does not exist yet (a VPN address that comes up late), `serve` retries every 2 seconds instead of failing. A second hub on the same database stops with `... is in use by another trackex-hub process`. If a phone is paired and the certificate or its key is missing, `serve` stops and names the file instead of making a new pair, which no paired phone would trust: put it back from your backup, or see [`new-identity`](#new-identity).

When standard error is a plain file, as in the service on a Mac, each line starts with the UTC time. Above 10 MB the file starts afresh, and one previous file (`<name>.1`) is kept.

## invite

```sh
trackex-hub invite [--qr] [--minutes <n>]
trackex-hub invite --cancel
```

Prints one single-use pairing invitation as a line of JSON. See [pairing.md](pairing.md).

| Flag | Default | Meaning |
| --- | --- | --- |
| `--qr` | off | Also draw the invitation as a QR code for the phone's camera. Refuses, and writes nothing, if the terminal is too narrow |
| `--minutes <n>` | 60, or 15 with `--qr` | How long the invitation lasts, 1 to 1440 |
| `--cancel` | off | Print no invitation; end every one that has not been used, and say how many there were. Takes no other flag |

```sh
trackex-hub invite --minutes 30
```

```text
{"hub_url":"https://192.168.1.20:8443","tls_pin":"<64 hex digits>","code":"<single-use code>","expires_at":"2026-01-01T12:30:00Z"}
```

The invitation and any QR code go to standard output. If the output cannot be written, the command fails without repeating the code in the error. Run `trackex-hub invite --cancel` to cancel all unused invitations before making a new one.

The code is stored only as a hash on the hub. `invite` reads the database, so it works while the hub runs. On standard error it prints the certificate's whole fingerprint, grouped as the phone shows it, and a note when no ready hub answers on the configured port: the phone cannot pair until it does.

## status

```sh
trackex-hub status
```

Prints the hub's state as one line of JSON. It takes no lock and changes nothing, so it is safe beside a running hub.

```text
{"version":"1.2.0","config":"/home/you/.local/share/trackex-hub/config.toml","database":"/home/you/.local/share/trackex-hub/trackex.sqlite","hub_url":"https://192.168.1.20:8443","lan":true,"running":true,"state":"running","schema_version":23,"schema_latest":23,"tls_pin":"<64 hex digits>","certificate_names_host":true,"devices_active":1,"last_backup":"2026-01-01T03:15:00Z"}
```

| Field | Meaning |
| --- | --- |
| `version` | The hub version |
| `config`, `database` | The files in use |
| `hub_url` | The address phones are told to use |
| `lan` | Whether LAN mode is on |
| `running` | Whether this hub answers `GET /readyz` on the configured port, with its own certificate and within a few seconds, and the database is at `schema_latest`. A hub that is still migrating, or another program on the port, is not `running` |
| `state` | `running`; `migrating` (the port is held and the schema is behind: wait, and do not stop the hub); `not_ready` (the hub answers but serves no history, for example while a managed history is held); `no_answer` (the port is open but stays silent: a hub that is starting, or another program); `port_taken` (what answers there does not have this hub's certificate); `stopped` (nothing answers) |
| `schema_version`, `schema_latest` | The database's version and the newest this hub knows. `null` for `schema_version` before the first start |
| `tls_pin` | The certificate fingerprint phones pin. `null` before the first start |
| `certificate_names_host` | Whether the certificate names the advertised host |
| `devices_active` | Paired devices that are not revoked. The count includes pairings that have expired; `trackex-hub devices` shows which |
| `last_backup` | When `trackex-hub backup` last wrote a snapshot of this database, in UTC. `null` when it never did, and on a managed hub, whose snapshots are made by `recovery snapshot` |

`"state":"migrating"` clears once `schema_version` reaches `schema_latest`; read status again before treating an upgrade as done. `"state":"stopped"` means nothing answers on the port: start the hub ([troubleshooting.md](../guides/troubleshooting.md#the-phone-cannot-reach-the-hub)).

On a managed hub (a `[recovery]` section in the config) `status` does not open the database, so `schema_version` and `devices_active` are `null`. `running` is still the hub's own answer, so the container healthcheck, which reads it, reports a hub that holds its history as unhealthy.

## devices

```sh
trackex-hub devices
```

Lists every paired device, oldest first, as tab-separated columns:

```text
device_id	name	paired	expires	status
3f2b8c1e-5d4a-4e7b-9a60-1c2d3e4f5a6b	Example iPhone	2026-01-01T09:00:00Z	2026-01-31T09:00:00Z	active
```

`expires` moves forward each time the phone uses the hub (30 days after last use, never past 180 days after pairing). A phone that keeps syncing renews itself. A device whose key has run out shows `expired` and must pair again. A revoked device shows `revoked <time>`.

On a managed hub (a `[recovery]` section in the config), `trackex-hub devices` only reads: beside a serving hub it takes no lock, and with the hub stopped it takes the database lock.

## revoke

```sh
trackex-hub revoke <device-id>
```

Stops one device from uploading or reading. The device id comes from `devices`.

```text
revoked 3f2b8c1e-5d4a-4e7b-9a60-1c2d3e4f5a6b
```

Revoking a device that is already revoked says `<id> was already revoked at <time>`. An id that does not exist fails with `unknown device`.

On a managed hub, `trackex-hub revoke <device-id>` first proves the database against the configured recovery authority and checks the independent credential record, and revokes nothing if either fails. While the hub is serving, it waits up to 10 seconds for the hub's witness lock, so the revocation lands between two requests and the next request rechecks its bearer. If the credential record cannot be raised after the revocation, the command exits non-zero: the device is revoked, and the hub raises the record when it next admits a request (until then a volume rollback could revive the device). Managed recovery is experimental.

## migrate

```sh
trackex-hub migrate
```

Applies pending database changes. Normally you never run it: `serve` does it at start. It needs the configured address free, so it refuses while a hub runs, and it takes a snapshot first when `backup_before_upgrade` is on.

```text
applied 2 migration(s); schema version 22
```

A managed-recovery hub ([`[recovery]`](configuration.md#recovery)) proves its history first and records the upgrade as one witnessed revision ([maintenance.md](maintenance.md#managed-schema-upgrades)).

## backup

```sh
trackex-hub backup --out <dir> [--keep <n>]
```

Writes a consistent snapshot of the database into `<dir>` (created, private to you, if it does not exist) and prints its path. The hub can keep running. It never overwrites a snapshot, and it leaves no partial file if it fails. Backups into one folder run one at a time, each including its `--keep` clearing. The time `status` shows is kept beside the database in `last-backup`, written through `last-backup.new`. If your database has either name, the snapshot is still made, and a warning says that `status` will not show it.

With `--keep <n>` it then deletes the oldest snapshots in `<dir>` until `<n>` are left. It touches only files with the name a snapshot has, and never the one it has just written. It deletes nothing, and says so, when the hub's own database is in `<dir>` under such a name. The newest copy made before a schema change is among the `<n>` and goes last. Use it for a scheduled backup, because every snapshot is a full copy.

```sh
trackex-hub backup --out ~/Backups/trackex --keep 14
```

```text
/home/you/Backups/trackex/trackex-20260101T030000Z.sqlite
```

The file name carries the UTC time. Keep the certificate and key beside your snapshots ([maintenance.md](maintenance.md#back-up)). A hub with `[recovery]` set refuses `backup`; use `recovery snapshot`. A backup that is killed can leave a hidden partial file in the folder; the next backup into it removes the file.

## export

```sh
trackex-hub export --from <date> --to <date> [--out <file.gpx>]
```

Writes the local days from one date to the other, both included, as one GPX 1.1 file: a track for each day and a segment for each stretch the phone draws, with the same breaks. Use the first and last day of a month, a year or your whole history. Dates are `YYYY-MM-DD`. With `--out` it makes a new file that only you can read and prints its path; it never replaces a file. The file gets its name only once it is complete. A failed export leaves nothing. One that is killed can leave a hidden `.trackex-export-<random>.partial` file in the folder, which does not stop the next export and which you can delete. Without `--out` the GPX goes to standard output. The hub can keep running, and nothing is changed. A range without history fails with `no history from <date> to <date>`.

```sh
trackex-hub export --from 2026-01-01 --to 2026-12-31 --out ~/trackex-2026.gpx
```

The file holds your exact routes, so keep it as private as the database. Points in your zones never reached the hub and deleted points are gone from it, so neither is in the file. In Docker, use standard output: `docker compose exec -T hub trackex-hub export --from 2026-01-01 --to 2026-12-31 > trackex-2026.gpx`. A managed hub proves its history first and exports nothing it cannot prove.

## new-identity

```sh
trackex-hub new-identity --yes
```

Makes a new certificate and key when one of the two files is gone for good. Phones trust the certificate they paired with, so every phone has to pair again; if you have a backup of both files, put them back instead. It refuses while a hub runs and while both files exist. What is left of the old pair is kept beside the new one as `trackex-hub-key.pem.old-1` or `trackex-hub-cert.pem.old-1`. In Docker, where the hub is stopped, run `docker compose run --rm hub new-identity --yes`.

```text
made a new certificate /home/you/.local/share/trackex-hub/trackex-hub-cert.pem (fingerprint 9F 2C 41 D0 <28 more pairs>); start the hub and pair every phone again
```

## remove-data

```sh
trackex-hub remove-data --yes
```

Deletes the directory that holds the config and the database, including snapshots in `pre-upgrade/` and what an interrupted `init` left behind. The Mac app runs it for **Delete Hub and Data**. It cannot be undone. Without `--yes` it does nothing. It refuses, and deletes nothing, while a hub uses the database, if the directory holds anything that is not the hub's own, if the config names a database outside the directory, if the folder is a symbolic link, if it is your home folder or a parent of it, or if the config names recovery-managed history.

## recovery

```sh
trackex-hub --config <path> recovery <command>
```

Offline commands for a hub with a `[recovery]` section. Managed recovery is experimental. Stop the hub first: they refuse a running hub. They are explained, with the order to run them in, in [maintenance.md](maintenance.md#managed-recovery); `trackex-hub recovery help` prints the list.

| Command | Purpose |
| --- | --- |
| `enrol --fresh` | Enrol a new, empty managed database |
| `enrol --existing <baseline>` | Enrol an existing history, proved by a separate backup |
| `snapshot <directory> <name>` | Write a witnessed snapshot |
| `stage <package> <directory> <name>` | Build a private stage from the anchored history |
| `activate <staged.sqlite>` | Publish the verified stage |
| `prune-deltas <package>` | Remove the accepted input files, coordinates of deleted points included, that only packages older than this one need |
| `resume-activation` | Finish an interrupted activation |
| `settle` | Finish an interrupted revision that can be proved |
| `abort-prepare` | Abort an interrupted revision whose database still holds its predecessor |
| `reenrol-v1` | Re-enrol a history proved under the retired version 1 digest |
| `status` | Print the settled generation and revision, and warn about replay records or input files missing from `deltas` |

Managed recovery is experimental. On a managed hub only `serve`, `invite`, `migrate`, `status`, `devices`, `revoke`, `export`, `new-identity` and `recovery` run; `status`, `devices` and `export` only read, and `revoke` works as described [above](#revoke). Other commands, such as `backup`, refuse with `recovery-managed history is available only through verified serving operations`.

## If it does not work

See [troubleshooting.md](../guides/troubleshooting.md). For a command that says `cannot read config`, run `trackex-hub setup` if the hub was never set up, check the path, or pass `--config <path>` before the command.
