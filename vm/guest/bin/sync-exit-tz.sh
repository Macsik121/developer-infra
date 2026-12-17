#!/usr/bin/env bash
# ==============================================================================
# developer-infra v3.0 — Exit-Node Timezone Synchronizer (P0-3 / D23)
# ==============================================================================
# Invoked via `sudo /usr/local/sbin/sync-exit-tz.sh [IANA_TZ]` by `vpn-ctl.ps1`
# (as vmadmin) after `vpn-ctl select` so the guest OS timezone aligns with the
# active VPN exit node instead of leaking the user's real local timezone.
# ==============================================================================
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: sync-exit-tz.sh must run as root (via vmadmin sudo)." >&2
  exit 1
fi

STATUS_API_URL="${DEVINFRA_VPN_STATUS_URL:-http://127.0.0.1:9099/api/status}"

is_valid_iana_tz() {
  local tz="${1:-}"
  [[ "$tz" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+.-]+){1,2}$ ]] || return 1
  [[ -f "/usr/share/zoneinfo/${tz}" ]] || return 1
  return 0
}

detect_timezone() {
  local candidate=""

  # 1. Explicit CLI override
  if [[ -n "${1:-}" ]]; then
    printf '%s' "$1"
    return 0
  fi

  # 2. Local ubuntu-vpn loopback status dashboard (zero external hop if present)
  if command -v jq >/dev/null 2>&1; then
    candidate="$(curl -fsS --connect-timeout 2 --max-time 3 "$STATUS_API_URL" 2>/dev/null \
      | jq -r '.geo.timezone // .timezone // .exit.timezone // empty' 2>/dev/null || true)"
    if is_valid_iana_tz "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  fi

  # 3. Query active VPN exit timezone through tunnel
  local url
  for url in "https://ipinfo.io/timezone" "https://ipapi.co/timezone"; do
    candidate="$(curl -fsS --connect-timeout 5 --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if is_valid_iana_tz "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done

  return 1
}

target_tz="$(detect_timezone "${1:-}" || true)"
if ! is_valid_iana_tz "$target_tz"; then
  echo "WARN: Could not resolve a valid IANA timezone for current VPN exit; keeping current timezone ($(timedatectl show -p Timezone --value 2>/dev/null || echo unknown))." >&2
  exit 0
fi

current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
if [[ "$current_tz" == "$target_tz" ]]; then
  echo "Timezone already aligned: ${target_tz}"
  exit 0
fi

timedatectl set-timezone "$target_tz"
echo "Synced VM timezone: ${current_tz:-unknown} -> ${target_tz}"
