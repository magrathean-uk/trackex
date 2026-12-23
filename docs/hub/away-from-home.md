# Reach the hub away from home

The hub answers only private addresses, so your phone reaches it from outside your home through a VPN that puts the phone on your home network. Trackex has no relay of its own. The two good ways are Tailscale (easiest) and WireGuard (no third party).

Without a VPN nothing is lost: the phone keeps its points and uploads them the next time it is home. When points have waited ten minutes, Trackex says **Cannot reach your hub. Check your connection. If your hub needs a VPN, check that it is on.** For a hub address on your home network it says to check that the hub is on and that the iPhone is on the same network.

## Never put a proxy in front of the hub

Never put a proxy, tunnel or sharing service in front of the hub: no reverse proxy (nginx, Caddy, Traefik), no port forwarding on your router, no Cloudflare Tunnel, ngrok, Tailscale Funnel or Tailscale Serve. Every request would then reach the hub from the proxy's own private or loopback address, which switches off the hub's only check of who is calling and can put your whole location history on the internet. Do not count on the hub to refuse a forwarded port. It closes a connection only when it sees a public source address. In Docker, or behind a router that rewrites source addresses, a connection from the internet can look private, and the port then exposes the hub to strangers: they can reach its health checks and pairing, though history still needs a paired phone's key.

## Tailscale

Tailscale is a VPN that connects your own devices. Install it on the phone and on a machine at home, signed in to the same account.

**pipx, Debian or Docker hub (keeps the LAN address you paired with).** Make the hub machine (or another always-on machine at home) a subnet router for your LAN, so the phone reaches the hub's LAN address from anywhere:

```sh
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf
sudo tailscale up --advertise-routes=192.168.1.0/24
```

Use your own LAN range, then approve the route in the Tailscale admin console (Machines > the machine > Edit route settings). Nothing changes on the hub or the phone; with Tailscale on, the phone reaches the hub at the same address everywhere.

**Mac hub.** The Mac app names the hub `<your Mac>.local`, a name that only works on your home network. Install Tailscale on the Mac, then point the hub at the Mac's Tailscale name or address instead:

1. Find the Mac's Tailscale address (`100.x.y.z`) or MagicDNS name in the Tailscale menu.
2. In `~/Library/Application Support/Trackex Hub/config.toml`, set `advertise_host = "100.x.y.z"` (or the MagicDNS name).
3. Choose **Stop Hub**, then **Start Hub**, then **Pair a Phone**, and pair the phone again.

The phone now reaches the hub through Tailscale at home and away, so keep Tailscale on on the phone. The certificate stays the same; the hub prints a note that it does not name the new host, which is expected.

## WireGuard

Run a WireGuard server at home: many routers have one built in (OpenWrt, UniFi, FRITZ!Box, pfSense, OPNsense), or use a small Linux machine. In the phone's WireGuard tunnel, set `AllowedIPs` to include your home LAN range (for example `192.168.1.0/24`) so traffic to the hub goes through the tunnel, and turn on On-Demand for networks other than your home Wi-Fi.

The hub sees the phone's tunnel address or your router's LAN address, both private, so no hub change is needed for a pipx, Debian or Docker hub. A Mac hub's `.local` name does not resolve through WireGuard: give the Mac a fixed LAN address (a DHCP reservation), set `advertise_host` to it as in the Tailscale steps above, and pair again.

Only open WireGuard's own UDP port on your router. Never the hub's.

## If it does not work

With the VPN on, the phone must reach the hub's address exactly as it paired. Check from the phone with **Settings > Hub > Test Connection**, then see [troubleshooting.md](../guides/troubleshooting.md#the-phone-cannot-reach-the-hub).
