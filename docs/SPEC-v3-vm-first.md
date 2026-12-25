# `developer-infra` v3.0 — VM-First Target Specification

- **Version:** 3.0 (Stage 1 `lite` Spec — synced 2026-12-22)
- **Status:** Implemented & `V3` Verified (Stage 1 `lite` VM; hardening tracked in `PROJECT-PASSPORT.md`)
- **Project Passport & ADR References:** [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md) · [`docs/ADR-001-hyperv-vm-first.md`](./ADR-001-hyperv-vm-first.md)
- **Companion Repository:** `ubuntu-vpn` (cloned from GitHub at provisioning/setup time; never vendored inside `developer-infra`)

---

## 1. System Overview & Scope

`developer-infra` v3.0 provides a reproducible, hardware-isolated Linux environment running as a **headless Type-1 Hyper-V Generation 2 Ubuntu 24.04 Cloud VM** on Windows 11 Pro. Instead of booting a heavyweight desktop environment, the VM stays minimal (~250 MB idle RAM) and projects individual GUI applications (starting with **Waterfox**) onto the Windows 11 desktop over a hardened **Xpra 6.x + OpenSSH** tunnel, with all internet egress forced through **`ubuntu-vpn`** and local LAN access blocked by an independent firewall guard.

### Delivery Stages
- **Stage 1 (`lite` VM — Implemented & Active):**
  1. Host Preflight & one-time `Hyper-V Administrators` enrollment.
  2. Reproducible Headless Ubuntu 24.04 Cloud VM (`vhdx` + `seed.iso` via `IMAPI2FS` + `COM1` serial console).
  3. Hardened `Xpra 6.x` seamless window transport + guest `app-ctl` + self-service GUI app installer (`devinfra-app-install.sh`) + SHA256-verified **Waterfox** with enterprise privacy policies.
  4. Companion **`ubuntu-vpn`** clone/install + independent **`DEVINFRA_VM_LAN_GUARD`** (`mangle`) + exit-node timezone sync + `file-ctl.ps1` host↔VM transfer wizard + `diag-env.ps1`.
- **Stage 2 (`full` VM — Superseded by `PROJECT-PASSPORT.md`, to be formalized in `ADR-002`):**
  - Evolved from the early single-VM `ai`-user sketch into a Dual-VM **`vpn-gw` + `devinfra-dev`/`devinfra-surf`** topology with persistent **`data.vhdx` (`/workspace`)**, layered `L0–L3` core (`workstation-base` + `01-dev-base`), optional **`VS Code Remote-SSH` / `In-VM GUI`**, and external `L4–L5` plugin manifests. See [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md).

---

## 2. Target Topology & Data Flow

```mermaid
flowchart TB
    subgraph WinHost["Windows 11 Pro Host (Non-Admin Daily CLI)"]
        RunCLI["run-env.ps1\n(preflight/init/up/down/shell/console/snap/rollback)"]
        AppCLI["app-ctl.ps1\n(Xpra 6.x over native OpenSSH)"]
        VpnCLI["vpn-ctl.ps1\n(SSH proxy via vmadmin + TZ sync)"]
        DiagCLI["diag-env.ps1\n(Host + Guest redacted bundle)"]
        WinKeys["~/.devinfra-vm/keys/\ndev_ed25519 (0600) | vmadmin_ed25519 (0600)"]
    end

    subgraph HyperV["Hyper-V Type-1 Hypervisor (Gen2 UEFI + MicrosoftUEFICertificateAuthority)"]
        Switch["Default Switch (NAT + DHCP)\nDynamic Gateway $GW"]
        KVP["hv_kvp_daemon (Guest IP Discovery)"]
        COM1["COM1 Named Pipe\n\\\\.\\pipe\\devinfra-com1"]
        Disks["Dynamic VHDX + seed.iso (SCSI DVD, IMAPI2FS)"]
    end

    subgraph Guest["Headless Ubuntu 24.04 Cloud VM (vm/guest/ — Hypervisor-Agnostic)"]
        subgraph DevZone["Unprivileged User: dev (NO sudo)"]
            XpraSvc["xpra@100.service (:100)\nclipboard/file/url/audio/webcam/mdns=OFF"]
            AppCtl["/usr/local/bin/app-ctl\n--profile | list | stop | stop-all"]
            Waterfox["/opt/waterfox + policies.json\n(balanced | strict-rfp, DoH=OFF, WebRTC=OFF)"]
        end

        subgraph AdminZone["Admin User: vmadmin (Scoped sudo)"]
            VpnStack["ubuntu-vpn (cloned from GitHub)\nsing-box TUN + DEVINFRA_OUT kill-switch"]
            TzSync["/usr/local/sbin/sync-exit-tz.sh\ntimedatectl set-timezone"]
            Chrony["chrony + 2GB zram swap"]
        end

        LanGuard["DEVINFRA_VM_LAN_GUARD (iptables pos 1)\ndevinfra-lan-guard.service + networkd-dispatcher\nAllow: DHCP 67/68, TCP 22 <-> $GW, fwmark 0xff\nDrop: RFC1918 + 169.254.0.0/16"]
    end

    Internet(("Public Internet\n(VPN Exit IP Only)"))
    HomeLAN(("Home LAN / RFC1918\n(BLOCKED)"))

    RunCLI --> HyperV
    AppCLI -->|"OpenSSH (dev_ed25519)\nTCP 22 -> $GW"| XpraSvc
    VpnCLI -->|"OpenSSH (vmadmin_ed25519)\nTCP 22 -> $GW"| VpnStack
    VpnCLI -->|"post-select hook"| TzSync
    DiagCLI --> HyperV
    DiagCLI -->|"vmadmin SSH"| VpnStack
    XpraSvc --> AppCtl --> Waterfox
    Waterfox -->|"All Egress + DNS"| VpnStack
    VpnStack --> LanGuard
    LanGuard -->|"Encrypted VPN (fwmark 0xff)"| Switch --> Internet
    LanGuard -.-x|"DROP RFC1918"| HomeLAN
```

---

## 3. Repository Layout & Layer Decoupling

```text
developer-infra/
├── devvm.env.example                     # Non-secret 5-block VM config template (LF-only)
├── README.md                             # Step-by-step Stages 0-4 Windows 11 Pro runbook
├── run-env.ps1                           # VM lifecycle CLI (-Preflight, init, up, down, status, doctor, shell, console, snap, rollback, sync-guest, destroy)
├── app-ctl.ps1                           # Seamless GUI launcher over Xpra 6.x + native OpenSSH (+ fix-clipboard, install)
├── file-ctl.ps1                          # Interactive host <-> VM file & folder transfer CLI (wizard/pull/push/ls, Zip-Slip safe)
├── vpn-ctl.ps1                           # Host proxy to guest ubuntu-vpn (vmadmin key) + auto TZ sync
├── diag-env.ps1                          # Redacted host + guest diagnostics collector (complemented by .\run-env.ps1 doctor)
├── docs/
│   ├── PROJECT-PASSPORT.md               # Project Passport v1.2 (objectives, prerequisites, threat model, Core vs Plugins)
│   ├── ADR-001-hyperv-vm-first.md        # Architectural Decision Record (Stage 1 D1-D26)
│   ├── SPEC-v3-vm-first.md               # This specification (Stage 1 lite)
│   ├── TROUBLESHOOTING-AND-CHANGELOG.md  # Verified incident log & root-cause fixes
│   ├── NESTED-VIRTUALIZATION-KVM.md      # Hyper-V -> KVM nested virtualization constraints & roadmap
│   └── ANDROID-STUDIO-GUIDE.md           # Android Studio (.tar.gz) & AVD/KVM setup guide
├── vm/
│   ├── host/                             # Windows 11 Pro Hyper-V host driver (thin, swappable)
│   │   ├── lib-common.ps1                # Safe devvm.env parser, KVP IP lookup, Ed25519 keys, SSH & SHA256 helpers
│   │   ├── lib-hyperv.ps1                # Gen2 VM, Secure Boot, Dynamic Memory, COM1, offline snapshots, RBAC check
│   │   └── lib-image.ps1                 # Cloud image fetch + SHA256, qcow2->vhdx, IMAPI2FS seed.iso builder
│   └── guest/                            # 100% hypervisor-agnostic Ubuntu 24.04 layer (reusable on KVM)
│       ├── cloud-init/
│       │   ├── user-data.tmpl            # Declarative cloud-init template (ZERO secrets)
│       │   └── meta-data.tmpl            # Instance ID & neutral hostname template
│       ├── bin/
│       │   ├── app-ctl                   # Guest app launcher (:100, --profile, list, stop, stop-all)
│       │   ├── devinfra-open-url         # Default browser URL guard (zero-sudo VPN check + Zenity confirmation -> Waterfox)
│       │   ├── devinfra-app-install.sh   # Self-service Linux GUI app installer inside VM
│       │   ├── devinfra-lan-guard.sh     # Dynamic DEVINFRA_VM_LAN_GUARD iptables/ip6tables manager (mangle)
│       │   ├── install-waterfox.sh       # Official SHA256-verified Waterfox installer (/opt/waterfox)
│       │   └── sync-exit-tz.sh           # Exit-node IANA timezone sync via timedatectl
│       ├── desktop/
│       │   └── devinfra-waterfox-guard.desktop # XDG default http/https/html desktop handler
│       ├── systemd/
│       │   ├── devinfra-lan-guard.service
│       │   ├── 90-devinfra-lan-guard     # networkd-dispatcher hook on DHCP/routable transitions
│       │   └── xpra@.service             # Per-user hardened Xpra 6.x systemd unit (dev)
│       └── waterfox/
│           ├── policies.balanced.json    # Daily privacy preset (usable web compat, zero leaks)
│           └── policies.strict-rfp.json  # Hardened resistFingerprinting preset
└── tests/
    └── test_vm_infra.py                  # V2 static & contract test suite
```

**Design Invariant (`D7`, `D20`):** Nothing under `vm/guest/` depends on Hyper-V host scripts or PowerShell. A future Linux KVM host driver only needs to implement `vm/host-kvm/` and pass the exact same rendered `user-data` / `meta-data` via `NoCloud`.

---

## 4. Trust Model & Privilege Boundaries

### 4.1 OS Accounts Inside the VM (`D5`, `D17`)

| Account | SSH Key (Host, `0600`) | `sudo` Access | Purpose & Blast-Radius Limit |
| :--- | :--- | :--- | :--- |
| **`dev`** | `dev_ed25519` | **NONE** | Interactive shell (`run-env.ps1 shell`), `xpra@100.service`, `app-ctl`, Waterfox profiles. A compromised browser or malicious CLI tool **cannot** touch `iptables`, stop `ubuntu-vpn`, change DNS, or read `/etc/devinfra-vpn/vpn.env`. |
| **`vmadmin`** | `vmadmin_ed25519` | **Scoped `NOPASSWD` sudo** (or dedicated admin sudoers) | Used exclusively by Windows host scripts (`vpn-ctl.ps1`, `diag-env.ps1`, `run-env.ps1 rollback`) to administer `ubuntu-vpn`, `sync-exit-tz.sh`, `devinfra-lan-guard.sh`, `chronyc`, and diagnostics. Never opened for daily browsing. |
| **`ai`** *(Stage 2)* | Internal boundary | **NONE** | Reserved in Stage 2 (`OOS-5`) to isolate AI agent runtimes from `dev` browser profiles and `vmadmin` controls. |

### 4.2 Zero-Secret Provisioning Contract (`D6`, `D14`)
- `devvm.env`, `vm/guest/cloud-init/*.tmpl`, rendered `seed.iso`, and the `clean-base` Hyper-V checkpoint **must never contain** VPN subscription URLs, VLESS/Trojan/Shadowsocks keys, API keys, or personal credentials.
- SSH authentication uses **Ed25519 public keys only** (`PasswordAuthentication no`, `PermitRootLogin no`, `KbdInteractiveAuthentication no`, `AllowUsers dev vmadmin`).
- VPN secrets live solely inside the VM at `/etc/devinfra-vpn/vpn.env` (`0600 root:root`), provisioned interactively via `.\vpn-ctl.ps1 setup` *after* `clean-base` snapshot creation.

### 4.3 Host Privilege Model (`P2-1` / `D26`)
- `.\run-env.ps1 -Preflight` (run once in an elevated Admin PowerShell) checks Hyper-V feature status, verifies OpenSSH/Xpra/qemu-img availability, and adds the current Windows user to the local **`Hyper-V Administrators`** group.
- After signing out/in once, **all daily commands** (`init`, `up`, `down`, `shell`, `console`, `snap`, `rollback`, `app-ctl.ps1`, `vpn-ctl.ps1`, `diag-env.ps1`) execute from a standard **non-Admin** PowerShell session.

---

## 5. Network Isolation & `ubuntu-vpn` Coexistence (`P0-1` / `D21`)

### 5.1 Threat Addressed
Hyper-V's `Default Switch` NATs VM traffic through the Windows host, which would otherwise allow a compromised process inside the VM to scan or connect to private RFC1918 devices on the user's home LAN (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`). Simultaneously, `ubuntu-vpn` manages its own `DEVINFRA_OUT` chain and flushes it on start/switch/stop, and Hyper-V's `Default Switch` rotates its gateway subnet across Windows host reboots.

### 5.2 `DEVINFRA_VM_LAN_GUARD` Firewall Contract
Implemented by `/vm/guest/bin/devinfra-lan-guard.sh`, started on boot via `devinfra-lan-guard.service`, and refreshed automatically on every DHCP/interface transition via `/etc/networkd-dispatcher/routable.d/90-devinfra-lan-guard`:

1. **Dedicated `mangle` Chains (`ST-2`):** Creates `DEVINFRA_VM_LAN_OUT` and `DEVINFRA_VM_LAN_IN` in the **`mangle` table** at **position 1** of `OUTPUT` and `INPUT`. Because `mangle` always runs strictly *before* `nat` and `filter` (and `ubuntu-vpn` never touches `mangle`), unauthorized RFC1918 traffic is dropped even when `ubuntu-vpn` re-inserts `DEVINFRA_OUT` at `filter OUTPUT 1` with `VPN_ALLOW_LAN=1` to keep SSH alive.
2. **Dynamic Gateway Resolution:** Reads the live default gateway `$GW` on the primary Ethernet interface (`eth0` / `en*`, excluding `sing-tun`) from `ip -4 route` — never hardcodes a Hyper-V subnet.
3. **Allowed Local Exceptions (Minimal Surface):**
   - Loopback (`lo`) and active VPN tunnel (`sing-tun`) traffic.
   - `ESTABLISHED,RELATED` states for already-permitted flows.
   - DHCP client/server (`UDP 67/68`) on the primary uplink interface `$iface`.
   - **SSH (`TCP 22`) strictly to/from `$GW`** (Windows host Hyper-V virtual switch gateway only; no other host on the LAN or virtual subnet).
   - Packets carrying `ubuntu-vpn` tunnel bypass mark **`fwmark 0xff`** (so encrypted VPN underlay traffic can reach the Default Switch NAT gateway cleanly).
   - **Bootstrap-Only DNS (`UDP/TCP 53` to `$GW`):** permitted **strictly** when `sing-tun` is inactive AND at least one of the following holds: (a) initial pre-VPN bootstrap before `/etc/devinfra-vpn/vpn.env` exists (allowing `cloud-init`, `apt`, `chrony`, and `git clone ubuntu-vpn`), (b) explicit `--bootstrap-dns` invocation during `vpn-ctl setup`/`direct`/`stop`, or (c) root-owned `direct` mode (`/run/devinfra-vpn/mode == direct`). In `strict` mode (including after reboot), `$GW:53` remains **100% blocked** (zero DNS leak).
4. **Blocked Ranges (Hard `DROP` strictly on uplink `$iface`):**
   - `10.0.0.0/8`
   - `172.16.0.0/12`
   - `192.168.0.0/16`
   - `169.254.0.0/16` (link-local / cloud metadata)
   - IPv6 link-local/ULA LAN exposure on `$iface` (`ip6tables -t mangle` drops `fc00::/7` and `fe80::/10` on uplink).
5. **Toggleable via Config:** Controlled by `VM_BLOCK_HOST_LAN=1` (default enabled).

### 5.3 Companion `ubuntu-vpn` Lifecycle
- Cloned directly from `UBUNTU_VPN_REPO` (branch `UBUNTU_VPN_BRANCH`, default `main`) into `/opt/ubuntu-vpn` inside the VM during `.\vpn-ctl.ps1 install` (or `setup`), honoring optional `VM_BOOTSTRAP_PROXY` for initial bootstrap in restricted networks.
- `.\vpn-ctl.ps1` forwards subcommands (`status`, `list`, `select <id>`, `update`, `strict`, `direct`, `start`, `stop`, `restart`, `diag`) over SSH as `vmadmin`.
- On successful `.\vpn-ctl.ps1 select` (when `VPN_AUTO_SYNC_TZ=1`), `vpn-ctl.ps1` automatically invokes `sudo /usr/local/sbin/sync-exit-tz.sh` so the VM's IANA timezone matches the active VPN exit node.

---

## 6. Hyper-V Provisioning, Memory & Snapshot Contract (`P0-2`, `P1-1`)

| Parameter | Specification |
| :--- | :--- |
| **VM Generation** | Generation 2 (UEFI) |
| **Secure Boot** | Enabled with `Set-VMFirmware -SecureBootTemplate MicrosoftUEFICertificateAuthority` |
| **Base OS Image** | Official generic `ubuntu-24.04-server-cloudimg-amd64.img` (`linux-generic` + `NoCloud`), verified against official `SHA256SUMS` before conversion. Azure `.vhd` images are explicitly forbidden. |
| **Disk Conversion** | `qcow2 → dynamic vhdx` via existing WSL2 `qemu-img` (`wsl -d Ubuntu -- qemu-img convert -f qcow2 -O vhdx -o subformat=dynamic ...`), with automatic fallback to portable Windows `qemu-img.exe`. Resized to `VM_DISK_SIZE_GB` (default `40 GB`). |
| **`cloud-init` Seed Media** | Standard ISO9660+Joliet `seed.iso` with volume label **`cidata`** containing `user-data` and `meta-data`, built natively via Windows COM `IMAPI2FS.MsftFileSystemImage` and attached to SCSI DVD drive. **Zero `Mount-VHD` usage.** |
| **Memory & Swap** | Hyper-V Dynamic Memory: `Startup=2048 MB`, `Min=1024 MB`, `Max=6144 MB`, `MemoryBuffer=25%` + guest **`2 GB zram`** (`zram-tools`, `lz4`/`zstd`) to absorb browser RAM spikes without OOM. |
| **Discovery & Console** | `linux-cloud-tools-generic` (`hv_kvp_daemon`) for deterministic guest IP lookup via Hyper-V KVP (`Get-VMNetworkAdapter` fallback), plus `COM1` named pipe (`\\.\pipe\devinfra-com1`) for out-of-band serial boot/recovery console (`.\run-env.ps1 console`). |
| **Snapshots & Rollback** | `.\run-env.ps1 snap <name>` defaults to a **clean offline/quiesced** checkpoint (graceful shutdown → `Checkpoint-VM` → optional restart; `--live` available only as explicit override). `.\run-env.ps1 rollback <name>` restores the checkpoint, starts the VM, runs `chronyc makestep` via `vmadmin`, and restarts `ubuntu-vpn` if installed. |

---

## 7. Seamless GUI Transport (`Xpra 6.x`) & Waterfox Privacy (`P0-3`, `P1-2`)

### 7.1 Hardened `Xpra 6.x` Contract
- Guest installs official **`xpra.org` 6.x** apt repository (matching Windows Xpra 6.x client version).
- Single per-user systemd unit `xpra@100.service` runs under **`dev`** on `DISPLAY=:100` (with `loginctl enable-linger dev` or started on demand by `app-ctl`).
- **Hardened Server Defaults (always enforced on guest):**
  ```text
  --daemon=no --systemd-run=no --bind-tcp=no --mdns=no
  --clipboard=no --file-transfer=no --open-files=no --open-url=no
  --printing=no --webcam=no --microphone=off --speaker=off
  --notifications=no --dbus-proxy=no --html=off
  ```
- **Hardened Client Defaults (`app-ctl.ps1` on Windows):**
  - Forces native Windows OpenSSH transport (never Paramiko/Plink):
    ```text
    --ssh="ssh -i <dev_key> -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
    ```
  - Visual host/VM separation badge on every window title: `--title="@title@ [VM]"`.
  - Default `XPRA_OPENGL=noprobe` (with automatic `--opengl=no` retry on early crash) and pure-ASCII `XDG_CACHE_HOME` under `VM_DATA_DIR` to prevent Xpra 6.x `glprobe.py` / Fontconfig crashes on non-ASCII Windows user profiles.
  - Clipboard stays **disabled by default (`--clipboard=no`)** unless the user explicitly passes `-Clipboard` for a session; when enabled, `app-ctl.ps1` pins `--clipboard-direction=both --local-clipboard=CLIPBOARD --remote-clipboard=CLIPBOARD` (ignoring X11 `PRIMARY` highlight spam), preserves active flags across `attach`, and provides `.\app-ctl.ps1 fix-clipboard` for fast Win32 clipboard recovery without closing VM apps.

### 7.2 Guest `app-ctl` Contract (`/usr/local/bin/app-ctl`)
Runs under `dev` and manages isolated GUI processes on `DISPLAY=:100`:
- `app-ctl launch <app> [--profile <name>] [--url <url>]` — ensures `xpra@100` is active, launches `<app>` (Stage 1 supports `waterfox`, `terminal`), records PID & metadata under `~/.local/state/devinfra-app-ctl/`.
- `app-ctl list` — lists running managed GUI apps, profiles, and PIDs.
- `app-ctl stop <app> [--profile <name>]` — gracefully terminates the matching process.
- `app-ctl stop-all` — cleanly terminates all managed GUI apps.
- **Transport Extension Seam:** `app-ctl` abstracts display initialization via a `DEVINFRA_GUI_TRANSPORT` hook (default `xpra`), allowing future Stage 2+ transports without changing profile/app lifecycle logic.

### 7.3 Waterfox & Browser Privacy Contract
- Installed from official Waterfox Linux x86_64 archive to `/opt/waterfox` by `/vm/guest/bin/install-waterfox.sh` with mandatory **SHA256 verification** (pinned URL + checksum in `devvm.env` or verified release metadata).
- Linux font pack preinstalled (`fonts-noto`, `fonts-liberation`, `fonts-dejavu`) so font metrics match a standard Linux desktop rather than a stripped server image.
- Managed via enterprise policy file `/opt/waterfox/distribution/policies.json` generated from one of two presets (`WATERFOX_PRIVACY_PRESET`):
  1. **`balanced` (default):** Telemetry disabled, Pocket/sponsored content disabled, **DoH disabled (`DNSOverHTTPS.Enabled: false`)** so all DNS resolves strictly through `ubuntu-vpn` TUN, **WebRTC IP leak disabled** (`media.peerconnection.ice.default_address_only=true`, `media.peerconnection.ice.no_host=true`, `media.peerconnection.ice.proxy_only_if_behind_proxy=true`), HTTPS-Only mode enabled, strict Enhanced Tracking Protection, third-party cookies partitioned, disk cache minimized. High day-to-day site compatibility.
  2. **`strict-rfp`:** Everything in `balanced` plus `privacy.resistFingerprinting=true`, `webgl.disabled=true`, `geo.enabled=false`, and strict referrer trimming (trade-off: some sites may display UTC timezone or break canvas/WebGL UIs).
- Named profiles (`--profile work`, `--profile research`, `--profile clean`) are stored separately under `/home/dev/.waterfox-profiles/<profile>` so cookies, localStorage, and extensions never bleed across contexts.
- **Default Browser VPN-Guard (`devinfra-open-url`):** Registered as the guest default handler for `http`/`https`/`html` (`xdg-open`, `mimeapps.list`, `x-www-browser`, `$BROWSER`). Before delegating any external link from an IDE/app to `app-ctl launch waterfox`, it runs a zero-sudo guest VPN quick-check and displays a Zenity confirmation dialog (`--no-markup`, `--default-cancel` when VPN is inactive/direct) with exact host/workstation `vpn-ctl status` verification commands.

---

## 8. CLI & Configuration Contracts

### 8.1 Top-Level Windows CLI Commands

| Command | Privilege | Action |
| :--- | :--- | :--- |
| `.\run-env.ps1 -Preflight` | Admin (once) | Verifies Hyper-V, VT-x, OpenSSH, Xpra 6.x, WSL2/qemu-img; adds current user to `Hyper-V Administrators`. |
| `.\run-env.ps1 init` | Non-Admin | Generates `dev` & `vmadmin` Ed25519 keys, fetches + verifies Ubuntu 24.04 Cloud Image, converts to dynamic VHDX, builds `seed.iso` (`IMAPI2FS`), creates Gen2 VM, boots & waits for `cloud-init` completion, takes `clean-base` offline checkpoint. |
| `.\run-env.ps1 up` / `down` / `status` | Non-Admin | Starts VM and waits for KVP IP + SSH readiness / gracefully shuts down VM / prints VM state & checkpoints. |
| `.\run-env.ps1 doctor` | Non-Admin | Runs fast host + guest `PASS`/`WARN`/`FAIL` health checks (`Hyper-V`, keys, stale Xpra viewer, `dev` SSH & zero-sudo boundary, `LAN guard`, `Xpra`, default browser VPN-guard, `chrony`, disk, `ubuntu-vpn`, guest scripts) with actionable fix hints. |
| `.\run-env.ps1 shell` | Non-Admin | Opens interactive SSH terminal as unprivileged `dev` (or `vmadmin` with `-Admin`). |
| `.\run-env.ps1 console` | Non-Admin | Attaches to Hyper-V `COM1` named pipe serial console for low-level boot/recovery debugging. |
| `.\run-env.ps1 snap [name]` | Non-Admin | Creates a clean offline checkpoint (default `manual-<timestamp>`; `--live` optional). |
| `.\run-env.ps1 rollback <name>` | Non-Admin | Restores checkpoint, boots VM, runs `chronyc makestep` and restarts `ubuntu-vpn`. |
| `.\run-env.ps1 sync-guest` | Non-Admin | Pushes updated `vm/guest` scripts, Waterfox VPN-guard default browser config, and systemd units into an existing VM without rebuild. |
| `.\run-env.ps1 destroy` | Non-Admin | Stops and removes VM, checkpoints, and VHDX after explicit confirmation. |
| `.\app-ctl.ps1 waterfox [-Profile <p>] [-Url <u>] [-Clipboard]` | Non-Admin | Launches Waterfox in VM (`dev`) and attaches hardened Windows Xpra 6.x client over OpenSSH. |
| `.\app-ctl.ps1 attach \| fix-clipboard \| install \| list \| stop \| stop-all` | Non-Admin | Re-attaches Xpra preserving flags, recovers Win32 clipboard lock, installs Linux GUI apps, or manages running guest GUI apps (`dev`). |
| `.\file-ctl.ps1 [wizard \| pull \| push \| ls]` | Non-Admin | Interactive host ↔ VM single-file and recursive folder transfer over SSH with pure-ASCII staging, `ZIP_STORED` packaging, and Zip-Slip guards. |
| `.\vpn-ctl.ps1 install \| setup \| status \| list \| select <id> \| strict \| direct \| stop \| start \| restart \| diag` | Non-Admin | Proxies VPN administration over SSH (`vmadmin`); auto-runs `sync-exit-tz.sh` after `select`. |
| `.\diag-env.ps1` | Non-Admin | Collects host Hyper-V/Xpra/SSH state + redacted guest diagnostics (`LAN guard`, `ubuntu-vpn`, `zram`, `chrony`, `xpra@100`) into a local timestamped bundle without secrets. |

### 8.2 `devvm.env` Non-Secret Schema
Defined in `/devvm.env.example` across 5 blocks:
1. **VM Identity & Hyper-V Profile** (`VM_NAME`, `VM_HOSTNAME`, `VM_PROFILE`, `VM_SWITCH_NAME`, `VM_DATA_DIR`, `VM_COM1_PIPE`)
2. **Compute, Memory & Base Image** (`VM_VCPU`, `VM_RAM_STARTUP_MB`, `VM_RAM_MIN_MB`, `VM_RAM_MAX_MB`, `VM_RAM_BUFFER_PCT`, `VM_DISK_SIZE_GB`, `VM_ZRAM_SIZE_MB`, `UBUNTU_CLOUDIMG_URL`, `UBUNTU_CLOUDIMG_SHA256_URL`)
3. **Network Isolation & Companion `ubuntu-vpn`** (`VM_BLOCK_HOST_LAN`, `VM_BOOTSTRAP_PROXY`, `UBUNTU_VPN_REPO`, `UBUNTU_VPN_BRANCH`, `VPN_AUTO_SYNC_TZ`)
4. **Seamless GUI Transport (`Xpra 6.x`)** (`XPRA_DISPLAY`, `XPRA_CLIENT_PATH`, `XPRA_CLIPBOARD_DEFAULT`, `XPRA_WINDOW_TITLE_SUFFIX`, `XPRA_ENCODING`)
5. **Browser (`Waterfox`) & Privacy Preset** (`WATERFOX_PRIVACY_PRESET`, `WATERFOX_DEFAULT_PROFILE`, `WATERFOX_DOWNLOAD_URL`, `WATERFOX_SHA256`)

---

## 9. Proof-of-Life Delivery & Verification Matrix (`V2` / `V3`)

| Stage | Milestone | `V2` Automated / Static Check (Repo) | `V3` Hardware Acceptance Check (Windows 11 Pro) |
| :--- | :--- | :--- | :--- |
| **Stage 0** | Preflight & Config Hygiene | `devvm.env.example` parser test; zero-secret scan; PowerShell/Bash syntax checks. | `.\run-env.ps1 -Preflight` passes; user is in `Hyper-V Administrators`; daily commands work without Admin UAC. |
| **Stage 1** | Headless Gen2 VM Boot & Snapshots | `cloud-init` template renders valid YAML without secrets; `SecureBootTemplate` & `IMAPI2FS` verified in `lib-hyperv.ps1`/`lib-image.ps1`. | `.\run-env.ps1 init` boots Ubuntu 24.04, `cloud-init status --wait` reports `done`, `clean-base` offline checkpoint created, idle RAM ~250–350 MB, `zram` = 2 GB, `dev` has zero `sudo` (`sudo -n true` fails). |
| **Stage 2** | Hardened `Xpra 6.x` + Waterfox | `xpra@.service` enforces all disabled attack-surface flags; `app-ctl.ps1` forces native OpenSSH + `[VM]` title; Waterfox policy JSON validates cleanly (`DoH=false`, WebRTC leak off). | `.\app-ctl.ps1 waterfox -Profile test` opens native-looking `[VM]` Waterfox window on Windows 11; clipboard/file-drop blocked by default; `app-ctl list` & `stop-all` work cleanly. |
| **Stage 3** | `ubuntu-vpn` + `DEVINFRA_VM_LAN_GUARD` + TZ Sync | `devinfra-lan-guard.sh` passes `bash -n`, uses dynamic `$GW`, inserts at pos 1, allows only DHCP/SSH-to-`$GW`/`fwmark 0xff`, drops all RFC1918. | `.\vpn-ctl.ps1 setup` & `select` route Waterfox through VPN exit IP; zero DNS/WebRTC leaks on `ipleak.net`; guest `timedatectl` matches exit node TZ; `curl`/`nc` from `dev` to home router IP (`192.168.x.1`) times out/drops; SSH stays alive after Windows host reboot. |
| **Stage 4** | Rollback & Diagnostics | `diag-env.ps1` redaction rules verified; rollback hooks `chronyc makestep` + `ubuntu-vpn restart`. | `.\run-env.ps1 rollback clean-base` restores clean state, resyncs clock, and `.\diag-env.ps1` produces a clean secret-free report. |
| **Stage 5** | *(Deferred — `OOS-5`)* `full` VM | Deferred until Stage 0–4 `V3` sign-off. | Native `docker-ce`, `Node.js 22`, VS Code, isolated `ai` user stack. |
