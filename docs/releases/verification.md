# Verifying a release

This page says what each hub release provides for checking what you downloaded, and how to check it. It also says plainly what a release does not provide.

The iPhone and Watch apps are coming to the App Store. Apple signs and checks apps it distributes; there is nothing for you to verify.

## What a hub release contains

Each hub release is one set of files. The packages carry the version in their names:

| File | What it is |
| --- | --- |
| `Trackex-Hub-<version>.dmg` | The Mac menu-bar app |
| `trackex-hub_<version>_amd64.deb`, `trackex-hub_<version>_arm64.deb` | Debian and Ubuntu packages |
| `trackex_hub-<version>-py3-none-macosx_*_universal2.whl` and two `manylinux` wheels (x86_64 and aarch64) | The PyPI wheels, the same files `pipx install trackex-hub` downloads |
| `trackex_hub-<version>.tar.gz` | The PyPI source distribution |
| `trackex-hub-docker-<version>.tar.gz` | The Docker kit: build context, `compose.yaml` and the hub guides |
| `trackex-hub-image_<version>_<arch>.tar.gz` | A built Docker image for one architecture, for `docker load` |
| `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `third-party-sbom.json` | The AGPL-3.0 licence, the source offer, every compiled-in library's licence, and a CycloneDX software bill of materials |
| `RELEASE.txt` | The version, the git commit it was built from, the build time and whether the release is complete |
| `SHA256SUMS` | The SHA-256 of every other file in the release except its signature |
| `SHA256SUMS.asc` | An OpenPGP signature of `SHA256SUMS` made with the release key |

## What each check proves

| Provided | Proves | Does not prove |
| --- | --- | --- |
| `SHA256SUMS` | The file you have is the file in the release, byte for byte | Who made the release, on its own |
| `SHA256SUMS.asc` | `SHA256SUMS`, and so every file it lists, comes from the holder of the release key | That the key holder built the files from the named commit |
| Developer ID signature, notarisation and stapled ticket on the DMG and the Mac app | Apple has checked the Mac app and it is unchanged since it was signed | Anything about the other packages |
| `RELEASE.txt` names the source commit | Which commit to read or build | That the binaries were built from it: nothing in the release proves that |

Not provided: no separate signature on each `.deb` package, wheel or Docker image (the signed `SHA256SUMS` covers them), and no signed apt repository. If you need more assurance than that, build the hub from the tagged source yourself ([Build from source](../reference/build-from-source.md)).

## Verifying a release

Check the signature first, then the checksums. You need GnuPG (`gpg`).

1. Download `RELEASE_SIGNING_KEY.asc` from the repository and import it:

   ```sh
   curl -fsSLO https://raw.githubusercontent.com/magrathean-uk/trackex/main/RELEASE_SIGNING_KEY.asc
   gpg --import RELEASE_SIGNING_KEY.asc
   ```

2. Check that the key is the release key. The fingerprint must be exactly this:

   ```sh
   gpg --fingerprint contact@magrathean.uk
   ```

   ```text
   A43B 517A 25C5 9994 6546  39ED 9CB5 BEA1 F3D6 5EDD
   ```

   The key belongs to György Bolyki, who publishes Trackex for MAGRATHEAN UK LTD. The same fingerprint is in [SECURITY.md](../../SECURITY.md) and [NOTICE](../../NOTICE).

3. Put `SHA256SUMS` and `SHA256SUMS.asc` from the release in one folder and check the signature:

   ```sh
   gpg --verify SHA256SUMS.asc SHA256SUMS
   ```

   The output must say `Good signature from "György Bolyki`, with one of the key's addresses, and name the fingerprint above. GnuPG also warns that the key is not certified with a trusted signature unless you have signed it yourself; that warning is expected, and checking the fingerprint in step 2 is what it asks you to do. `BAD signature` means `SHA256SUMS` was changed: do not use the release.

4. Check your files against the signed `SHA256SUMS`, as the next section describes.

Version tags signed with the same key can be checked after importing it: `git tag -v <tag>`.

## Check the checksums

1. Put `SHA256SUMS` in the same folder as the files you downloaded.
2. In that folder, on a Mac:

   ```sh
   shasum -a 256 -c SHA256SUMS --ignore-missing
   ```

   On Linux:

   ```sh
   sha256sum -c SHA256SUMS --ignore-missing
   ```

3. Every file you downloaded must be listed with `OK`:

   ```text
   trackex-hub_1.0.2_arm64.deb: OK
   ```

   `FAILED` means the file is damaged or not the released one: delete it and download it again. `--ignore-missing` skips the release files you did not download.

## Check a PyPI install

`pipx install trackex-hub` downloads a wheel from PyPI, and pip checks it against the SHA-256 that PyPI lists for that file. To compare those with the release's `SHA256SUMS` as well:

1. Download the wheel for your computer without installing it:

   ```sh
   python3 -m pip download trackex-hub==1.0.2 --no-deps --only-binary :all: -d trackex-download
   ```

2. Print its checksum:

   ```sh
   shasum -a 256 trackex-download/*.whl
   ```

3. The value must match the line for the same file name in `SHA256SUMS`.

After installing, `trackex-hub --version` prints the version you expect:

```text
trackex-hub 1.0.2
```

## Check the Mac app

The DMG and the app inside it are signed with a Developer ID Application certificate, notarised by Apple, and have the notarisation ticket stapled, so macOS can check them offline. macOS checks them when you open them. To check by hand:

1. Check the DMG:

   ```sh
   spctl -a -vv -t open --context context:primary-signature Trackex-Hub-1.0.2.dmg
   ```

   The output starts with the file name followed by `: accepted`, and includes `source=Notarized Developer ID`.

2. Check the stapled ticket (needs the Xcode command line tools):

   ```sh
   xcrun stapler validate Trackex-Hub-1.0.2.dmg
   ```

   ```text
   The validate action worked!
   ```

3. After copying the app to Applications, check it too:

   ```sh
   spctl -a -vv -t exec "/Applications/Trackex Hub.app"
   ```

   Again the output says `: accepted` after the path and includes `source=Notarized Developer ID`.

## Check the source commit

`RELEASE.txt` names the commit the release was built from:

```text
Trackex hub 1.0.2
commit: <40-character commit id>
built: <UTC build time>
status: complete
```

`status: complete` means every package, including the Mac DMG, was built. Use the `commit:` line to find the source the release names, and the version tag `v<version>` in the repository for the released source.

## Report a problem

A checksum that does not match after a fresh download, a `BAD signature` from `gpg`, or a signature that macOS rejects, may be a security problem. Report it as [SECURITY.md](../../SECURITY.md) describes, not in a public issue.

If an install fails for another reason, see [Troubleshooting](../guides/troubleshooting.md).
