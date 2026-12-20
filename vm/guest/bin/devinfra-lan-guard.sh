#!/usr/bin/env bash
# ==============================================================================
# developer-infra v3.0 - Independent Host LAN Firewall Guard (P0-1 / ST-2)
# ==============================================================================
# Maintains dedicated iptables/ip6tables chains DEVINFRA_VM_LAN_OUT and
# DEVINFRA_VM_LAN_IN in the `mangle` table (OUTPUT/INPUT position 1) so:
#   1. `mangle` ALWAYS runs strictly BEFORE `nat` and `filter` - even when
#      ubuntu-vpn inserts DEVINFRA_OUT at filter OUTPUT 1 (with VPN_ALLOW_LAN=1
#      to preserve SSH), unauthorized RFC1918 traffic is already dropped in
#      `mangle` before filter/DEVINFRA_OUT ever sees it.
#   2. Hyper-V Default Switch gateway rotation across host reboots never locks
#      out SSH (dynamically resolves live $GW via ip -4 route).
#   3. Traffic inside sing-tun passes through to ubuntu-vpn rules.
#   4. All other RFC1918 + link-local ranges are dropped on the uplink NIC
#      except DHCP (67/68), SSH (TCP 22 <-> $GW), fwmark 0xff, and
#      bootstrap-only DNS ($GW:53) strictly while sing-tun is inactive.
# ==============================================================================
set -euo pipefail

CONF_FILE="${DEVINFRA_VM_CONF:-/etc/devinfra/vm.conf}"
VPN_ENV_FILE="${DEVINFRA_VPN_ENV:-/etc/devinfra-vpn/vpn.env}"
GW_CACHE_FILE="/run/devinfra-lan-guard.gw"
TABLE="mangle"
CHAIN_OUT="DEVINFRA_VM_LAN_OUT"
CHAIN_IN="DEVINFRA_VM_LAN_IN"
VPN_IFACE="sing-tun"
VPN_FWMARK="0xff"

RFC1918_CIDRS=(
  "10.0.0.0/8"
  "172.16.0.0/12"
  "192.168.0.0/16"
  "169.254.0.0/16"
)

VM_BLOCK_HOST_LAN="1"
if [[ -f "$CONF_FILE" ]]; then
  parsed_flag="$(awk -F= '/^[[:space:]]*VM_BLOCK_HOST_LAN[[:space:]]*=/ {gsub(/[[:space:]"\x27]/, "", $2); print $2; exit}' "$CONF_FILE" || true)"
  if [[ -n "$parsed_flag" ]]; then
    VM_BLOCK_HOST_LAN="$parsed_flag"
  fi
fi

log() {
  printf '[devinfra-lan-guard] %s\n' "$*" >&2
}

is_valid_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  local -a octets
  read -r -a octets <<< "$ip"
  local o
  for o in "${octets[@]}"; do
    (( o >= 0 && o <= 255 )) || return 1
  done
  return 0
}

detect_primary_iface() {
  local iface=""
  iface="$(ip -4 route show default 2>/dev/null | awk '
    {
      dev=""
      for (i=1; i<=NF; i++) if ($i=="dev") dev=$(i+1)
      if (dev != "" && dev != "lo" && dev !~ /^(sing-tun|tun|tap|docker|br-|veth)/) {
        print dev; exit
      }
    }
  ')"
  if [[ -z "$iface" ]]; then
    iface="$(ip -o -4 route show table all 2>/dev/null | awk '
      /default via / {
        dev=""
        for (i=1; i<=NF; i++) if ($i=="dev") dev=$(i+1)
        if (dev != "" && dev != "lo" && dev !~ /^(sing-tun|tun|tap|docker|br-|veth)/) {
          print dev; exit
        }
      }
    ')"
  fi
  if [[ -z "$iface" ]]; then
    iface="$(ip -o link show up 2>/dev/null | awk -F': ' '
      {
        name=$2; sub(/@.*/, "", name)
        if (name != "lo" && name !~ /^(sing-tun|tun|tap|docker|br-|veth)/) {
          print name; exit
        }
      }
    ')"
  fi
  printf '%s' "$iface"
}

detect_gateway() {
  local iface="$1"
  local gw=""
  if [[ -n "$iface" ]]; then
    gw="$(ip -4 route show default dev "$iface" 2>/dev/null | awk '/via / {for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')"
    if [[ -z "$gw" ]]; then
      gw="$(ip -4 route show table all dev "$iface" 2>/dev/null | awk '/default via / {for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')"
    fi
  fi
  if ! is_valid_ipv4 "$gw" && [[ -f "$GW_CACHE_FILE" ]]; then
    gw="$(tr -d '[:space:]' < "$GW_CACHE_FILE" || true)"
  fi
  if is_valid_ipv4 "$gw"; then
    printf '%s\n' "$gw" > "$GW_CACHE_FILE"
    printf '%s' "$gw"
  fi
}

ensure_chain_first() {
  local tool="$1"
  local hook="$2"
  local chain="$3"

  while "$tool" -t "$TABLE" -C "$hook" -j "$chain" 2>/dev/null; do
    "$tool" -t "$TABLE" -D "$hook" -j "$chain" 2>/dev/null || break
  done
  "$tool" -t "$TABLE" -I "$hook" 1 -j "$chain"
}

flush_guard() {
  local tool tbl
  for tool in iptables ip6tables; do
    command -v "$tool" >/dev/null 2>&1 || continue
    for tbl in mangle filter; do
      while "$tool" -t "$tbl" -C OUTPUT -j "$CHAIN_OUT" 2>/dev/null; do
        "$tool" -t "$tbl" -D OUTPUT -j "$CHAIN_OUT" 2>/dev/null || break
      done
      while "$tool" -t "$tbl" -C INPUT -j "$CHAIN_IN" 2>/dev/null; do
        "$tool" -t "$tbl" -D INPUT -j "$CHAIN_IN" 2>/dev/null || break
      done
      "$tool" -t "$tbl" -F "$CHAIN_OUT" 2>/dev/null || true
      "$tool" -t "$tbl" -X "$CHAIN_OUT" 2>/dev/null || true
      "$tool" -t "$tbl" -F "$CHAIN_IN" 2>/dev/null || true
      "$tool" -t "$tbl" -X "$CHAIN_IN" 2>/dev/null || true
    done
  done
  rm -f "$GW_CACHE_FILE"
  log "Flushed $CHAIN_OUT and $CHAIN_IN."
}

apply_guard() {
  local allow_bootstrap_dns="0"
  if [[ "${1:-}" == "--bootstrap-dns" ]]; then
    allow_bootstrap_dns="1"
  fi
  if [[ "$VM_BLOCK_HOST_LAN" != "1" ]]; then
    log "VM_BLOCK_HOST_LAN=${VM_BLOCK_HOST_LAN} (disabled); flushing guard chains."
    flush_guard
    return 0
  fi

  local iface gw vpn_active="0"
  iface="$(detect_primary_iface)"
  if [[ -z "$iface" ]]; then
    log "ERROR: Could not detect primary network interface."
    return 1
  fi

  gw="$(detect_gateway "$iface")"
  if ! is_valid_ipv4 "$gw"; then
    log "WARN: No IPv4 gateway detected yet on ${iface}; skipping until DHCP is routable."
    return 0
  fi

  if ip link show "$VPN_IFACE" >/dev/null 2>&1; then
    vpn_active="1"
  fi

  # --- IPv4 mangle chains (execute strictly before filter/DEVINFRA_OUT) ---
  iptables -t "$TABLE" -N "$CHAIN_OUT" 2>/dev/null || true
  iptables -t "$TABLE" -N "$CHAIN_IN" 2>/dev/null || true
  iptables -t "$TABLE" -F "$CHAIN_OUT"
  iptables -t "$TABLE" -F "$CHAIN_IN"

  # OUTBOUND rules
  iptables -t "$TABLE" -A "$CHAIN_OUT" -o lo -j RETURN
  iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$VPN_IFACE" -j RETURN
  iptables -t "$TABLE" -A "$CHAIN_OUT" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  # Allow DHCP client requests on primary uplink
  iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -p udp --sport 68 --dport 67 -j RETURN
  # Allow SSH replies strictly to the live Hyper-V gateway $GW
  iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -p tcp --sport 22 -d "$gw" -j RETURN
  # Allow encrypted ubuntu-vpn underlay packets marked with fwmark 0xff
  iptables -t "$TABLE" -A "$CHAIN_OUT" -m mark --mark "$VPN_FWMARK" -j RETURN
  # P0-1: Allow DNS to $GW strictly when sing-tun is inactive AND one of:
  #   - initial pre-VPN bootstrap (before /etc/devinfra-vpn/vpn.env exists),
  #   - explicit --bootstrap-dns flag (during vpn-ctl setup/direct/stop), or
  #   - ubuntu-vpn was intentionally put into root-owned `direct` mode (/run/devinfra-vpn/mode).
  # In `strict` mode (including after reboot), $gw:53 stays 100% blocked (zero DNS leak).
  local vpn_mode=""
  if [[ -r /run/devinfra-vpn/mode ]]; then
    vpn_mode="$(tr -d '[:space:]' < /run/devinfra-vpn/mode 2>/dev/null || true)"
  fi
  local dns_bootstrap_applied="0"
  if [[ "$vpn_active" == "0" && ( "$allow_bootstrap_dns" == "1" || ! -f "$VPN_ENV_FILE" || "$vpn_mode" == "direct" ) ]]; then
    iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -p udp -d "$gw" --dport 53 -j RETURN
    iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -p tcp -d "$gw" --dport 53 -j RETURN
    dns_bootstrap_applied="1"
  fi
  # P1-1: Drop all other RFC1918 and link-local destinations strictly on uplink $iface
  # (keeps future Stage 2 local docker0 / br-* bridge traffic working while blocking host LAN)
  local cidr
  for cidr in "${RFC1918_CIDRS[@]}"; do
    iptables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -d "$cidr" -j DROP
  done
  iptables -t "$TABLE" -A "$CHAIN_OUT" -j RETURN

  # INBOUND rules
  iptables -t "$TABLE" -A "$CHAIN_IN" -i lo -j RETURN
  iptables -t "$TABLE" -A "$CHAIN_IN" -i "$VPN_IFACE" -j RETURN
  iptables -t "$TABLE" -A "$CHAIN_IN" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  # Allow DHCP offers/acks on primary uplink
  iptables -t "$TABLE" -A "$CHAIN_IN" -i "$iface" -p udp --sport 67 --dport 68 -j RETURN
  # Allow SSH inbound strictly from the live Hyper-V gateway $GW
  iptables -t "$TABLE" -A "$CHAIN_IN" -i "$iface" -p tcp -s "$gw" --dport 22 -j RETURN
  # Drop unsolicited inbound RFC1918 and link-local traffic on uplink $iface
  for cidr in "${RFC1918_CIDRS[@]}"; do
    iptables -t "$TABLE" -A "$CHAIN_IN" -i "$iface" -s "$cidr" -j DROP
  done
  iptables -t "$TABLE" -A "$CHAIN_IN" -j RETURN

  ensure_chain_first iptables OUTPUT "$CHAIN_OUT"
  ensure_chain_first iptables INPUT "$CHAIN_IN"

  # --- IPv6 mangle LAN guard (block ULA / link-local lateral probing on uplink) ---
  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -t "$TABLE" -N "$CHAIN_OUT" 2>/dev/null || true
    ip6tables -t "$TABLE" -N "$CHAIN_IN" 2>/dev/null || true
    ip6tables -t "$TABLE" -F "$CHAIN_OUT"
    ip6tables -t "$TABLE" -F "$CHAIN_IN"

    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -o lo -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -o "$VPN_IFACE" -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -m mark --mark "$VPN_FWMARK" -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -d fc00::/7 -j DROP
    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -o "$iface" -d fe80::/10 -j DROP
    ip6tables -t "$TABLE" -A "$CHAIN_OUT" -j RETURN

    ip6tables -t "$TABLE" -A "$CHAIN_IN" -i lo -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_IN" -i "$VPN_IFACE" -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_IN" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    ip6tables -t "$TABLE" -A "$CHAIN_IN" -i "$iface" -s fc00::/7 -j DROP
    ip6tables -t "$TABLE" -A "$CHAIN_IN" -i "$iface" -s fe80::/10 -j DROP
    ip6tables -t "$TABLE" -A "$CHAIN_IN" -j RETURN

    ensure_chain_first ip6tables OUTPUT "$CHAIN_OUT"
    ensure_chain_first ip6tables INPUT "$CHAIN_IN"
  fi

  log "Applied LAN guard (table=${TABLE}) on iface=${iface} gw=${gw} vpn_active=${vpn_active} bootstrap_dns=${dns_bootstrap_applied}."
}

status_guard() {
  echo "=== DEVINFRA_VM_LAN_GUARD (IPv4 table=${TABLE}) ==="
  iptables -t "$TABLE" -L OUTPUT -n -v --line-numbers | head -n 6 || true
  iptables -t "$TABLE" -L "$CHAIN_OUT" -n -v --line-numbers 2>/dev/null || echo "($CHAIN_OUT not active)"
  iptables -t "$TABLE" -L INPUT -n -v --line-numbers | head -n 6 || true
  iptables -t "$TABLE" -L "$CHAIN_IN" -n -v --line-numbers 2>/dev/null || echo "($CHAIN_IN not active)"
}

case "${1:-apply}" in
  apply)  apply_guard "${2:-}" ;;
  flush)  flush_guard ;;
  status) status_guard ;;
  *)
    echo "Usage: $0 {apply [--bootstrap-dns]|flush|status}" >&2
    exit 2
    ;;
esac
