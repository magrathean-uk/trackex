# Configuration

The hub reads one TOML file. `trackex-hub setup`, the Debian package, the Mac app and the Docker kit all write it for you, so most people never edit it. This page lists every key and its default, as of version 1.2.0.

## Where the file is

| Install | Config file |
| --- | --- |
| pipx on Linux | `~/.local/share/trackex-hub/config.toml` |
| pipx on macOS, Mac app | `~/Library/Application Support/Trackex Hub/config.toml` |
| Debian package | `/etc/trackex-hub/config.toml` |
| Docker | `/var/lib/trackex-hub/config.toml` inside the container, in the `trackex-hub_trackex-hub` volume |

Any command can read another file with `--config <path>` ([cli.md](cli.md)). The hub reads the file when it starts: after an edit, restart it (pipx: `trackex-hub setup`; Mac app: **Stop Hub**, then **Start Hub**; Debian: `sudo systemctl restart trackex-hub`; Docker: `docker compose restart hub`).

An unknown key is an error, and so is a value the hub refuses. The hub stops and says why.

## A typical file

This is what `trackex-hub setup` writes for a computer whose LAN address is `192.168.1.20`:

```toml
bind = "192.168.1.20:8443"
lan = true
advertise_host = "192.168.1.20"
database = "/home/you/.local/share/trackex-hub/trackex.sqlite"
backup_before_upgrade = true
```

## Keys

### bind

| | |
| --- | --- |
| Type | address and port, for example `"192.168.1.20:8443"` or `"[fd00::20]:8443"` |
| Default | none: required |

The address and port the hub listens on. Allowed: loopback, private addresses (10/8, 172.16/12, 192.168/16), 100.64/10 (Tailscale) and IPv6 unique local addresses. Any other address is refused: `refusing bind address ...: only loopback or private addresses are allowed`. All interfaces (`0.0.0.0` or `::`) are allowed only with `lan = true`.

### lan

| | |
| --- | --- |
| Type | `true` or `false` |
| Default | `false` |

LAN mode. It lets `bind` be all interfaces, and it makes the hub close, before the TLS handshake, every connection that comes from outside the private ranges: loopback, 10/8, 172.16/12, 192.168/16, 100.64/10, IPv6 unique local and link-local. `setup`, `init`, the Mac app, the Debian package and the Docker kit all write `lan = true`, which is why a new hub accepts phones on your LAN without further settings.

With `lan = true` and an all-interfaces `bind`, only the source address protects the hub, and the hub prints a warning at start. Never put a proxy in front of it ([away-from-home.md](away-from-home.md#never-put-a-proxy-in-front-of-the-hub)), and in Docker publish the port only on a private address ([install-docker.md](install-docker.md)).

### advertise_host

| | |
| --- | --- |
| Type | host name or IP address, with no scheme, port or path |
| Default | the address in `bind` |

What phones are told to connect to: the invitation says `https://<advertise_host>:<port>`. Required when `bind` is all interfaces. A trailing dot on a host name is dropped. An IPv6 address is written without brackets here (`fd00::20`). It must be reachable on the listener: an all-interfaces `0.0.0.0` listener serves IPv4 only, a `[::]` listener IPv6 only, and a specific `bind` address must equal it.

The hub's certificate names this host the first time the certificate is made. Changing `advertise_host` later keeps the same certificate (phones pin it, so a new one would mean pairing again) and the hub prints a note that the certificate does not name the new host. That note is expected, and pairing still works ([away-from-home.md](away-from-home.md)).

### database

| | |
| --- | --- |
| Type | file path |
| Default | `/var/lib/trackex-hub/trackex.sqlite` |

The SQLite database, created and updated by `serve` and `migrate`. Give an absolute path: a relative one would name another file in every folder a command is started from, so the hub refuses it. The certificate and key are kept in the same folder as `trackex-hub-cert.pem` and `trackex-hub-key.pem`. Snapshots taken before an upgrade go in `pre-upgrade/` beside it. The folder must be private to the user that runs the hub; the hub checks this and refuses a folder others can open.

### backup_before_upgrade

| | |
| --- | --- |
| Type | `true` or `false` |
| Default | `false` (the files `setup` and `init` write set it to `true`) |

On an ordinary hub, set this to `true` to save a copy in `pre-upgrade/` beside the database before `serve` or `migrate` changes its schema. If the setting is missing, no automatic copy is made. The hub keeps the newest three. It logs `schema version N will be migrated to M; snapshot at <path>`.

For a hub with `[recovery]`, take a witnessed snapshot and follow [Managed schema upgrades](maintenance.md#managed-schema-upgrades). This setting does not take that snapshot.

### recovery

Optional and experimental. A `[recovery]` table turns on managed recovery, an offline procedure that lets a restored or rolled-back copy prove it is the right history. Most home installs do not use it. It has three keys, all required, all absolute paths that are different and not inside each other:

```toml
[recovery]
authority = "/srv/trackex/authority"
journal = "/srv/trackex/journal"
deltas = "/srv/trackex/deltas"
```

| Key | Holds |
| --- | --- |
| `authority` | the current independent checkpoint and its lock |
| `journal` | the working journal and the active database |
| `deltas` | accepted input deltas, copied write-once |

What each root is for, what to back up, and the commands that go with it are in [maintenance.md](maintenance.md#managed-recovery). With `[recovery]` set, only `serve`, `invite`, `migrate`, `status`, `devices`, `revoke`, `export`, `new-identity` and the `recovery` commands run.

## What is not configurable

- The hub always serves HTTPS with its own self-signed certificate. There is no plain HTTP mode and no setting for your own certificate.
- Pairing codes last 15 minutes with `--qr` and an hour without, set per invitation with `--minutes` ([cli.md](cli.md#invite)).
- A paired device's key is valid for 30 days from its last use and for at most 180 days from pairing. The app renews it while you use it.

## Environment variables

The hub program itself reads none. These are read by the packaging only.

| Variable | Used by | Default | Meaning |
| --- | --- | --- | --- |
| `TRACKEX_HUB_ADVERTISE_HOST` | Debian install | this machine's LAN address | Passed to `init --advertise-host` ([install-debian.md](install-debian.md)) |
| `TRACKEX_HUB_PORT` | Debian install | `8443` | Passed to `init --port` |
| `TRACKEX_PUBLISH_ADDRESS` | Docker kit | required | The only host address the port is published on |
| `TRACKEX_ADVERTISE_HOST` | Docker kit | the publish address | The name or address phones use; written to the config on first start |
| `TRACKEX_PORT` | Docker kit | `8443` | The port, inside and outside the container; written to the config on first start |

## If it does not work

A hub that stops at start with `invalid config`, `refusing bind address` or `advertise_host is required` is reporting a rule above. Fix the line it names and start again. More in [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start).
