# Support

Start with the [documentation](https://magrathean.uk/solutions/trackex/docs/) (also in [docs/](docs/README.md)) and [troubleshooting](docs/guides/troubleshooting.md). Setup help for the hub is in [docs/hub/](docs/hub/README.md): install, pairing, away from home, backup and upgrade. Answers to common questions are on the published [support page](docs/legal/support.md).

| Need | Use |
| --- | --- |
| Something in the app or the hub does not work | [Bug report](https://github.com/magrathean-uk/trackex/issues/new?template=bug_report.yml) |
| A change you would like | [Feature request](https://github.com/magrathean-uk/trackex/issues/new?template=feature_request.yml) |
| A page that is wrong or unclear | [Documentation problem](https://github.com/magrathean-uk/trackex/issues/new?template=documentation.yml) |
| A security problem | [SECURITY.md](SECURITY.md), never an issue |
| Anything else, or you would rather not use GitHub | <contact+trackex@magrathean.uk> |
| A legal notice | <contact@magrathean.uk> with the subject `LEGAL NOTICE` |

Trackex is maintained by one person. Replies come when they can; there is no service level.

## What to include in a bug report

- Whether it concerns the app or the hub.
- The app version (Settings > About > Version) or the hub version (`trackex-hub --version`) and how you installed it (pipx, Mac app, Debian package, Docker).
- The iOS and watchOS versions and the iPhone and Watch models.
- What you did, what you expected and what happened.
- For the hub, the relevant lines of its log with anything that identifies a place or a device removed.

## What never to attach

Coordinates, location history, hub databases or backups, bearer tokens, pairing QR codes, invitation codes, certificate keys, zones or screenshots of the map that show where you have been. Crop or blur the map. A bug never needs them, and issues are public.

## No warranty

Trackex is provided without warranty or a support commitment under the GNU AGPL. Paid support, hosting or support for modified builds needs a separate written agreement with MAGRATHEAN UK LTD. A fork must not present itself as an official Trackex release.

The published support page is generated from [docs/legal/support.md](docs/legal/support.md).
