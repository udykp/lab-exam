#!/bin/bash
# =============================================================================
# SecureLab exam network lock
# -----------------------------------------------------------------------------
# While the exam app runs, the exam user may only talk to:
#   - loopback (local backend, MySQL, systemd-resolved on 127.0.0.53)
#   - the DNS servers in /etc/resolv.conf (port 53 only)
#   - the exam server(s) in SECURELAB_NET_ALLOW_HOSTS (resolved at lock time)
#   - any extra CIDRs in SECURELAB_NET_ALLOW (e.g. the lab subnet)
# Everything else is REJECTED: GitHub, pastebins, pip, ChatGPT, ...
#
# The rule matches only the exam user's UID (meta skuid), so root/system
# services (apt, NTP, systemd-resolved's own upstream lookups, examguard) are
# untouched. nftables rules are in-memory only: a reboot always clears them.
#
# Installed root-owned to /opt/securelab-kiosk/netlock.sh and called via a
# NOPASSWD sudoers rule from run.sh. It takes NO user-supplied addresses: all
# allow-list input comes from the root-owned /opt/securelab-kiosk/kiosk.env.
#
# Usage: netlock.sh on | off | status
# =============================================================================
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

TABLE="securelab_netlock"
ENV_FILE=/opt/securelab-kiosk/kiosk.env

if [ "$(id -u)" -ne 0 ]; then
  echo "netlock: must run as root" >&2
  exit 1
fi

SECURELAB_KIOSK_USER=""
SECURELAB_NET_ALLOW_HOSTS=""
SECURELAB_NET_ALLOW=""
# shellcheck disable=SC1090
[ -r "$ENV_FILE" ] && . "$ENV_FILE"

lock_off() {
  nft delete table inet "$TABLE" 2>/dev/null || true
  echo "netlock: OFF (network restored)"
}

lock_on() {
  if [ -z "$SECURELAB_KIOSK_USER" ] || ! KUID=$(id -u "$SECURELAB_KIOSK_USER" 2>/dev/null); then
    echo "netlock: SECURELAB_KIOSK_USER missing/invalid in $ENV_FILE" >&2
    exit 1
  fi
  if [ "$KUID" -eq 0 ]; then
    echo "netlock: refusing to lock root" >&2
    exit 1
  fi

  local v4=() v6=() dns4=() dns6=() h ip
  # Exam server host(s) -> every A/AAAA record.
  for h in $SECURELAB_NET_ALLOW_HOSTS; do
    while read -r ip _; do
      case "$ip" in *:*) v6+=("$ip") ;; *.*) v4+=("$ip") ;; esac
    done < <(getent ahosts "$h" 2>/dev/null | awk '{print $1}' | sort -u)
  done
  # Extra literal IPs / CIDRs.
  for ip in $SECURELAB_NET_ALLOW; do
    case "$ip" in *:*) v6+=("$ip") ;; *.*) v4+=("$ip") ;; esac
  done
  # DNS resolvers (non-loopback ones only matter; loopback is allowed anyway).
  while read -r ip; do
    case "$ip" in 127.*|::1) ;; *:*) dns6+=("$ip") ;; *.*) dns4+=("$ip") ;; esac
  done < <(awk '$1=="nameserver"{print $2}' /etc/resolv.conf 2>/dev/null)

  if [ ${#v4[@]} -eq 0 ] && [ ${#v6[@]} -eq 0 ]; then
    echo "netlock: WARNING: no exam-server address resolved (hosts: '${SECURELAB_NET_ALLOW_HOSTS}')." >&2
    echo "netlock: locking anyway — only loopback will work." >&2
  fi

  join() { local IFS=,; echo "$*"; }
  {
    echo "table inet $TABLE {"
    echo "  set allow4 { type ipv4_addr; flags interval; auto-merge; }"
    echo "  set allow6 { type ipv6_addr; flags interval; auto-merge; }"
    echo "  set dns4 { type ipv4_addr; }"
    echo "  set dns6 { type ipv6_addr; }"
    echo "  chain output {"
    echo "    type filter hook output priority 0; policy accept;"
    echo "    meta skuid != $KUID accept"
    echo "    oifname \"lo\" accept"
    echo "    ct state established,related accept"
    echo "    ip daddr @allow4 accept"
    echo "    ip6 daddr @allow6 accept"
    echo "    ip daddr @dns4 meta l4proto { tcp, udp } th dport 53 accept"
    echo "    ip6 daddr @dns6 meta l4proto { tcp, udp } th dport 53 accept"
    echo "    counter reject with icmpx type admin-prohibited"
    echo "  }"
    echo "}"
    [ ${#v4[@]}   -gt 0 ] && echo "add element inet $TABLE allow4 { $(join "${v4[@]}") }"
    [ ${#v6[@]}   -gt 0 ] && echo "add element inet $TABLE allow6 { $(join "${v6[@]}") }"
    [ ${#dns4[@]} -gt 0 ] && echo "add element inet $TABLE dns4 { $(join "${dns4[@]}") }"
    [ ${#dns6[@]} -gt 0 ] && echo "add element inet $TABLE dns6 { $(join "${dns6[@]}") }"
    true
  } > /run/securelab-netlock.nft

  # Replace atomically: drop any old table, then load the new one.
  nft delete table inet "$TABLE" 2>/dev/null || true
  nft -f /run/securelab-netlock.nft
  echo "netlock: ON for $SECURELAB_KIOSK_USER (uid $KUID); allowed: ${v4[*]:-} ${v6[*]:-}"
}

case "${1:-}" in
  on)     lock_on ;;
  off)    lock_off ;;
  status) nft list table inet "$TABLE" 2>/dev/null || echo "netlock: OFF" ;;
  *)      echo "Usage: $0 on|off|status" >&2; exit 2 ;;
esac
