# Trackex hub

The hub is the small server your Trackex app sends its history to. It runs on a computer you own on your home network, keeps everything in one SQLite database and serves your map back to your phone over HTTPS with a certificate the phone pins when it pairs. Nothing else talks to it, and there is no Trackex cloud.

A new hub accepts connections from devices on your LAN by default, and from no one else. You install it once, pair each phone with a QR code, and after that it needs no attention beyond a backup. These guides describe hub version 1.2.0, which is on PyPI only; the other installs still give you 1.0.2 (see the table). The hub has its own version number; the apps use calendar versions (see [Versioning](../releases/versioning.md)).

New to this? Start with [getting-started.md](../guides/getting-started.md), which takes you from nothing to a recorded day.

## Choose an install

| You have | Install | Newest version | Guide |
| --- | --- | --- | --- |
| A Mac, a Linux machine (x86_64 or 64-bit ARM) or Windows with WSL2, and a terminal | `pipx install trackex-hub`, then `trackex-hub setup` (recommended) | 1.2.0 | [install-pipx.md](install-pipx.md) |
| A Mac that stays on (macOS 13 or later, Apple silicon or Intel) | Trackex Hub app (DMG) | 1.0.2 | [install-mac.md](install-mac.md) |
| A Debian or Ubuntu machine, including a Raspberry Pi with a 64-bit system | `.deb` package (amd64 or arm64) | 1.0.2 | [install-debian.md](install-debian.md) |
| A machine that already runs Docker | Docker kit and compose file | 1.0.2 | [install-docker.md](install-docker.md) |

1.1.0 and 1.2.0 were published on PyPI only. A 1.0.2 hub works with the current apps, but it lacks the fixes made since and some fields and messages in these guides ([changelog](../../CHANGELOG.md)). To have them today, use the pipx install.

Then:

- [Pair your phone](pairing.md) with a one-time QR code.
- [Reach the hub away from home](away-from-home.md) with Tailscale or WireGuard.
- [Upgrade, back up and uninstall](maintenance.md).
- [Every command and flag](cli.md) and [every configuration key](configuration.md).
- [Troubleshooting](../guides/troubleshooting.md) and [common questions](../guides/faq.md).

## Ground rules

- The hub serves only private addresses: loopback, your LAN (10/8, 172.16/12, 192.168/16), 100.64/10 (Tailscale) and IPv6 unique local or link-local addresses. A connection from anywhere else is closed before the TLS handshake. This is the default: every install writes a config with `lan = true` ([configuration.md](configuration.md#lan)).
- Never forward a router port to it, and never put a proxy, tunnel or "share" service in front of it. Away from home, use a VPN into your network instead ([away-from-home.md](away-from-home.md)).
- In Docker, publish the port only on the host's private address, never on all addresses.
- The hub holds the full history. Back it up ([maintenance.md](maintenance.md)).

## Downloads

The pipx install comes from PyPI (`pypi.org/project/trackex-hub`) and needs no download from here. The other installs come from the releases on GitHub, the newest of which is 1.0.2. Each has the PyPI wheels and sdist (`trackex_hub-<version>-*.whl`, `trackex_hub-<version>.tar.gz`), the Mac DMG, both Debian packages, the Docker kit, `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `RELEASE.txt` (the version and the source commit), `SHA256SUMS` and its signature `SHA256SUMS.asc`. Check what you downloaded before you install it. Check who made the release first: verify the signature `SHA256SUMS.asc` as in [Verifying a release](../releases/verification.md#verifying-a-release). Then check the files against it:

```sh
shasum -a 256 -c SHA256SUMS --ignore-missing
```

On Linux, `sha256sum -c SHA256SUMS --ignore-missing` does the same. Each file you downloaded must say `OK`.

The hub is free software under the GNU Affero General Public License version 3 (`LICENSE`); `NOTICE` says where its source is and `THIRD-PARTY-NOTICES.md` lists every library compiled into it with its licence.
