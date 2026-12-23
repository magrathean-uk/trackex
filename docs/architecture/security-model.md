# Security model

This page says who can reach your history, what each safeguard protects, and what it does not. The short version: Trackex keeps your history on a computer you run, on a network you control, behind a certificate your phone pins and a token only your phone holds. It does not encrypt the hub's database, and it trusts anyone who can read that computer's disk.

The policy for reporting a vulnerability, and the full threat model this page explains, are in [SECURITY.md](../../SECURITY.md).

## Trust boundaries

| Boundary | What crosses it | What guards it |
| --- | --- | --- |
| iPhone to hub | Points, deletions, history reads | HTTPS (TLS 1.3) to a pinned certificate, a per-phone bearer token, a private-network listener |
| Watch to iPhone | Watch points, zones, acknowledgements | Apple's Watch connection between the paired devices; Trackex adds no layer of its own |
| Hub computer | The database, certificate key, backups | File permissions and whoever administers that computer |
| Your network | Every connection to the hub | Your router, Wi-Fi password and VPN. The hub refuses public addresses (below) |

There is no Trackex server between any of these. The background map comes from Apple Maps: the phone asks Apple for the area on screen, never sending it your recorded points or zones. Separately, the iPhone app sends anonymous crash reports and daily usage counts to Magrathean's own servers: always on, with no in-app switch (only Magrathean's server switch can stop them), no identifier, nothing about locations, zones, routes or the hub, and not linked to the user. The apps have no advertising or tracking SDKs, and the hub sends nothing to any other host.

## Pairing

1. On the hub computer you run `trackex-hub invite --qr` (or `trackex-hub setup`, which prints one at the end). The hub writes a single-use invitation: the hub address, a random 256-bit code, an expiry time and `tls_pin`, the SHA-256 of the hub's certificate.
2. You scan the QR code with Trackex. The phone connects to the hub address and checks that the certificate the hub presents has exactly that SHA-256. Only then does it send the code (`POST /v1/pair`).
3. The hub checks the code, marks it used, and replies with a device id and a bearer token. It stores only a hash of the token.
4. The phone keeps the token in the Keychain (this device only, never synchronised) and keeps the pin for every later connection.

Invitation lifetimes:

| Invitation | Expires after |
| --- | --- |
| `trackex-hub invite --qr` | 15 minutes |
| `trackex-hub invite` (a pasted line) | 60 minutes |
| `--minutes <n>` | `n` minutes, at most 1440 (one day) |

After five wrong codes from one address, the hub makes that address wait 1 second, doubling with each further failure up to 5 minutes. A correct, unused code always pairs.

Pairing steps for people are in [Pairing](../hub/pairing.md).

## Certificate pinning

The hub creates a self-signed certificate the first time it starts and keeps it beside the database (`trackex-hub-cert.pem` and `trackex-hub-key.pem`, the key readable by the hub's user only). It never replaces it, because a new certificate would change the pin every phone holds.

The phone pins the certificate itself, not a certificate authority. It checks the pin before it sends the pairing code and on every later connection, background uploads included. The hub serves TLS 1.3 only, preferring the hybrid post-quantum key exchange X25519MLKEM768 with X25519 as the fallback.

**What this protects against.** A device on your network that is not your hub, or one that sits between your phone and the hub, cannot present a certificate with the pinned SHA-256. The phone refuses the connection, so that device cannot read or change the traffic and never sees the bearer token.

**What it does not protect against.** The pin arrives with the code. Someone who photographs or copies the QR code before your phone uses it can pair a device of their own. Treat an unused invitation like a password. If you are not sure who saw it, run `trackex-hub invite --cancel`, which ends every unused invitation at once.

If you lose the certificate and key (for example by restoring the database without them), every phone has to pair again. The hub does not make another pair by itself while a phone is paired: it refuses to start and names the missing file, so that you can put it back. `trackex-hub new-identity --yes` accepts the loss. [Maintenance](../hub/maintenance.md) says what to back up.

## Bearer tokens

- Every request except pairing and the health checks (`/healthz`, `/readyz`) needs a bearer token.
- Each phone has its own token. Tokens are random and stored by the hub only as SHA-256 hashes.
- A token expires 30 days after its last use at the latest, and never lives past 180 days from pairing. The app rotates it before then; the token it replaces keeps working for 24 hours. If the reply with the new token is lost, the old one can still fetch that same new token, and do nothing else, until the old one would have expired or somebody uses the new one, so a phone that was away for days is not locked out: when the hub refuses its token, the app asks for the successor once before it says that you have to pair again. At 180 days the phone has to pair again.
- `trackex-hub revoke <device-id>` ends a token at once. `trackex-hub devices` lists the device ids. When you pair a phone again or choose **Unpair**, the app also tries to revoke its previous token on that hub; if that fails, the old token stays valid until it expires, so revoke it with `trackex-hub revoke`.

Worked example, removing a lost phone. Run on the hub computer:

```sh
trackex-hub devices
```

```text
device_id	name	paired	expires	status
0b7c2e4a-1111-4c2d-9e3f-000000000001	Example iPhone	2026-12-01T09:00:00Z	2026-12-31T09:00:00Z	active
```

Copy the id of the lost phone and revoke it:

```sh
trackex-hub revoke 0b7c2e4a-1111-4c2d-9e3f-000000000001
```

```text
revoked 0b7c2e4a-1111-4c2d-9e3f-000000000001
```

From then on that phone gets `401 unauthorized` on every request. Points already on the lost phone stay on it.

On a hub with managed recovery (a `[recovery]` section in its configuration), `backup` is refused; such a hub runs `serve`, `invite`, `migrate`, `status`, `devices`, `revoke`, `export`, `new-identity` and the `recovery` commands. `status`, `devices` and `export` only read, and `revoke` first proves the database against the recovery authority ([Maintenance](../hub/maintenance.md#managed-recovery), [CLI](../hub/cli.md#revoke)). Managed recovery is experimental.

## The network listener

The hub refuses to listen on a public address. It accepts two shapes of configuration ([Configuration](../hub/configuration.md) has every key):

- **LAN mode** (`lan = true`). This is what `trackex-hub setup` and `trackex-hub init` write, so it is the default for every install. The hub may listen on all interfaces, and it closes any connection whose source is outside the private ranges before the TLS handshake starts. The private ranges are loopback, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 (the shared range some VPNs use), IPv6 unique-local (fc00::/7) and link-local addresses.
- **Private bind** (no `lan`). The hub listens on one loopback or private address only, for example the hub's address inside a VPN, and serves every peer that reaches that address.

The source-address check sees only the immediate peer. It is a second line of defence, not the boundary. If you put a reverse proxy, tunnel or "share" service in front of the hub, every request looks local and the check no longer helps. Do not forward a router port to the hub; to reach it away from home use a VPN into your network ([Away from home](../hub/away-from-home.md)).

## What an attacker on your network can and cannot do

Someone who has joined your Wi-Fi or LAN, but has no invitation, no token and no access to the hub computer:

| They can | They cannot |
| --- | --- |
| See that your phone talks to the hub, when, and how much (traffic analysis) | Read or alter the traffic: the phone checks the pin |
| Call `/healthz` and `/readyz`, which say only that the hub is up and ready | Read any history, days, tracks or tiles: every such route needs a token |
| Try pairing codes, slowed by the back-off; a code is 256 random bits | Pair without a valid, unused invitation |
| Send many requests and slow the hub (denial of service is out of scope) | Collect a token by pretending to be the hub |
| Use an invitation they copied before your phone used it | Use an invitation that has been used or has expired |

## What a stolen token or phone gives

- **A stolen bearer token.** The hub cannot tell which device presents a token. Whoever holds one and can reach the hub over your private network can read the whole history, upload points, delete days or areas, and rotate or revoke that token. It cannot pair other devices, read other tokens, or reach the hub from the internet. Revoke it and pair again.
- **An unlocked phone.** It shows the map and days and can delete history through the app. Trackex has no app lock of its own; it relies on the iPhone passcode.
- **A locked phone.** The local database is protected by iOS data protection (available after the first unlock since the phone started) and the token is in the Keychain. Revoke the phone on the hub; points already on it stay there.
- **A backup of the phone.** It holds the points and zones on the phone, but no hub token that works on another phone. Apple holds the key to an iCloud backup unless Advanced Data Protection is on, and an unencrypted computer backup can be read by anyone with that disk. [Data and retention](data-and-retention.md#in-backups-of-your-iphone) says how to leave Trackex out.
- **A lost Watch.** It holds the centre and radius of each of your zones (often home and work), the points it has not handed over yet and a recent position of its own, saved even while it is only Armed. watchOS keeps the files encrypted only until the first unlock after a restart. It has no hub token, so it cannot read your history or reach the hub. Reset Trackex on the iPhone erases it only when it next connects, so erase a lost Watch with Apple's Find My.

## What is not protected

- **The hub's disk.** The database is not encrypted at rest. The hub creates its folder with mode 0700 and the database with 0600, and refuses to start if they are readable by other users, but anyone who can read the disk, a backup or a snapshot has the full history. Use full-disk encryption on the hub computer and keep backups private. Treat anyone holding a backup as able to impersonate a paired phone.
- **The hub computer's administrators.** Anyone with administrator access can change or replace the hub.
- **A hub exposed to the internet**, behind a proxy, tunnel or forwarded port.
- **A compromised phone** or a compromised iOS.
- **Traffic analysis**, as above.

## Zones and what leaves the phone

Zones are circles you mark as places never to record. Points inside a zone are dropped on the iPhone, and the Watch sleeps its GPS inside them, so those points never reach the hub. Zones are never uploaded to or stored by the hub. The one exception is a deletion: when you accept removing the points already inside a new zone, the app sends that circle once in the delete request, and the hub keeps no record of it. The phone keeps a copy of them in the Keychain so they survive a reinstall; Apple synchronises that item through iCloud Keychain when you have it on, encrypted end to end. The zones are also in the app's database, which [backups of the iPhone](data-and-retention.md#in-backups-of-your-iphone) include. See [Zones and privacy](../guides/zones-and-privacy.md) and [Data and retention](data-and-retention.md).

## Logs

The hub logs one line per request with the route, the status and the first 8 characters of a device id. It never logs coordinates, request bodies, tokens or invitation codes. The hub's request log covers the `/v1/` routes, so the health checks are not logged. The app's diagnostic log stays on the device and is never uploaded automatically; coordinates and zones are removed from a log you choose to share.

If something does not work, see [Troubleshooting](../guides/troubleshooting.md).
