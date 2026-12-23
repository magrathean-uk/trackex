# Install the hub on Debian or Ubuntu

The package installs the hub as a systemd service under its own system user. It suits an always-on machine on your home network: a small server, a NAS that runs Debian, or a Raspberry Pi 4 or 5 with a 64-bit system.

You need Debian 12 or later, or Ubuntu 22.04 or later, with systemd, on amd64 (`x86_64`) or arm64 (`aarch64`). `dpkg --print-architecture` tells you which.

## Install

1. The newest package is 1.0.2 ([newer versions are on PyPI only](README.md#choose-an-install)). Download `trackex-hub_<version>_<arch>.deb`, `SHA256SUMS` and `SHA256SUMS.asc`. Check who made the release first: verify the signature `SHA256SUMS.asc` as in [Verifying a release](../releases/verification.md#verifying-a-release). Then check the package: `sha256sum -c SHA256SUMS --ignore-missing` must print `OK`.
2. Install it:

   ```sh
   sudo apt install ./trackex-hub_<version>_<arch>.deb
   ```

3. The install finds this machine's LAN address, writes the config, starts the hub and prints the next step. Pair your phone ([pairing.md](pairing.md)):

   ```sh
   sudo trackex-hub invite --qr
   ```

To choose the name or address phones use, or the port, set them for the first install:

```sh
sudo TRACKEX_HUB_ADVERTISE_HOST=hub.home.arpa TRACKEX_HUB_PORT=8443 apt install ./trackex-hub_<version>_<arch>.deb
```

A name must resolve to this machine on your network (a DHCP reservation plus a local DNS entry on your router is the usual way). An address is simplest; give the machine a fixed one with a DHCP reservation so it does not change under your paired phones.

If the install cannot find a LAN address (no network yet), it still succeeds, leaves the service stopped and prints the two commands to finish:

```sh
sudo trackex-hub init --advertise-host <this machine's LAN address or name>
sudo systemctl start trackex-hub
```

## What the package installs

| Path | What |
| --- | --- |
| `/usr/lib/trackex-hub/trackex-hub` | the hub (one static binary) |
| `/usr/bin/trackex-hub` | the command you run; as root it runs every command except `init` as the `trackex-hub` user, so files keep the right owner |
| `/etc/trackex-hub/config.toml` | the config (written on the first install, kept on upgrade and remove) |
| `/var/lib/trackex-hub/` | database, certificate and key, readable only by `trackex-hub` |
| `trackex-hub.service` | the systemd unit: restarts on failure, hardened, no access to home directories |
| `/usr/share/doc/trackex-hub/` | copyright, `NOTICE` and the third-party licences |

## Check it

```sh
systemctl status trackex-hub
sudo trackex-hub status
journalctl -u trackex-hub -e
```

`systemctl status` should say `active (running)`. `trackex-hub status` prints one line of JSON, for example:

```text
{"version":"1.0.2",...,"hub_url":"https://192.168.1.20:8443","lan":true,"running":true,...,"devices_active":0}
```

## Firewall

If the machine runs a firewall, allow the hub's port from your LAN only. With `ufw` and a 192.168.1.x network:

```sh
sudo ufw allow from 192.168.1.0/24 to any port 8443 proto tcp
```

Do not forward the port on your router. The hub refuses connections whose source is outside the private address ranges, but a router that rewrites source addresses makes a stranger look private. The way in from outside is a VPN ([away-from-home.md](away-from-home.md)).

## If it does not work

See [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start). Every command and flag is in [cli.md](cli.md), and the keys in `/etc/trackex-hub/config.toml` are in [configuration.md](configuration.md).
