#!/usr/bin/env bash
# Persist Docker published-port filtering. Docker DNAT happens before ufw's
# INPUT chain, so ufw alone does not protect published container ports.
# https://docs.docker.com/engine/network/packet-filtering-firewalls/
# https://docs.docker.com/engine/network/firewall-iptables/
set -euo pipefail

CONF="${MEDIA_STACK_FIREWALL_CONF:-/etc/media-stack/firewall.conf}"
COMMENT="media-stack"

if [[ ! -f "${CONF}" ]]; then
  echo "missing ${CONF}" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${CONF}"
if [[ -z "${LAN_SUBNET:-}" ]]; then
  echo "LAN_SUBNET unset in ${CONF}" >&2
  exit 1
fi

if ! iptables -nL DOCKER-USER >/dev/null 2>&1; then
  iptables -N DOCKER-USER
fi

# Remove previous media-stack lines (idempotent).
mapfile -t nums < <(iptables -L DOCKER-USER --line-numbers -n | awk -v c="${COMMENT}" '$0 ~ c {print $1}' | tac)
if ((${#nums[@]} > 0)); then
  for n in "${nums[@]}"; do
    iptables -D DOCKER-USER "${n}"
  done
fi

# Established replies first, then LAN, then drop the rest of forwarded Docker traffic.
iptables -A DOCKER-USER -m comment --comment "${COMMENT}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
iptables -A DOCKER-USER -m comment --comment "${COMMENT}" -s "${LAN_SUBNET}" -j RETURN
iptables -A DOCKER-USER -m comment --comment "${COMMENT}" -j DROP
