<p align="center"><b>Small Linux server ops utilities for CPU thermal capping, Ethernet/Wi-Fi failover, and FIFO-backed remote sudo sessions.</b></p>

## Quickstart

```sh
# Install thermal cap and uplink failover on a Linux host
sudo install -m 0755 thermal-cap.py uplink-failover.sh /usr/local/sbin/
sudo install -m 0644 systemd/* /etc/systemd/system/
sudo systemctl enable --now thermal-cap.service uplink-failover.timer

# Open a local FIFO-backed remote sudo session from your workstation
python3 remote-sudo-session.py my-server
```

Configure `ETH_IFACE` and `WIFI_IFACE` in `/etc/default/uplink-failover`, and tune `THERMAL_SENSOR`, `THERMAL_CAP_KHZ`, `THERMAL_ENGAGE_MC`, and `THERMAL_RELEASE_MC` via environment variables.
