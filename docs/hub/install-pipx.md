# Install the hub with pipx

This guide installs the hub from PyPI with pipx, step by step, on macOS, Linux or Windows through WSL2. You do not need to know Python or Rust: the package carries the finished hub program, and pipx only puts it in a private folder and on your `PATH`. Every command is shown; type it into a terminal and press Enter.

The short version, for a computer that already has pipx:

```sh
pipx install trackex-hub
trackex-hub setup
```

`setup` prints a QR code; scan it with Trackex on the phone ([pairing.md](pairing.md)).

## What you need

| Item | Requirement |
| --- | --- |
| Computer | One that stays on at home: a Mac (macOS 13 or later, Apple silicon or Intel), a Linux machine (x86_64 or 64-bit ARM such as a Raspberry Pi 4 or 5 with a 64-bit system, any distribution with systemd) or a Windows 10 or 11 PC with WSL2 |
| Python and pipx | Python 3.11 or later and pipx; step 2 installs both |
| Network | The computer on your home network; `pypi.org` and `files.pythonhosted.org` reachable while installing |
| Rights | `sudo` only to install pipx with your system's package manager. The hub itself runs as you, from your home folder. Run `pipx` and `trackex-hub setup` as that ordinary user, not as root or with `sudo`: `setup` refuses to install the hub for root |

## Step 1: open a terminal

- **macOS**: Finder > Applications > Utilities > Terminal.
- **Linux**: your desktop's Terminal, or SSH into the machine.
- **Windows (WSL2)**: WSL2 runs a real Linux system inside Windows, and the hub runs inside it. If you do not have it yet, open PowerShell as administrator (right-click Start > Terminal (Admin)) and run `wsl --install -d Ubuntu-24.04`, restart when asked and choose a Linux user name and password. From then on open Ubuntu from the Start menu and run every command below in it, not in PowerShell. See [WSL2 notes](#wsl2-notes) before you pair.

## Step 2: install pipx

### macOS

Install [Homebrew](https://brew.sh) if you do not have it (the command is on its home page), then:

```sh
brew install pipx
pipx ensurepath
```

### Ubuntu 24.04 or newer, Debian 12 or newer, Raspberry Pi OS (and WSL2 with Ubuntu)

```sh
sudo apt update
sudo apt install -y pipx
pipx ensurepath
```

### Fedora

```sh
sudo dnf install -y pipx
pipx ensurepath
```

### Arch Linux

```sh
sudo pacman -S python-pipx
pipx ensurepath
```

### Anything else

```sh
python3 -m pip install --user pipx
python3 -m pipx ensurepath
```

`pipx ensurepath` adds `~/.local/bin` to your `PATH`. Close the terminal and open a new one so the change takes effect, then check: `pipx --version` prints a version number.

## Step 3: install the hub

```sh
pipx install trackex-hub
trackex-hub --version
```

You should see `trackex-hub` and a version number such as `trackex-hub 1.2.0`. If the shell says `command not found`, open a new terminal (step 2's `ensurepath` has not taken effect yet).

## Step 4: set it up

```sh
trackex-hub setup
```

`setup` does everything in one go and asks no questions:

1. Finds this computer's private (LAN) address and writes the hub's config, advertising that address on port 8443. The hub listens on that address only and accepts connections only from private addresses.
2. Installs the hub as a service for your user and starts it: a LaunchAgent on macOS, a systemd user service on Linux. It starts again after a restart or a crash.
3. Waits until the hub answers.
4. Prints a QR code. In Trackex on the phone choose **Pair with your hub** > **Scan QR Code** within 15 minutes. Continue with [pairing.md](pairing.md).

The output ends like this (the QR code is drawn above the JSON line, and the values differ on your machine):

```text
installed and started the hub service (/home/you/.config/systemd/user/trackex-hub.service)
the hub is ready at https://192.168.1.20:8443
...QR code...
{"hub_url":"https://192.168.1.20:8443","tls_pin":"<64 hex digits>","code":"<single-use code>","expires_at":"2026-01-01T12:15:00Z"}
```

To choose the address or port yourself (a DHCP reservation, a host name, port 9443), pass them the first time: `trackex-hub setup --advertise-host 192.168.1.20 --port 9443`. With a host name the hub still listens only on this computer's private address, never on every interface; if `setup` finds no private address it stops and asks for one (`--advertise-host` with the address, or `--advertise-host 127.0.0.1` to serve this computer only). Once the config exists `setup` never changes it; edit the file and run `trackex-hub setup` again, which restarts the hub on the new port.

On macOS the first start may ask whether `trackex-hub` may accept incoming network connections. Choose **Allow**, or your phone cannot reach it.

`setup` is safe to run again at any time: it checks the service, starts it if it stopped, and prints a new QR code. It does not restart a running hub unless something it runs changed: a new version or binary (after `pipx upgrade`) or an edited config.

## Where things are

| | macOS | Linux |
| --- | --- | --- |
| Config, database, certificate and key (private to you) | `~/Library/Application Support/Trackex Hub/` | `~/.local/share/trackex-hub/` |
| Service | `~/Library/LaunchAgents/com.magrathean.trackex.hub.plist` | `~/.config/systemd/user/trackex-hub.service` |
| Log | `~/Library/Logs/Trackex Hub/hub.err.log` | `journalctl --user -u trackex-hub` |

After `setup`, every other command finds this config by itself: `trackex-hub status`, `trackex-hub invite --qr`, `trackex-hub devices`, `trackex-hub backup --out <dir>`.

## macOS: pipx and the Trackex Hub app together

On macOS `setup` uses the same service and data folder as the [Trackex Hub app](install-mac.md), so a Mac runs one hub whichever way you installed it. The rule is one owner: the service belongs to whichever copy of the hub installed it, for as long as that copy is still on the Mac. The other one shows the hub's state and pairing but does not change, stop or remove the service.

- **App first, then `setup`**: `setup` says the app runs the hub and changes nothing. Use the app, or choose **Remove Hub Service** in the app (it keeps the data) and run `trackex-hub setup` again.
- **`setup` first, then the app**: the app leaves the hub alone and says it was installed with `trackex-hub setup`; its menu shows **Managed by trackex-hub setup** instead of Start and Stop. To manage the hub from the app instead, run `trackex-hub setup --uninstall` (it keeps the data), then choose **Start Hub** in the app.

If the copy that installed the service is gone (you deleted the app, or ran `pipx uninstall` without `setup --uninstall`), the other one takes the service over the next time you run it. Your data folder stays the same either way.

## Linux: keeping the hub running after you log out

A systemd user service normally stops when you log out. `setup` turns on lingering for your user (`loginctl enable-linger`) so the hub keeps running and starts at boot. If your system does not allow that without `sudo`, `setup` prints the one command to run:

```sh
sudo loginctl enable-linger "$USER"
```

If the session cannot reach your systemd user manager at all (for example after `su` to another user), `setup` writes a system unit that runs the hub as you and prints the one `sudo` command that installs and starts it. Run that, then `trackex-hub setup` again for the QR code. After a `pipx upgrade` or a config change, `setup` prints the same kind of command to update that unit and restart the hub. If that command fails part way, `setup` keeps printing it until the restart has succeeded.

## WSL2 notes

- systemd must be on. Recent Ubuntu images have it; if `setup` says systemd is not running, add these two lines to `/etc/wsl.conf` (`sudo nano /etc/wsl.conf`), run `wsl --shutdown` in PowerShell and open Ubuntu again:

  ```ini
  [boot]
  systemd=true
  ```

- WSL2 has its own private network inside Windows, so by default your phone cannot reach a hub in it. Turn on mirrored networking: create `C:\Users\<you>\.wslconfig` with the lines `[wsl2]` and `networkingMode=mirrored`, run `wsl --shutdown`, open Ubuntu, then run `trackex-hub setup`. The hub then has your PC's LAN address. Allow port 8443 in Windows Firewall for private networks when Windows asks.
- WSL2 stops when nothing uses it, and Windows sleeps. For a hub that is always there, a Mac or Linux machine is the better home.

## Upgrade

```sh
pipx upgrade trackex-hub
trackex-hub setup
```

`setup` sees the new version, rewrites the service and restarts the hub. Before a new version changes the database the hub saves a copy in `pre-upgrade/` beside it. Your config, certificate and paired phones carry over.

## Uninstall

```sh
trackex-hub setup --uninstall
pipx uninstall trackex-hub
```

This stops and removes the service, turns lingering off again if `setup` turned it on (it leaves lingering alone if it could not tell whether it was already on), and keeps your data. On Linux, if the service is in `~/.config` but `XDG_CONFIG_HOME` now points elsewhere, it removes nothing; run `env -u XDG_CONFIG_HOME trackex-hub setup --uninstall`. It removes nothing if it cannot confirm the hub stopped, and it leaves a service the Mac app installed to the app. To delete the data too (your whole history, the certificate your phones pin), take a backup first ([maintenance.md](maintenance.md)), then run `trackex-hub setup --uninstall --delete-data` before `pipx uninstall`. Before it stops the service it checks each folder it would delete and refuses, naming the reason, a folder that is not the hub's own (the data folder must hold the hub's config or database, the log folder only `.log` files), a symbolic link anywhere between your home folder and the folder, and a folder outside or directly inside your home folder. It then takes the hub's own database lock, plus a second lock file kept beside the data folder (a small hidden file that stays after the delete), and refuses while any hub still uses the data (one started in a terminal, a system service, a container), naming it. It cannot be undone.

## Other ways to install

- [Mac app](install-mac.md): a menu-bar app with a DMG, for a Mac without the terminal.
- [Docker](install-docker.md): for a machine that already runs containers.
- [Debian package](install-debian.md): a system service under its own user on Debian or Ubuntu.

## If it does not work

See [troubleshooting.md](../guides/troubleshooting.md#the-hub-will-not-start). `command not found` after step 3 means a new terminal is needed after `pipx ensurepath`. Every command and flag is in [cli.md](cli.md), and the config keys are in [configuration.md](configuration.md).
