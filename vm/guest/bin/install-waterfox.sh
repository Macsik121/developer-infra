#!/usr/bin/env bash
# ==============================================================================
# developer-infra v3.0 - Verified Waterfox Installer (OBS GPG APT + Pinned Tarball)
# ==============================================================================
# Default mode (when WATERFOX_DOWNLOAD_URL is empty):
#   Installs official Waterfox via the BrowserWorks OpenSUSE Build Service (OBS)
#   APT repository after strictly verifying the pinned GPG key fingerprint:
#     CA48 C43A 22BC D3F4 7813 F9FF D89C AAE3 9D6F 4771
#
# Pinned tarball mode (when WATERFOX_DOWNLOAD_URL is provided):
#   Requires WATERFOX_SHA256 (64-hex) or WATERFOX_SHA512 (128-hex), verifies
#   the archive fail-closed, extracts into /opt/waterfox, and links /usr/local/bin/waterfox.
#
# Always applies the selected enterprise policies.json preset (`balanced` or
# `strict-rfp`) to /etc/waterfox/policies/policies.json and active distribution dirs.
# ==============================================================================
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: install-waterfox.sh must run as root." >&2
  exit 1
fi

CONF_FILE="${DEVINFRA_VM_CONF:-/etc/devinfra/vm.conf}"
POLICY_DIR="/etc/devinfra/waterfox"
INSTALL_DIR="/opt/waterfox"
SYMLINK_PATH="/usr/local/bin/waterfox"

OBS_REPO_BASE="https://download.opensuse.org/repositories/isv:/BrowserWorks/xUbuntu_24.04"
OBS_KEY_URL="${OBS_REPO_BASE}/Release.key"
OBS_KEY_FPR="CA48C43A22BCD3F47813F9FFD89CAAE39D6F4771"
OBS_KEYRING="/usr/share/keyrings/waterfox.gpg"
OBS_LIST="/etc/apt/sources.list.d/waterfox.list"

read_conf_key() {
  local key="$1"
  local default_val="${2:-}"
  if [[ -f "$CONF_FILE" ]]; then
    local val
    val="$(awk -F= -v k="$key" '
      $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
        sub(/^[^=]*=/, "", $0)
        gsub(/^[[:space:]"\x27]+|[[:space:]"\x27]+$/, "", $0)
        print $0
        exit
      }
    ' "$CONF_FILE" || true)"
    if [[ -n "$val" ]]; then
      printf '%s' "$val"
      return 0
    fi
  fi
  printf '%s' "$default_val"
}

WATERFOX_PRIVACY_PRESET="$(read_conf_key WATERFOX_PRIVACY_PRESET balanced)"
WATERFOX_DOWNLOAD_URL="$(read_conf_key WATERFOX_DOWNLOAD_URL "")"
WATERFOX_CHECKSUM="$(read_conf_key WATERFOX_SHA256 "")"
if [[ -z "$WATERFOX_CHECKSUM" ]]; then
  WATERFOX_CHECKSUM="$(read_conf_key WATERFOX_SHA512 "")"
fi
VM_BOOTSTRAP_PROXY="$(read_conf_key VM_BOOTSTRAP_PROXY "")"

APPLY_POLICY_ONLY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preset)
      WATERFOX_PRIVACY_PRESET="${2:-}"
      shift 2
      ;;
    --apply-policy)
      APPLY_POLICY_ONLY="${2:-}"
      shift 2
      ;;
    --url)
      WATERFOX_DOWNLOAD_URL="${2:-}"
      shift 2
      ;;
    --sha256|--sha512|--checksum)
      WATERFOX_CHECKSUM="${2:-}"
      shift 2
      ;;
    *)
      echo "Usage: $0 [--preset balanced|strict-rfp] [--apply-policy balanced|strict-rfp] [--url URL --sha256|--sha512 HEX]" >&2
      exit 2
      ;;
  esac
done

apply_policy() {
  local preset="$1"
  local extra_dir="${2:-}"
  case "$preset" in
    balanced|strict-rfp) ;;
    *)
      echo "ERROR: Invalid Waterfox privacy preset '${preset}'. Allowed: balanced, strict-rfp." >&2
      exit 2
      ;;
  esac
  local src="${POLICY_DIR}/policies.${preset}.json"
  if [[ ! -f "$src" ]]; then
    echo "ERROR: Policy file not found: ${src}" >&2
    exit 1
  fi
  jq -e '.policies | type == "object"' "$src" >/dev/null

  # System-wide Mozilla/Waterfox enterprise policy path (applies to both APT and tarball installs)
  install -d -m 0755 /etc/waterfox/policies
  install -m 0644 "$src" /etc/waterfox/policies/policies.json
  echo "[install-waterfox] Applied enterprise policy preset '${preset}' -> /etc/waterfox/policies/policies.json"

  local d
  for d in "$extra_dir" "$INSTALL_DIR" /usr/lib/waterfox; do
    if [[ -n "$d" && -d "$d" ]]; then
      install -d -m 0755 "${d}/distribution"
      install -m 0644 "$src" "${d}/distribution/policies.json"
      echo "[install-waterfox] Applied enterprise policy preset '${preset}' -> ${d}/distribution/policies.json"
    fi
  done
}

if [[ -n "$APPLY_POLICY_ONLY" ]]; then
  apply_policy "$APPLY_POLICY_ONLY"
  exit 0
fi

curl_fetch() {
  local -a args=(curl -fsSL --retry 2 --connect-timeout 15 --max-time 180)
  if [[ -n "$VM_BOOTSTRAP_PROXY" ]]; then
    args+=(--proxy "$VM_BOOTSTRAP_PROXY")
  fi
  "${args[@]}" "$@"
}

is_valid_checksum() {
  local hex="${1:-}"
  [[ "$hex" =~ ^[0-9a-fA-F]{64}$ || "$hex" =~ ^[0-9a-fA-F]{128}$ ]]
}

verify_checksum() {
  local hex="${1,,}"
  local file="$2"
  if [[ "${#hex}" -eq 64 ]]; then
    echo "[install-waterfox] Verifying SHA-256 checksum..."
    printf '%s  %s\n' "$hex" "$file" | sha256sum -c -
  elif [[ "${#hex}" -eq 128 ]]; then
    echo "[install-waterfox] Verifying SHA-512 checksum..."
    printf '%s  %s\n' "$hex" "$file" | sha512sum -c -
  else
    echo "ERROR: Unsupported checksum length (${#hex}); expected 64 (SHA-256) or 128 (SHA-512) hex chars." >&2
    return 1
  fi
}

WORK_DIR="$(mktemp -d /tmp/devinfra-waterfox.XXXXXX)"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# Mode A: Official BrowserWorks OBS GPG-verified APT repository (default)
# ------------------------------------------------------------------------------
if [[ -z "$WATERFOX_DOWNLOAD_URL" ]]; then
  echo "[install-waterfox] Fetching official BrowserWorks OBS GPG key..."
  key_asc="${WORK_DIR}/waterfox-obs.asc"
  curl_fetch "$OBS_KEY_URL" -o "$key_asc"

  actual_fpr="$(gpg --batch --show-keys --with-colons "$key_asc" 2>/dev/null | awk -F: '$1=="fpr" { print toupper($10); exit }')"
  if [[ "$actual_fpr" != "$OBS_KEY_FPR" ]]; then
    echo "ERROR: GPG fingerprint mismatch for Waterfox OBS repository!" >&2
    echo "  Expected: ${OBS_KEY_FPR}" >&2
    echo "  Actual:   ${actual_fpr:-<empty>}" >&2
    exit 1
  fi
  echo "[install-waterfox] Verified official OBS GPG fingerprint: ${actual_fpr}"

  install -d -m 0755 /usr/share/keyrings
  gpg --batch --yes --dearmor -o "$OBS_KEYRING" "$key_asc"
  chmod 0644 "$OBS_KEYRING"

  printf 'deb [signed-by=%s] %s/ /\n' "$OBS_KEYRING" "$OBS_REPO_BASE" >"$OBS_LIST"
  chmod 0644 "$OBS_LIST"

  if [[ -n "$VM_BOOTSTRAP_PROXY" ]]; then
    export http_proxy="$VM_BOOTSTRAP_PROXY"
    export https_proxy="$VM_BOOTSTRAP_PROXY"
  fi

  apt-get -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 -o Acquire::Retries=2 update -y
  DEBIAN_FRONTEND=noninteractive apt-get \
    -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 -o Acquire::Retries=2 \
    install -y --no-install-recommends waterfox

  apply_policy "$WATERFOX_PRIVACY_PRESET"
  echo "[install-waterfox] Installed Waterfox via official GPG-verified OBS APT repo ($(command -v waterfox || echo /usr/bin/waterfox))."
  exit 0
fi

# ------------------------------------------------------------------------------
# Mode B: Pinned Tarball with mandatory SHA-256 / SHA-512 verification
# ------------------------------------------------------------------------------
if [[ -z "$WATERFOX_CHECKSUM" ]]; then
  echo "ERROR: Refusing unverified Waterfox install: WATERFOX_SHA256 (64-hex) or WATERFOX_SHA512 (128-hex) is required when WATERFOX_DOWNLOAD_URL is set." >&2
  exit 1
fi

if ! is_valid_checksum "$WATERFOX_CHECKSUM"; then
  echo "ERROR: Invalid checksum format (expected 64-hex SHA-256 or 128-hex SHA-512)." >&2
  exit 1
fi

archive_name="$(basename "${WATERFOX_DOWNLOAD_URL%%\?*}")"
archive_path="${WORK_DIR}/${archive_name}"
echo "[install-waterfox] Downloading ${WATERFOX_DOWNLOAD_URL}..."
curl_fetch "$WATERFOX_DOWNLOAD_URL" -o "$archive_path"

verify_checksum "$WATERFOX_CHECKSUM" "$archive_path"

extract_dir="${WORK_DIR}/extract"
mkdir -p "$extract_dir"
tar -xf "$archive_path" -C "$extract_dir"

if [[ -x "${extract_dir}/waterfox/waterfox" ]]; then
  src_tree="${extract_dir}/waterfox"
elif [[ -x "${extract_dir}/waterfox" ]]; then
  src_tree="${extract_dir}"
else
  echo "ERROR: Extracted archive does not contain an executable waterfox binary." >&2
  exit 1
fi

stage_dir="/opt/waterfox.new.$$"
rm -rf "$stage_dir"
cp -a "$src_tree" "$stage_dir"
chown -R root:root "$stage_dir"
apply_policy "$WATERFOX_PRIVACY_PRESET" "$stage_dir"

rm -rf "${INSTALL_DIR}.old"
if [[ -d "$INSTALL_DIR" ]]; then
  mv "$INSTALL_DIR" "${INSTALL_DIR}.old"
fi
mv "$stage_dir" "$INSTALL_DIR"
rm -rf "${INSTALL_DIR}.old"

ln -sfn "${INSTALL_DIR}/waterfox" "$SYMLINK_PATH"
echo "[install-waterfox] Installed Waterfox cleanly at ${INSTALL_DIR} (symlink: ${SYMLINK_PATH})."
