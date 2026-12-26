#!/usr/bin/env bash
# ==============================================================================
# developer-infra v3.0 — Guest GUI Application Installer & Registry Helper
# ==============================================================================
# Installs Linux GUI applications (via APT, local/HTTPS .deb, or existing binary
# registration) and registers them in /etc/devinfra/apps.d/<alias>.conf so they
# appear in `app-ctl apps` / `.\app-ctl.ps1 apps` and launch seamlessly via:
#   .\app-ctl.ps1 run <alias> [-NoAttach]
# ==============================================================================
set -euo pipefail

APPS_DIR="/etc/devinfra/apps.d"
DEV_APPS_DIR="/home/dev/.config/devinfra/apps.d"
VM_CONF="/etc/devinfra/vm.conf"
OPT_ROOT="${DEVINFRA_OPT_ROOT:-/opt}"
TMP_DIR=""
SNAP_DIR=""

cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
  if [[ -n "$SNAP_DIR" && -d "$SNAP_DIR" ]]; then
    rm -rf "$SNAP_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
developer-infra v3.0 — GUI App Installer & app-ctl Registry Helper

Usage (run as vmadmin via sudo for install/register/remove):
  sudo devinfra-app-install.sh apt <alias> [apt-package] [--bin <cmd|/path>] [--args "<flags>"] [--electron] [--no-recommends]
  sudo devinfra-app-install.sh deb <alias> <local.deb|https://url> [--bin <cmd|/path>] [--args "<flags>"] [--electron] [--allow-http]
  sudo devinfra-app-install.sh script <alias> <https://url|local.sh> [--as-root|--as-dev] [--shell sh|bash] [--bin <cmd|/path>] [--args "<flags>"] [--electron] [--yes] [-- <installer-args...>]
  sudo devinfra-app-install.sh register <alias> --bin <cmd|/path> [--args "<flags>"] [--electron] [--source <label>]
  sudo devinfra-app-install.sh remove <alias> [--purge]
  sudo devinfra-app-install.sh wizard
  devinfra-app-install.sh list

Examples:
  sudo devinfra-app-install.sh apt meld
  sudo devinfra-app-install.sh apt telegram telegram-desktop
  sudo devinfra-app-install.sh deb vscode /tmp/code_amd64.deb --bin code --electron
  sudo devinfra-app-install.sh deb obsidian https://github.com/obsidianmd/obsidian-releases/releases/download/v1.8.9/obsidian_1.8.9_amd64.deb --electron
  sudo devinfra-app-install.sh script zed https://zed.dev/install.sh
  sudo devinfra-app-install.sh script sysapp https://example.com/install.sh --as-root
  sudo devinfra-app-install.sh register dbeaver --bin /opt/dbeaver/dbeaver
  devinfra-app-install.sh list
  sudo devinfra-app-install.sh remove telegram --purge

After registration, launch from Windows PowerShell:
  .\app-ctl.ps1 apps
  .\app-ctl.ps1 run <alias>
  .\app-ctl.ps1 run <alias> -NoAttach   # when another Xpra window is already open
EOF
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "ERROR: This command must run as root (use: sudo /usr/local/sbin/devinfra-app-install.sh ...)." >&2
    exit 1
  fi
}

load_proxy_env() {
  if [[ -f "$VM_CONF" ]]; then
    local proxy
    proxy="$(awk -F= '$1=="VM_BOOTSTRAP_PROXY" {sub(/^[^=]*=/, ""); print; exit}' "$VM_CONF" || true)"
    if [[ -n "$proxy" ]]; then
      export http_proxy="$proxy"
      export https_proxy="$proxy"
    fi
  fi
}

validate_alias() {
  local alias_name="$1"
  if [[ ! "$alias_name" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || [[ "$alias_name" == *".."* ]]; then
    echo "ERROR: Invalid alias '${alias_name}'. Allowed: [A-Za-z0-9._-] (1..64 chars, no '..')." >&2
    exit 2
  fi
  case "$alias_name" in
    waterfox|terminal|run|apps|list|stop|stop-all|status|help|launch)
      echo "ERROR: Alias '${alias_name}' is reserved by app-ctl. Choose another alias." >&2
      exit 2
      ;;
  esac
}

validate_pkg_name() {
  local pkg="$1"
  if [[ ! "$pkg" =~ ^[a-z0-9][a-z0-9+.-]{0,127}$ ]]; then
    echo "ERROR: Invalid APT package name '${pkg}'." >&2
    exit 2
  fi
}

validate_single_line() {
  local label="$1"
  local val="$2"
  if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
    echo "ERROR: ${label} must be a single line (no newlines)." >&2
    exit 2
  fi
}

append_electron_flags() {
  local current="$1"
  local flag
  for flag in --disable-gpu --disable-dev-shm-usage; do
    if [[ " ${current} " != *" ${flag} "* ]]; then
      if [[ -n "$current" ]]; then
        current="${current} ${flag}"
      else
        current="${flag}"
      fi
    fi
  done
  printf '%s' "$current"
}

resolve_bin_path() {
  local candidate="$1"
  if [[ -z "$candidate" ]]; then
    return 1
  fi
  if [[ "$candidate" == *"/"* ]]; then
    if [[ -x "$candidate" && ! -d "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
    return 1
  fi
  local found
  found="$(command -v "$candidate" 2>/dev/null || true)"
  if [[ -n "$found" && -x "$found" && ! -d "$found" ]]; then
    printf '%s' "$found"
    return 0
  fi
  if [[ -x "/home/dev/.local/bin/${candidate}" && ! -d "/home/dev/.local/bin/${candidate}" ]]; then
    printf '%s' "/home/dev/.local/bin/${candidate}"
    return 0
  fi
  return 1
}

extract_desktop_exec_bin() {
  local desktop_file="$1"
  [[ -f "$desktop_file" ]] || return 1
  local exec_line first_tok
  exec_line="$(awk -F= '$1=="Exec" {sub(/^[^=]*=/, ""); print; exit}' "$desktop_file" || true)"
  [[ -n "$exec_line" ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    first_tok="$(python3 -c '
import os, shlex, sys
def pick_cmd(raw):
    try:
        toks = shlex.split(raw)
    except Exception:
        toks = raw.split()
    i = 0
    if i < len(toks) and os.path.basename(toks[i]) == "env":
        i += 1
    while i < len(toks) and "=" in toks[i] and not toks[i].startswith("/"):
        i += 1
    if i >= len(toks):
        return ""
    cmd = toks[i]
    base = os.path.basename(cmd)
    if base in ("sh", "bash", "dash", "zsh") and i + 2 < len(toks) and toks[i + 1] in ("-c", "-lc"):
        inner = pick_cmd(toks[i + 2])
        if inner:
            return inner
    return cmd
res = pick_cmd(sys.argv[1])
if res and os.path.basename(res) not in ("sh", "bash", "dash", "zsh", "env"):
    print(res)
' "$exec_line" 2>/dev/null || true)"
  else
    first_tok="$(awk '{
      i = 1
      if ($i == "env") i++
      while (i <= NF && $i ~ /^[A-Za-z_][A-Za-z0-9_]*=/) i++
      if (i <= NF) {
        gsub(/^"|"$/, "", $i)
        print $i
      }
    }' <<< "$exec_line")"
    case "$(basename "${first_tok:-}")" in
      sh|bash|dash|zsh|env|"") first_tok="" ;;
    esac
  fi
  [[ -n "$first_tok" ]] || return 1
  resolve_bin_path "$first_tok"
}

is_ignored_opt_subpath() {
  local path="$1"
  case "$path" in
    */lib/*|*/lib64/*|*/jre/*|*/jbr/*|*/plugins/*|*/resources/*|*/locales/*|*/node_modules/*|*/share/*|*/doc/*)
      return 0
      ;;
  esac
  return 1
}

snapshot_bin_candidates() {
  local out_file="$1"
  {
    local d
    for d in /home/dev/.local/bin /usr/local/bin /usr/bin; do
      [[ -d "$d" ]] || continue
      find "$d" -maxdepth 1 \( -type f -o -type l \) 2>/dev/null || true
    done
    if [[ -d "$OPT_ROOT" ]]; then
      find "$OPT_ROOT" -mindepth 2 -maxdepth 4 \( -type f -o -type l \) -perm /111 2>/dev/null \
        | grep -Ev '/(lib|lib64|jre|jbr|plugins|resources|locales|node_modules|share|doc)/' || true
    fi
  } | sort -u > "$out_file"
}

snapshot_desktop_files() {
  local out_file="$1"
  {
    local d
    for d in /home/dev/.local/share/applications /usr/share/applications /usr/local/share/applications; do
      [[ -d "$d" ]] || continue
      find "$d" -maxdepth 1 -name '*.desktop' 2>/dev/null || true
    done
  } | sort -u > "$out_file"
}

apt_update_resilient() {
  echo "[devinfra-app] Updating APT package lists..."
  if ! DEBIAN_FRONTEND=noninteractive apt-get update -y \
      -o Acquire::Retries=1 \
      -o Acquire::http::Timeout=15 \
      -o Acquire::https::Timeout=15; then
    echo "WARN: apt-get update reported a mirror error (e.g. third-party repo timeout); continuing with cached package lists." >&2
  fi
}

is_helper_bin_name() {
  local base="$1"
  case "$base" in
    fsnotifier|fsnotifier-*|format.sh|inspect.sh|ltedit.sh|remote-dev-server.sh|game-tools.sh|profiler.sh|repair|uninstall|uninstall.*|chrome-sandbox|chrome_crashpad_handler|xdg-*|*.so|*.so.*|*.jar|*.py|*.txt|*.vmoptions|*.properties|*.png|*.svg|*.ico|*.xml|*.json|*.cfg)
      return 0
      ;;
  esac
  return 1
}

list_package_candidate_bins() {
  local pkg_name="$1"
  local new_bins_list="${2:-}"
  {
    local candidate
    while IFS= read -r candidate; do
      [[ -n "$candidate" ]] || continue
      if [[ -x "$candidate" && ! -d "$candidate" ]]; then
        if [[ "$candidate" == "${OPT_ROOT}/"* ]] && is_ignored_opt_subpath "$candidate"; then
          continue
        fi
        if is_helper_bin_name "$(basename "$candidate")"; then
          continue
        fi
        printf '%s\n' "$candidate"
      fi
    done < <(dpkg -L "$pkg_name" 2>/dev/null | grep -E "^(/usr(/local)?/bin/[^/]+|${OPT_ROOT}/([^/]+/){1,3}[^/]+)$" || true)
    if [[ -n "$new_bins_list" && -f "$new_bins_list" ]]; then
      while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        if [[ -x "$candidate" && ! -d "$candidate" ]]; then
          if [[ "$candidate" == "${OPT_ROOT}/"* ]] && is_ignored_opt_subpath "$candidate"; then
            continue
          fi
          if is_helper_bin_name "$(basename "$candidate")"; then
            continue
          fi
          printf '%s\n' "$candidate"
        fi
      done < "$new_bins_list"
    fi
  } | sort -u
}

prompt_fallback_bin() {
  local alias_name="$1"
  local pkg_name="$2"
  local new_bins_list="${3:-}"
  local -a cands=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && cands+=("$line")
  done < <(list_package_candidate_bins "$pkg_name" "$new_bins_list" | head -n 25 || true)

  echo "WARN: Package '${pkg_name}' installed, but could not auto-detect a single GUI binary." >&2
  if [[ ${#cands[@]} -gt 0 ]]; then
    echo "Candidate binaries found:" >&2
    local idx=1
    for line in "${cands[@]}"; do
      printf '  %2d) %s\n' "$idx" "$line" >&2
      idx=$((idx + 1))
    done
  else
    echo "No candidate binaries were found under /usr/bin, /usr/local/bin, or /opt." >&2
  fi

  if [[ -t 0 ]]; then
    local pick="" resolved=""
    read -r -p "Enter candidate number or full path to register (or Enter to skip): " pick
    if [[ -n "$pick" ]]; then
      if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#cands[@]} )); then
        pick="${cands[$((pick - 1))]}"
      fi
      if resolved="$(resolve_bin_path "$pick")"; then
        printf '%s' "$resolved"
        return 0
      fi
      echo "ERROR: Selected binary '${pick}' was not found or is not executable." >&2
    fi
  fi

  echo "Register manually with: sudo /usr/local/sbin/devinfra-app-install.sh register ${alias_name} --bin /path/to/binary" >&2
  return 1
}

detect_bin_from_package() {
  local alias_name="$1"
  local pkg_name="$2"
  local new_desk_list="${3:-}"
  local new_bins_list="${4:-}"
  local resolved=""

  # 1. Exact alias or package binary in PATH
  if resolved="$(resolve_bin_path "$alias_name")"; then
    printf '%s' "$resolved"
    return 0
  fi
  if resolved="$(resolve_bin_path "$pkg_name")"; then
    printf '%s' "$resolved"
    return 0
  fi

  # 2. Parse Exec= from .desktop entries shipped by this package or created in postinst
  local desktop_file
  while IFS= read -r desktop_file; do
    if resolved="$(extract_desktop_exec_bin "$desktop_file")"; then
      printf '%s' "$resolved"
      return 0
    fi
  done < <(dpkg -L "$pkg_name" 2>/dev/null | grep -E "^(/usr(/local)?/share/applications|${OPT_ROOT})/.*\.desktop$" || true)

  if [[ -n "$new_desk_list" && -f "$new_desk_list" ]]; then
    while IFS= read -r desktop_file; do
      [[ -n "$desktop_file" ]] || continue
      if resolved="$(extract_desktop_exec_bin "$desktop_file")"; then
        printf '%s' "$resolved"
        return 0
      fi
    done < "$new_desk_list"
  fi

  # 3. Fallback: first executable installed under /usr/bin or /usr/local/bin
  local bin_candidate
  while IFS= read -r bin_candidate; do
    if [[ -x "$bin_candidate" && ! -d "$bin_candidate" ]]; then
      printf '%s' "$bin_candidate"
      return 0
    fi
  done < <(dpkg -L "$pkg_name" 2>/dev/null | grep -E '^/usr(/local)?/bin/[^/]+$' || true)

  # 4. Fallback for /opt packages (depth 1..3, both dpkg -L and postinst-extracted files)
  local -a opt_bins=()
  local -a opt_root_bins=()
  local base
  while IFS= read -r bin_candidate; do
    [[ -n "$bin_candidate" ]] || continue
    if [[ -x "$bin_candidate" && ! -d "$bin_candidate" ]]; then
      if is_ignored_opt_subpath "$bin_candidate"; then
        continue
      fi
      base="$(basename "$bin_candidate")"
      if is_helper_bin_name "$base"; then
        continue
      fi
      if [[ "$bin_candidate" == "${OPT_ROOT}/"*/bin/* ]]; then
        opt_bins+=("$bin_candidate")
      else
        opt_root_bins+=("$bin_candidate")
      fi
    fi
  done < <(
    {
      dpkg -L "$pkg_name" 2>/dev/null | grep -E "^${OPT_ROOT}/([^/]+/){1,3}[^/]+$" || true
      if [[ -n "$new_bins_list" && -f "$new_bins_list" ]]; then
        grep -E "^${OPT_ROOT}/([^/]+/){1,3}[^/]+$" "$new_bins_list" || true
      fi
    } | sort -u
  )

  local p
  # 4a. Exact alias/package launcher match in /opt
  for p in "${opt_bins[@]}" "${opt_root_bins[@]}"; do
    base="$(basename "$p")"
    if [[ "$base" == "$alias_name" || "$base" == "${alias_name}.sh" || "$base" == "$pkg_name" || "$base" == "${pkg_name}.sh" ]]; then
      printf '%s' "$p"
      return 0
    fi
  done

  # 4b. Well-known IDE/GUI launchers under /opt (prefer native binary before .sh)
  local known
  for known in studio studio.sh idea idea.sh pycharm pycharm.sh clion clion.sh goland goland.sh webstorm webstorm.sh datagrip datagrip.sh rider rider.sh code dbeaver google-chrome microsoft-edge brave-browser discord telegram-desktop; do
    for p in "${opt_bins[@]}" "${opt_root_bins[@]}"; do
      if [[ "$(basename "$p")" == "$known" ]]; then
        printf '%s' "$p"
        return 0
      fi
    done
  done

  # 4c. First non-helper executable in /opt/<app>/bin/, then /opt/<app>/
  if [[ ${#opt_bins[@]} -gt 0 ]]; then
    printf '%s' "${opt_bins[0]}"
    return 0
  fi
  if [[ ${#opt_root_bins[@]} -gt 0 ]]; then
    printf '%s' "${opt_root_bins[0]}"
    return 0
  fi

  return 1
}

check_dev_can_execute() {
  local bin_path="$1"
  if id -u dev >/dev/null 2>&1; then
    if ! runuser -u dev -- test -x "$bin_path" 2>/dev/null; then
      echo "WARN: Unprivileged user 'dev' cannot execute '${bin_path}' (check permissions, e.g. chmod a+rx)." >&2
    fi
  fi
}

write_preset() {
  local alias_name="$1"
  local bin_path="$2"
  local args_val="$3"
  local source_val="$4"

  validate_single_line "BIN" "$bin_path"
  validate_single_line "ARGS" "$args_val"
  validate_single_line "SOURCE" "$source_val"

  install -d -m 0755 "$APPS_DIR"
  local conf_file="${APPS_DIR}/${alias_name}.conf"
  local now_utc
  now_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  cat >"$conf_file" <<EOF
# Managed by devinfra-app-install.sh
BIN=${bin_path}
ARGS=${args_val}
SOURCE=${source_val}
INSTALLED_AT=${now_utc}
EOF
  chmod 0644 "$conf_file"
  check_dev_can_execute "$bin_path"

  echo ""
  echo "OK: Registered GUI app '${alias_name}' -> ${conf_file}"
  echo "    BIN:    ${bin_path}"
  if [[ -n "$args_val" ]]; then
    echo "    ARGS:   ${args_val}"
  fi
  echo "    SOURCE: ${source_val}"
  echo ""
  echo "Launch from Windows PowerShell:"
  echo "  .\\app-ctl.ps1 apps"
  echo "  .\\app-ctl.ps1 run ${alias_name}"
  echo "  .\\app-ctl.ps1 run ${alias_name} -NoAttach   # if another Xpra window is already open"
}

cmd_apt() {
  require_root
  local alias_name="${1:-}"
  shift || true
  if [[ -z "$alias_name" ]]; then
    echo "ERROR: Missing <alias>. Usage: sudo devinfra-app-install.sh apt <alias> [apt-package] [--bin ...] [--args \"...\"] [--electron]" >&2
    exit 2
  fi
  validate_alias "$alias_name"

  local pkg_name="$alias_name"
  if [[ $# -gt 0 && "$1" != --* ]]; then
    pkg_name="$1"
    shift
  fi
  validate_pkg_name "$pkg_name"

  local bin_override=""
  local args_val=""
  local electron_mode=0
  local no_recommends=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bin)
        bin_override="${2:-}"
        shift 2
        ;;
      --args)
        args_val="${2:-}"
        shift 2
        ;;
      --electron)
        electron_mode=1
        shift
        ;;
      --no-recommends)
        no_recommends=1
        shift
        ;;
      *)
        echo "ERROR: Unknown option '$1'." >&2
        exit 2
        ;;
    esac
  done

  if [[ "$electron_mode" -eq 1 ]]; then
    args_val="$(append_electron_flags "$args_val")"
  fi

  load_proxy_env
  apt_update_resilient

  local -a apt_flags=(-y)
  if [[ "$no_recommends" -eq 1 ]]; then
    apt_flags+=(--no-install-recommends)
  fi

  SNAP_DIR="$(mktemp -d /tmp/devinfra-app-snap.XXXXXX)"
  local before_desk="${SNAP_DIR}/desk.before"
  local after_desk="${SNAP_DIR}/desk.after"
  local new_desk="${SNAP_DIR}/desk.new"
  local before_bins="${SNAP_DIR}/bins.before"
  local after_bins="${SNAP_DIR}/bins.after"
  local new_bins="${SNAP_DIR}/bins.new"
  snapshot_desktop_files "$before_desk"
  snapshot_bin_candidates "$before_bins"

  echo "[devinfra-app] Installing APT package '${pkg_name}'..."
  DEBIAN_FRONTEND=noninteractive apt-get install "${apt_flags[@]}" "$pkg_name"

  snapshot_desktop_files "$after_desk"
  snapshot_bin_candidates "$after_bins"
  comm -13 "$before_desk" "$after_desk" > "$new_desk" 2>/dev/null || true
  comm -13 "$before_bins" "$after_bins" > "$new_bins" 2>/dev/null || true

  local resolved_bin=""
  if [[ -n "$bin_override" ]]; then
    if ! resolved_bin="$(resolve_bin_path "$bin_override")"; then
      echo "ERROR: Specified --bin '${bin_override}' was not found or is not executable." >&2
      exit 1
    fi
  else
    if ! resolved_bin="$(detect_bin_from_package "$alias_name" "$pkg_name" "$new_desk" "$new_bins")"; then
      if ! resolved_bin="$(prompt_fallback_bin "$alias_name" "$pkg_name" "$new_bins")"; then
        exit 1
      fi
    fi
  fi

  write_preset "$alias_name" "$resolved_bin" "$args_val" "apt:${pkg_name}"
}

cmd_deb() {
  require_root
  local alias_name="${1:-}"
  local source_ref="${2:-}"
  shift 2 || true
  if [[ -z "$alias_name" || -z "$source_ref" ]]; then
    echo "ERROR: Usage: sudo devinfra-app-install.sh deb <alias> <local.deb|https://url> [--bin ...] [--args \"...\"] [--electron]" >&2
    exit 2
  fi
  validate_alias "$alias_name"

  local bin_override=""
  local args_val=""
  local electron_mode=0
  local allow_http=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bin)
        bin_override="${2:-}"
        shift 2
        ;;
      --args)
        args_val="${2:-}"
        shift 2
        ;;
      --electron)
        electron_mode=1
        shift
        ;;
      --allow-http)
        allow_http=1
        shift
        ;;
      *)
        echo "ERROR: Unknown option '$1'." >&2
        exit 2
        ;;
    esac
  done

  if [[ "$electron_mode" -eq 1 ]]; then
    args_val="$(append_electron_flags "$args_val")"
  fi

  load_proxy_env
  local deb_path=""
  if [[ "$source_ref" == https://* || "$source_ref" == http://* ]]; then
    if [[ "$source_ref" == http://* && "$allow_http" -ne 1 ]]; then
      echo "ERROR: Refusing insecure http:// download. Use https:// or pass --allow-http explicitly." >&2
      exit 2
    fi
    TMP_DIR="$(mktemp -d /tmp/devinfra-app-deb.XXXXXX)"
    chmod 0755 "$TMP_DIR"
    deb_path="${TMP_DIR}/${alias_name}.deb"
    echo "[devinfra-app] Downloading .deb from ${source_ref}..."
    curl -fL --connect-timeout 20 --max-time 600 -o "$deb_path" "$source_ref"
    chmod 0644 "$deb_path"
  else
    deb_path="$(realpath -e "$source_ref" 2>/dev/null || true)"
    if [[ -z "$deb_path" || ! -f "$deb_path" ]]; then
      echo "ERROR: Local .deb file not found: '${source_ref}'." >&2
      exit 1
    fi
  fi

  local pkg_name
  pkg_name="$(dpkg-deb -f "$deb_path" Package 2>/dev/null || true)"
  if [[ -z "$pkg_name" ]]; then
    echo "ERROR: File '${deb_path}' is not a valid Debian (.deb) package." >&2
    exit 1
  fi
  validate_pkg_name "$pkg_name"

  SNAP_DIR="$(mktemp -d /tmp/devinfra-app-snap.XXXXXX)"
  local before_desk="${SNAP_DIR}/desk.before"
  local after_desk="${SNAP_DIR}/desk.after"
  local new_desk="${SNAP_DIR}/desk.new"
  local before_bins="${SNAP_DIR}/bins.before"
  local after_bins="${SNAP_DIR}/bins.after"
  local new_bins="${SNAP_DIR}/bins.new"
  snapshot_desktop_files "$before_desk"
  snapshot_bin_candidates "$before_bins"

  echo "[devinfra-app] Installing .deb package '${pkg_name}' with APT dependency resolution..."
  apt_update_resilient
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb_path"

  snapshot_desktop_files "$after_desk"
  snapshot_bin_candidates "$after_bins"
  comm -13 "$before_desk" "$after_desk" > "$new_desk" 2>/dev/null || true
  comm -13 "$before_bins" "$after_bins" > "$new_bins" 2>/dev/null || true

  local resolved_bin=""
  if [[ -n "$bin_override" ]]; then
    if ! resolved_bin="$(resolve_bin_path "$bin_override")"; then
      echo "ERROR: Specified --bin '${bin_override}' was not found or is not executable." >&2
      exit 1
    fi
  else
    if ! resolved_bin="$(detect_bin_from_package "$alias_name" "$pkg_name" "$new_desk" "$new_bins")"; then
      if ! resolved_bin="$(prompt_fallback_bin "$alias_name" "$pkg_name" "$new_bins")"; then
        exit 1
      fi
    fi
  fi

  write_preset "$alias_name" "$resolved_bin" "$args_val" "deb:${pkg_name}"
}

cmd_script() {
  require_root
  local alias_name="${1:-}"
  local source_ref="${2:-}"
  shift 2 || true
  if [[ -z "$alias_name" || -z "$source_ref" ]]; then
    echo "ERROR: Usage: sudo devinfra-app-install.sh script <alias> <https://url|local.sh> [--as-root|--as-dev] [--shell sh|bash] [--bin ...] [--args \"...\"] [--electron] [--yes] [-- <installer-args...>]" >&2
    exit 2
  fi
  validate_alias "$alias_name"

  local bin_override=""
  local args_val=""
  local electron_mode=0
  local run_as_dev=1
  local shell_override=""
  local auto_yes=0
  local allow_http=0
  local -a installer_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --as-dev)
        run_as_dev=1
        shift
        ;;
      --as-root)
        run_as_dev=0
        shift
        ;;
      --shell)
        shell_override="${2:-}"
        shift 2
        ;;
      --bin)
        bin_override="${2:-}"
        shift 2
        ;;
      --args)
        args_val="${2:-}"
        shift 2
        ;;
      --electron)
        electron_mode=1
        shift
        ;;
      --yes|-y)
        auto_yes=1
        shift
        ;;
      --allow-http)
        allow_http=1
        shift
        ;;
      --)
        shift
        installer_args=("$@")
        break
        ;;
      *)
        echo "ERROR: Unknown option '$1'." >&2
        exit 2
        ;;
    esac
  done

  if [[ -n "$shell_override" && "$shell_override" != "sh" && "$shell_override" != "bash" ]]; then
    echo "ERROR: --shell must be 'sh' or 'bash'." >&2
    exit 2
  fi
  if [[ "$electron_mode" -eq 1 ]]; then
    args_val="$(append_electron_flags "$args_val")"
  fi

  load_proxy_env
  TMP_DIR="$(mktemp -d /tmp/devinfra-app-script.XXXXXX)"
  chmod 0755 "$TMP_DIR"
  local script_path="${TMP_DIR}/installer.sh"
  local source_label="script:local"

  if [[ "$source_ref" == https://* || "$source_ref" == http://* ]]; then
    if [[ "$source_ref" == http://* && "$allow_http" -ne 1 ]]; then
      echo "ERROR: Refusing insecure http:// installer script. Use https:// or pass --allow-http explicitly." >&2
      exit 2
    fi
    source_label="script:${source_ref}"
    echo "[devinfra-app] Downloading installer script from ${source_ref}..."
    curl -fsSL --connect-timeout 20 --max-time 180 -o "$script_path" "$source_ref"
  else
    local local_src
    local_src="$(realpath -e "$source_ref" 2>/dev/null || true)"
    if [[ -z "$local_src" || ! -f "$local_src" ]]; then
      echo "ERROR: Local installer script not found: '${source_ref}'." >&2
      exit 1
    fi
    cp "$local_src" "$script_path"
    source_label="script:$(basename "$local_src")"
  fi
  chmod 0644 "$script_path"

  local script_sha script_lines script_interp
  script_sha="$(sha256sum "$script_path" | awk '{print $1}')"
  script_lines="$(wc -l < "$script_path")"
  if [[ -n "$shell_override" ]]; then
    script_interp="$shell_override"
  else
    local first_line
    first_line="$(head -n 1 "$script_path" || true)"
    if [[ "$first_line" == *"bash"* ]]; then
      script_interp="bash"
    else
      script_interp="sh"
    fi
  fi

  echo "[devinfra-app] Downloaded installer script:"
  echo "  File:        ${script_path} (${script_lines} lines)"
  echo "  SHA256:      ${script_sha}"
  echo "  Interpreter: ${script_interp}"
  echo "  Run as user: $([[ "$run_as_dev" -eq 1 ]] && echo 'dev (unprivileged)' || echo 'root')"

  if [[ "$auto_yes" -ne 1 ]]; then
    echo "--- Preview (first 20 lines) ---"
    head -n 20 "$script_path"
    echo "--------------------------------"
    local ans=""
    while true; do
      read -r -p "Run this installer? [y]es / [v]iew full / [n]o: " ans
      case "$ans" in
        y|Y|yes|YES) break ;;
        v|V)
          ${PAGER:-less} "$script_path" || cat "$script_path"
          ;;
        n|N|no|NO|"")
          echo "Aborted by user."
          exit 0
          ;;
      esac
    done
  fi

  local before_bins="${TMP_DIR}/bins.before"
  local after_bins="${TMP_DIR}/bins.after"
  local before_desk="${TMP_DIR}/desk.before"
  local after_desk="${TMP_DIR}/desk.after"
  snapshot_bin_candidates "$before_bins"
  snapshot_desktop_files "$before_desk"

  echo "[devinfra-app] Running installer script..."
  if [[ "$run_as_dev" -eq 1 ]]; then
    if ! id -u dev >/dev/null 2>&1; then
      echo "ERROR: User 'dev' does not exist on this host." >&2
      exit 1
    fi
    local dev_home
    dev_home="$(getent passwd dev | cut -d: -f6)"
    dev_home="${dev_home:-/home/dev}"
    if [[ ${#installer_args[@]} -gt 0 ]]; then
      runuser -u dev -- env \
        HOME="$dev_home" \
        USER="dev" \
        LOGNAME="dev" \
        PATH="${dev_home}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        "$script_interp" "$script_path" "${installer_args[@]}"
    else
      runuser -u dev -- env \
        HOME="$dev_home" \
        USER="dev" \
        LOGNAME="dev" \
        PATH="${dev_home}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        "$script_interp" "$script_path"
    fi
  else
    if [[ ${#installer_args[@]} -gt 0 ]]; then
      "$script_interp" "$script_path" "${installer_args[@]}"
    else
      "$script_interp" "$script_path"
    fi
  fi

  snapshot_bin_candidates "$after_bins"
  snapshot_desktop_files "$after_desk"

  local resolved_bin=""
  if [[ -n "$bin_override" ]]; then
    if ! resolved_bin="$(resolve_bin_path "$bin_override")"; then
      echo "ERROR: Specified --bin '${bin_override}' was not found or is not executable after installer finished." >&2
      exit 1
    fi
  else
    # 1. Try newly added .desktop entries first
    local new_desk
    while IFS= read -r new_desk; do
      if resolved_bin="$(extract_desktop_exec_bin "$new_desk")"; then
        break
      fi
    done < <(comm -13 "$before_desk" "$after_desk" || true)

    # 2. Try exact alias in PATH or /home/dev/.local/bin
    if [[ -z "$resolved_bin" ]]; then
      resolved_bin="$(resolve_bin_path "$alias_name" || true)"
    fi

    # 3. Try newly created executables in bin directories
    if [[ -z "$resolved_bin" ]]; then
      local new_bin
      while IFS= read -r new_bin; do
        if [[ -x "$new_bin" && ! -d "$new_bin" ]]; then
          resolved_bin="$new_bin"
          break
        fi
      done < <(comm -13 "$before_bins" "$after_bins" || true)
    fi

    if [[ -z "$resolved_bin" ]]; then
      echo "ERROR: Installer finished, but could not auto-detect the new GUI binary." >&2
      echo "Register it manually once you know its path:" >&2
      echo "  sudo devinfra-app-install.sh register ${alias_name} --bin /path/to/binary" >&2
      exit 1
    fi
  fi

  write_preset "$alias_name" "$resolved_bin" "$args_val" "$source_label"
}

cmd_register() {
  require_root
  local alias_name="${1:-}"
  shift || true
  if [[ -z "$alias_name" ]]; then
    echo "ERROR: Usage: sudo devinfra-app-install.sh register <alias> --bin <cmd|/path> [--args \"...\"] [--electron]" >&2
    exit 2
  fi
  validate_alias "$alias_name"

  local bin_override=""
  local args_val=""
  local source_label="manual"
  local electron_mode=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bin)
        bin_override="${2:-}"
        shift 2
        ;;
      --args)
        args_val="${2:-}"
        shift 2
        ;;
      --source)
        source_label="${2:-manual}"
        shift 2
        ;;
      --electron)
        electron_mode=1
        shift
        ;;
      *)
        echo "ERROR: Unknown option '$1'." >&2
        exit 2
        ;;
    esac
  done

  if [[ -z "$bin_override" ]]; then
    echo "ERROR: --bin <cmd|/path> is required for 'register'." >&2
    exit 2
  fi
  if [[ "$electron_mode" -eq 1 ]]; then
    args_val="$(append_electron_flags "$args_val")"
  fi

  local resolved_bin=""
  if ! resolved_bin="$(resolve_bin_path "$bin_override")"; then
    echo "ERROR: Binary '${bin_override}' was not found or is not executable." >&2
    exit 1
  fi

  write_preset "$alias_name" "$resolved_bin" "$args_val" "$source_label"
}

cmd_remove() {
  require_root
  local alias_name="${1:-}"
  shift || true
  if [[ -z "$alias_name" ]]; then
    echo "ERROR: Usage: sudo devinfra-app-install.sh remove <alias> [--purge]" >&2
    exit 2
  fi
  validate_alias "$alias_name"

  local purge=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --purge)
        purge=1
        shift
        ;;
      *)
        echo "ERROR: Unknown option '$1'." >&2
        exit 2
        ;;
    esac
  done

  local conf_file="${APPS_DIR}/${alias_name}.conf"
  if [[ ! -f "$conf_file" ]]; then
    echo "ERROR: App alias '${alias_name}' is not registered in ${APPS_DIR}." >&2
    exit 1
  fi

  local source_val
  source_val="$(awk -F= '$1=="SOURCE" {sub(/^[^=]*=/, ""); print; exit}' "$conf_file" || true)"

  rm -f "$conf_file"
  echo "OK: Removed registry entry ${conf_file}."

  if [[ "$purge" -eq 1 ]]; then
    if [[ "$source_val" == apt:* || "$source_val" == deb:* ]]; then
      local pkg_name="${source_val#*:}"
      validate_pkg_name "$pkg_name"
      echo "[devinfra-app] Removing package '${pkg_name}' via APT..."
      DEBIAN_FRONTEND=noninteractive apt-get remove -y "$pkg_name"
    else
      echo "INFO: --purge skipped package uninstall because SOURCE='${source_val}' is not an APT/DEB package."
    fi
  fi
}

print_preset_row() {
  local scope="$1"
  local file="$2"
  local alias_name bin_val args_val source_val status_val
  alias_name="$(basename "$file" .conf)"
  bin_val="$(awk -F= '$1=="BIN" {sub(/^[^=]*=/, ""); print; exit}' "$file" || true)"
  args_val="$(awk -F= '$1=="ARGS" {sub(/^[^=]*=/, ""); print; exit}' "$file" || true)"
  source_val="$(awk -F= '$1=="SOURCE" {sub(/^[^=]*=/, ""); print; exit}' "$file" || true)"
  if [[ -n "$bin_val" ]] && resolve_bin_path "$bin_val" >/dev/null 2>&1; then
    status_val="OK"
  else
    status_val="MISSING"
  fi
  printf '%-18s %-8s %-7s %-34s %-18s %s\n' \
    "$alias_name" "$scope" "$status_val" "${bin_val:-?}" "${source_val:-manual}" "${args_val:--}"
}

cmd_list() {
  printf '%-18s %-8s %-7s %-34s %-18s %s\n' "ALIAS" "SCOPE" "STATUS" "BINARY" "SOURCE" "ARGS"
  printf '%-18s %-8s %-7s %-34s %-18s %s\n' "------------------" "--------" "-------" "----------------------------------" "------------------" "----"

  local wf_bin="MISSING"
  local wf_status="MISSING"
  local c
  for c in /opt/waterfox/waterfox /usr/bin/waterfox /usr/local/bin/waterfox; do
    if [[ -x "$c" ]]; then
      wf_bin="$c"
      wf_status="OK"
      break
    fi
  done
  printf '%-18s %-8s %-7s %-34s %-18s %s\n' "waterfox" "builtin" "$wf_status" "$wf_bin" "builtin" "--new-instance"

  local xterm_bin xterm_status
  xterm_bin="$(command -v xterm 2>/dev/null || echo "MISSING")"
  xterm_status="MISSING"
  [[ -x "$xterm_bin" ]] && xterm_status="OK"
  printf '%-18s %-8s %-7s %-34s %-18s %s\n' "terminal" "builtin" "$xterm_status" "$xterm_bin" "builtin" "-"

  local f
  shopt -s nullglob
  if [[ -d "$APPS_DIR" ]]; then
    for f in "${APPS_DIR}"/*.conf; do
      print_preset_row "system" "$f"
    done
  fi
  if [[ -d "$DEV_APPS_DIR" ]]; then
    for f in "${DEV_APPS_DIR}"/*.conf; do
      print_preset_row "dev" "$f"
    done
  fi
  shopt -u nullglob
}

cmd_wizard() {
  require_root
  echo "=== developer-infra GUI App Installer Wizard ==="
  echo "Choose installation method:"
  echo "  1) APT package (e.g. meld, gimp, telegram-desktop, vlc, geany)"
  echo "  2) Local .deb file or HTTPS .deb URL (e.g. VS Code, Obsidian, DBeaver)"
  echo "  3) Register an already-installed binary (e.g. /opt/app/bin or AppImage)"
  echo "  4) Installer script URL / local .sh (safe alternative to 'curl https://... | sh')"
  read -r -p "Select [1/2/3/4]: " mode_choice

  local alias_name pkg_or_src bin_override args_val electron_ans as_dev_ans
  read -r -p "Short alias for app-ctl (e.g. meld, telegram, vscode): " alias_name
  validate_alias "$alias_name"

  local -a extra_flags=()
  case "$mode_choice" in
    1)
      read -r -p "APT package name [Enter for '${alias_name}']: " pkg_or_src
      pkg_or_src="${pkg_or_src:-$alias_name}"
      read -r -p "Override binary path/name [Enter for auto-detect]: " bin_override
      read -r -p "Is this an Electron/Chromium app (add --disable-gpu)? [y/N]: " electron_ans
      read -r -p "Extra launch flags [Enter for none]: " args_val
      [[ -n "$bin_override" ]] && extra_flags+=(--bin "$bin_override")
      [[ "$electron_ans" =~ ^[Yy]$ ]] && extra_flags+=(--electron)
      [[ -n "$args_val" ]] && extra_flags+=(--args "$args_val")
      cmd_apt "$alias_name" "$pkg_or_src" "${extra_flags[@]}"
      ;;
    2)
      read -r -p "Path to local .deb or https:// URL: " pkg_or_src
      read -r -p "Override binary path/name [Enter for auto-detect]: " bin_override
      read -r -p "Is this an Electron/Chromium app (add --disable-gpu)? [y/N]: " electron_ans
      read -r -p "Extra launch flags [Enter for none]: " args_val
      [[ -n "$bin_override" ]] && extra_flags+=(--bin "$bin_override")
      [[ "$electron_ans" =~ ^[Yy]$ ]] && extra_flags+=(--electron)
      [[ -n "$args_val" ]] && extra_flags+=(--args "$args_val")
      cmd_deb "$alias_name" "$pkg_or_src" "${extra_flags[@]}"
      ;;
    3)
      read -r -p "Full path or command name of executable binary: " bin_override
      read -r -p "Is this an Electron/Chromium app (add --disable-gpu)? [y/N]: " electron_ans
      read -r -p "Extra launch flags [Enter for none]: " args_val
      extra_flags+=(--bin "$bin_override")
      [[ "$electron_ans" =~ ^[Yy]$ ]] && extra_flags+=(--electron)
      [[ -n "$args_val" ]] && extra_flags+=(--args "$args_val")
      cmd_register "$alias_name" "${extra_flags[@]}"
      ;;
    4)
      read -r -p "Installer script https:// URL (or local .sh path): " pkg_or_src
      read -r -p "Run installer as unprivileged 'dev' (recommended for ~/.local installers)? [Y/n]: " as_dev_ans
      read -r -p "Override binary path/name [Enter for auto-detect]: " bin_override
      read -r -p "Is this an Electron/Chromium app (add --disable-gpu)? [y/N]: " electron_ans
      read -r -p "Extra launch flags [Enter for none]: " args_val
      if [[ "$as_dev_ans" =~ ^[Nn]$ ]]; then
        extra_flags+=(--as-root)
      else
        extra_flags+=(--as-dev)
      fi
      [[ -n "$bin_override" ]] && extra_flags+=(--bin "$bin_override")
      [[ "$electron_ans" =~ ^[Yy]$ ]] && extra_flags+=(--electron)
      [[ -n "$args_val" ]] && extra_flags+=(--args "$args_val")
      cmd_script "$alias_name" "$pkg_or_src" "${extra_flags[@]}"
      ;;
    *)
      echo "ERROR: Invalid choice '${mode_choice}'." >&2
      exit 2
      ;;
  esac
}

subcmd="${1:-}"
shift || true
case "$subcmd" in
  apt)      cmd_apt "$@" ;;
  deb)      cmd_deb "$@" ;;
  script)   cmd_script "$@" ;;
  register) cmd_register "$@" ;;
  remove)   cmd_remove "$@" ;;
  list)     cmd_list ;;
  wizard)   cmd_wizard ;;
  -h|--help|"")
    usage
    [[ -n "$subcmd" ]] || exit 2
    ;;
  *)
    echo "ERROR: Unknown subcommand '${subcmd}'." >&2
    usage >&2
    exit 2
    ;;
esac
