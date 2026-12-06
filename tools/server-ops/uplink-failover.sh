#!/usr/bin/env bash
set -euo pipefail

DEFAULTS_FILE=/etc/default/uplink-failover
[[ -r "$DEFAULTS_FILE" ]] && . "$DEFAULTS_FILE"

ETH_IFACE="${ETH_IFACE:-eth0}"
WIFI_IFACE="${WIFI_IFACE:-wlan0}"

read_operstate() {
  cat "/sys/class/net/$1/operstate" 2>/dev/null || echo unknown
}

wifi_is_up() {
  [[ "$(read_operstate "$WIFI_IFACE")" != "down" ]]
}

set_wifi_up() {
  ip link set "$WIFI_IFACE" up
}

set_wifi_down() {
  ip link set "$WIFI_IFACE" down
}

status() {
  printf 'ethernet_operstate=%s\n' "$(read_operstate "$ETH_IFACE")"
  printf 'wifi_operstate=%s\n' "$(read_operstate "$WIFI_IFACE")"
}

if [[ "${1:-}" == "--status" ]]; then
  status
  exit 0
fi

eth_state="$(read_operstate "$ETH_IFACE")"

case "$eth_state" in
  up|unknown)
    if wifi_is_up; then
      set_wifi_down
      logger -t uplink-failover "Ethernet is ${eth_state}; brought ${WIFI_IFACE} down to save power"
    fi
    ;;
  *)
    if ! wifi_is_up; then
      set_wifi_up
      logger -t uplink-failover "Ethernet is ${eth_state}; brought ${WIFI_IFACE} up for fallback connectivity"
    fi
    ;;
esac
