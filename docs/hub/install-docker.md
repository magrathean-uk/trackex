# Run the hub in Docker

The Docker kit builds and runs the hub from a compose file. Nothing is pulled from a registry except the pinned Rust and Alpine base images; the image is built on your machine (or loaded from the release), runs as an unprivileged user with a read-only root file system, and keeps its data in a named volume.

You need Docker Engine with the compose plugin (`docker compose version`), or Docker Desktop, on amd64 or arm64.

## The one setting that matters: TRACKEX_PUBLISH_ADDRESS

`TRACKEX_PUBLISH_ADDRESS` is this host's own private LAN address, for example `192.168.1.20`. Compose publishes the hub's port on that address only.

This matters because, with Docker's normal bridge networking, every connection reaches the hub from Docker's internal gateway address, so the hub cannot tell a phone on your Wi-Fi from a stranger on the internet. Publishing only on a private address is what keeps it off the internet. The hub refuses to start if the address is missing, public or a wildcard (`0.0.0.0`). Never publish it as `-p 8443:8443` or on all addresses.

IPv6 works too: use the host's unique local address in brackets, such as `[fd00::20]`. `127.0.0.1` or `[::1]` are accepted for a local test: Compose then publishes the port on the host's loopback only, and the hub inside the container listens on all of the container's interfaces so the published port reaches it.

## Install

1. The newest kit is 1.0.2 ([newer versions are on PyPI only](README.md#choose-an-install)). Download `trackex-hub-docker-<version>.tar.gz`, `SHA256SUMS` and `SHA256SUMS.asc` (and, to skip building, `trackex-hub-image_<version>_<arch>.tar.gz` for your machine's architecture). Check who made the release first: verify the signature `SHA256SUMS.asc` as in [Verifying a release](../releases/verification.md#verifying-a-release). Then check the files: `sha256sum -c SHA256SUMS --ignore-missing`.
2. Unpack the kit and go into it:

   ```sh
   tar -xzf trackex-hub-docker-<version>.tar.gz
   cd trackex-hub-docker-<version>
   ```

3. Optional: load the prebuilt image, so compose uses it instead of building (building takes a few minutes):

   ```sh
   docker load -i ../trackex-hub-image_<version>_<arch>.tar.gz
   ```

4. Save your settings in a `.env` file beside `compose.yaml`, so later commands use them too:

   ```sh
   echo 'TRACKEX_PUBLISH_ADDRESS=192.168.1.20' > .env
   ```

5. If you loaded the prebuilt image, start the hub with `docker compose up -d --no-build`. If you need Compose to build the image, use `docker compose up -d --build`. Check the service with `docker compose ps`: the `hub` service should say `running`. `docker compose exec hub trackex-hub status` prints one line of JSON with `"running":true`.

6. Pair your phone ([pairing.md](pairing.md)):

   ```sh
   docker compose exec hub trackex-hub invite --qr
   ```

The same kit is in the source repository under `hub/`; `docker compose up -d --build` works there too, and builds the version of the source you checked out.

## Settings

All of them go in `.env`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `TRACKEX_PUBLISH_ADDRESS` | required | this host's private address; the only address the port is published on |
| `TRACKEX_ADVERTISE_HOST` | the publish address | the name or address phones connect to and the certificate names |
| `TRACKEX_PORT` | `8443` | the port, the same inside and outside the container |

`TRACKEX_ADVERTISE_HOST` and `TRACKEX_PORT` are written into the hub's config on the first start only. After that the container refuses to start with another `TRACKEX_PORT`, and another `TRACKEX_ADVERTISE_HOST` only gives a warning: change `bind` or `advertise_host` in the config instead. The config, database, certificate and key live in the `trackex-hub_trackex-hub` volume.

## Everyday commands

```sh
docker compose exec hub trackex-hub status
docker compose exec hub trackex-hub devices
docker compose logs -f hub
docker compose restart hub
```

Give the host a fixed LAN address (a DHCP reservation), because phones connect to the address they paired with. Allow the port from your LAN in the host's firewall if it has one, and never forward it on your router.

## If it does not work

The hub refuses to start and prints `set TRACKEX_PUBLISH_ADDRESS to this host's private LAN address` when `.env` has no address, or says the address is not private or loopback when it is public or `0.0.0.0`. Fix `.env` and run `docker compose up -d` again. Other symptoms are in [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start); the commands are in [cli.md](cli.md).
