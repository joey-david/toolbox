#!/bin/sh
set -eu

CONTAINER="${LXD_CONTAINER:-android-relay}"
BRIDGE="${LXD_BRIDGE:-lxdbr0}"

container_state=$(lxc list "$CONTAINER" --format csv -c s 2>/dev/null || true)
[ "$container_state" = "RUNNING" ] || exit 0

check_container() {
    lxc exec "$CONTAINER" -- curl -4 -fsS --connect-timeout 3 --max-time 6 \
        https://clients3.google.com/generate_204 >/dev/null 2>&1
}

check_host() {
    curl -4 -fsS --connect-timeout 3 --max-time 6 \
        https://clients3.google.com/generate_204 >/dev/null 2>&1
}

check_container && exit 0

# An offline exit node leaves a default route in Tailscale's policy table,
# blocking both the host and the container even when the host WAN is up.
if ! check_host && command -v tailscale >/dev/null 2>&1 && tailscale status --json 2>/dev/null |
    jq -e '.ExitNodeStatus.Online == false' >/dev/null 2>&1; then
    tailscale set --exit-node=
fi

check_container && exit 0

# Restore LXD forwarding if the host is online but the container is not.
if check_host; then
    lxc network set "$BRIDGE" ipv4.nat false
    lxc network set "$BRIDGE" ipv4.nat true
fi

check_container
