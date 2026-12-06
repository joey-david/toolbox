<p align="center"><b>Run any Android app in an LXD emulator container and stream it to a browser over noVNC behind a PIN login.</b></p>

## Quickstart

1. Install the container files (`auth/relay-auth.py`, `web/index.html`, `nginx/*.conf`, and `systemd/*.service`), set `APP_COMPONENT` in `android-relay-emulator.service`, and copy `auth/relay-auth.env.example` to `/etc/android-relay-auth.env` with your user hashes, secret, and public `RELAY_ORIGIN`.
2. Enable the auth proxy and reload nginx inside the LXD container:

```sh
systemctl enable --now android-relay-auth.service
systemctl reload nginx
```

3. On the LXD host, install `host/lxd-network-guard.sh` and enable `host/lxd-network-guard.timer` to keep container NAT healthy.

The emulator, VNC, and websockify services start on demand after login and stop automatically once all browser tabs disconnect.
