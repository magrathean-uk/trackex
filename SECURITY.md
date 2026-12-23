# Security policy

## Supported versions

| Version | Supported |
| --- | --- |
| The latest release of the app and the latest release of the hub | yes |
| Older releases | no |

Trackex is maintained by one person. Fixes go into the latest release; there are no backports.

## Reporting a vulnerability

Email <contact+trackex@magrathean.uk> with the subject `SECURITY: Trackex`. Do not open a public issue or pull request for a vulnerability.

Include:
- what is affected (iPhone app, Watch app, hub, a package, the pairing flow) and the version: Settings > About > Version in the app, `trackex-hub --version` for the hub;
- what an attacker needs (network position, a paired phone, a copy of the database) and what they gain;
- steps to reproduce, using synthetic data;
- whether you intend to publish, and when.

Never send real coordinates, location history, hub databases or backups, bearer tokens, pairing QR codes or invitation codes, certificate private keys, zones or unredacted logs. A reproduction never needs them.

### What to expect

Reports are read by the maintainer, who replies when they can; there is no service level. The aim is to acknowledge a report within a week and to say within a month whether it is accepted. A fix ships as a new release, and the report is credited in [CHANGELOG.md](CHANGELOG.md) unless you ask not to be named. Please allow a reasonable time before publishing details; if a fix is slow, say so and agree a date.

### Safe harbour

Testing your own hub and your own phone, in good faith, within this policy, and reporting what you find is welcome. Do not test hubs or devices that are not yours.

## Release signing

A release's `SHA256SUMS` is signed as `SHA256SUMS.asc` with the OpenPGP key of György Bolyki for MAGRATHEAN UK LTD:

```text
A8D0 E923 E503 293D 7497  1EFC D363 2193 7AEB BDAA
```

The public key is [RELEASE_SIGNING_KEY.asc](RELEASE_SIGNING_KEY.asc). How to check a download with it: [Verifying a release](docs/releases/verification.md). A signature that does not verify, or a release signed with another key, is a security problem: report it as above.

## Scope

In scope:
- the iPhone and Watch apps;
- the hub and its packages (PyPI wheels, Mac app, Debian packages, Docker kit);
- pairing, the bearer and certificate-pin handling, and the hub API ([docs/api/hub-v1.md](docs/api/hub-v1.md)).
- release integrity: the checksums, their signature and the release key.

Out of scope:
- a hub deliberately exposed to the internet, behind a reverse proxy, tunnel or forwarded port: the hub is documented as private-network only;
- anything that needs physical access to an unlocked phone or computer the attacker already controls, or a jailbroken device;
- a person who already holds a valid bearer token or the hub database doing what that token or database allows (see the threat model);
- denial of service from a device on your own private network;
- vulnerabilities in dependencies with no reachable path in Trackex (report those upstream);
- findings from automated scanners without a demonstrated impact.

## Threat model

Trackex assumes the hub runs on a computer you control, on a network you control (your LAN, or a VPN such as WireGuard or Tailscale), and that the people who can reach that network are not all trusted. It stores a complete location history, so the design limits who can reach it and keeps copies small in number.

### Where data is and is not

- **Phone**: points, an outbox, and the history read back from the hub are in a local database protected by iOS data protection (available after the first unlock since boot). The hub bearer token is in the Keychain, accessible after first unlock and this device only, never synchronised.
- **Backups of the phone**: iCloud Backup and a computer backup include that database, with the zones in it, so that points the hub does not have yet are not lost with the phone. Apple encrypts an iCloud backup end to end only when Advanced Data Protection is on; an unencrypted computer backup can be read by anyone with that disk. Deleting points or using Reset Trackex does not change backups made earlier ([how to leave Trackex out](docs/architecture/data-and-retention.md#in-backups-of-your-iphone)).
- **Zones**: the circles never go to the hub. Points inside a zone are removed on the device before upload. The phone keeps a copy of the zones (name, centre and radius, with the time of the last change, and a marker for deleted zones) in the Keychain so they survive a reinstall; Apple synchronises that item through iCloud Keychain when you have it on, and encrypts it end to end. The zones are also in the local database, and so in backups of the phone. The watch receives the zones from the phone.
- **Hub**: a SQLite database holding every uploaded point (time, coordinates, altitude, accuracy, speed, direction, source, an install identifier), the routes and map tiles built from them, deletion records, paired devices (name and a hash of the bearer, never the bearer itself), unused invitations (hashed) and a random secret used when rotating bearers. The database is not encrypted at rest; the hub creates its folder 0700 and the files 0600 and refuses to start if they are readable by others.
- **Backups**: `trackex-hub backup` writes a plain SQLite snapshot with the same contents. Where you keep it, and who can read it, is up to you. Anyone with a snapshot has the history and should be treated as able to impersonate a paired phone.
- **Telemetry**: the iPhone app sends crash reports and anonymous daily usage counts to Magrathean's own servers (crash reports through the open-source sentry-cocoa SDK to a self-hosted GlitchTip; counts to a self-hosted Umami, and once per installation that the app was opened for the first time). They are always on and have no in-app switch; only Magrathean's server switch can stop them. A crash report also has the state of the device (such as memory, temperature state, battery and connection type) and recent system events, such as the app going to the background. They carry no identifier, location, zone, route or hub address and are not linked to you. The apps have no advertising or tracking SDKs, and the hub sends nothing to any other host. The hub's log has one line per request with the route, status and the first 8 characters of a device id; it never logs coordinates, bodies, bearers or invitation codes. Diagnostic logs on the phone are not uploaded.
- **Apple Maps**: the background map comes from Apple. To draw it, the phone asks Apple for the area on screen, which can be a place you have been or the place of a zone. Trackex does not send Apple the recorded points or the zones. With no location and no history yet, the zone map asks Apple's map search for your country or region by name, and sample data asks Apple Maps for its fictional routes.

### What the certificate pin protects against

The hub creates a self-signed certificate on first start. The invitation (the QR code) carries the SHA-256 of that certificate, and the phone checks it before it sends the pairing code and on every later connection, including background uploads. A device on the network that is not your hub, or that sits between your phone and the hub, cannot present a certificate that matches, so it cannot read or alter traffic or collect the bearer token.

The pin is only as good as the invitation: it arrives with the code, so someone who obtains the QR code before your phone uses it can pair a device of their own. A code works once and expires after 15 minutes (a pasted line after an hour; at most a day). Treat it like a password until it is used. After repeated wrong codes from one address the hub makes that address wait.

### What the hub checks

- Every request except pairing and the health checks needs a bearer token. Tokens are random, stored by the hub only as hashes, and each phone has its own. A token expires 30 days after its last use at the latest and never lives past 180 days from pairing; the app rotates it. `trackex-hub revoke <device-id>` ends one at once, and pairing a phone again, or **Unpair** in the app, asks the hub to revoke the previous token. If the hub cannot be reached then, use `trackex-hub revoke`.
- The hub refuses to bind a public address. In LAN mode (the default for a public install) it closes any connection from outside the private ranges (RFC 1918, 100.64.0.0/10, loopback, IPv6 unique-local and link-local) before the TLS handshake. That check sees only the immediate peer: it is a second line of defence, not the boundary. A proxy in front of the hub makes every request look local and removes it.

### What a stolen bearer token gives

A token is not tied to a device by anything the hub can verify. Whoever holds one and can reach the hub over the private network can read the whole history, upload points, delete days or areas and rotate or revoke that device's token. It cannot pair other devices, read other devices' tokens or reach the hub from the public internet. It stops working when revoked or expired. Revoke it, and pair again.

### What a stolen or unlocked phone gives

An unlocked phone shows the map and days and, through the app, can delete history. Trackex has no app lock of its own; it relies on the iOS passcode. A locked phone keeps the local database under iOS data protection and the token in the Keychain. Remove a lost phone with `trackex-hub revoke <device-id>` (find it with `trackex-hub devices`); that cuts it off from the hub, but points already on the phone stay there.

### What it does not protect against

- Anyone who can read the hub's data folder, a snapshot or the machine's disk: nothing is encrypted at rest. Use full-disk encryption on the hub computer and treat backups as private.
- A hub on an untrusted network or exposed to the internet.
- Someone with the hub machine's administrator access, who can change the hub.
- A compromised phone or iOS itself.
- Traffic analysis: a network observer can see that the phone talks to the hub and how much.

More: [docs/api/hub-v1.md](docs/api/hub-v1.md) (the API and pairing contract), [PRIVACY.md](PRIVACY.md) (what the app reads and where it goes) and [docs/hub/](docs/hub/README.md) (installing, pairing, backup).
