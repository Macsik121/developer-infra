# ADR-001: Pivot `developer-infra` to Native Type-1 Hyper-V VM-First Architecture

- **Status:** Accepted for **Stage 1 (`lite`)** (Phase 1 Gatekeeper & Stress-Test `[ST]` Passed)
- **Date:** 2026-12-16 *(Stage 2 note synced 2026-12-22)*
- **Scope:** `developer-infra` v3.0 (Stage 1 `lite` VM foundation; early Stage 2 single-VM sketch below is **superseded by [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md)** and will be formalized in upcoming `ADR-002` with Dual-VM `vpn-gw` + `data.vhdx` + `L0–L5`)
- **Registry References:** `F1`, `D1–D26`, `ASM-1..ASM-5`, `OOS-1..OOS-5`

---

## 1. Context

`developer-infra` previously packaged its workspace as a Linux Docker container with X11/noVNC GUI output and container-embedded VPN tooling. While functional as an initial prototype, that container-centric design has fundamental structural limitations for the target workflow (safe, privacy-preserving web browsing, isolated AI tool execution, and clean host separation on a Windows 11 Pro workstation):

1. **Shared Kernel & Network Stack (`F1`):** On Windows 11 Pro (`Professional`, `26H2`), Docker Desktop runs inside WSL2 alongside the user's personal `Ubuntu` and `docker-desktop` WSL2 distros. Containers share the WSL2 Linux kernel, virtual network bridge, and host-facing plumbing.
2. **Host-Isolation & Privacy Requirements:** The user needs an isolated environment that closely approximates a dedicated physical Linux device on the internet—preventing local LAN probing, clipboard/file exfiltration, and host OS fingerprint bleed—without exposing personal Windows files or running a sluggish full-desktop Oracle VirtualBox VM with GNOME/KDE overhead.
3. **Future Native Docker Requirement (`D10`):** Stage 2 (`full`) requires Docker inside the isolated environment. Running a VM inside Docker (L2 nested virtualization) would compound CPU/I/O overhead, break clean networking, and introduce unnecessary virtualization-inside-virtualization complexity.
4. **Companion VPN Decoupling (`D4`):** `ubuntu-vpn` has already graduated into its own standalone GitHub repository (systemd + `sing-box` TUN + kill-switch + zero-downtime switcher). Duplicating or vendoring `ubuntu-vpn` inside `developer-infra` causes drift and breaks single-source-of-truth maintenance.

---

## 2. Decision Drivers (NFRs)

| Driver | Target Requirement |
| :--- | :--- |
| **Isolation Boundary** | Hardware-enforced Type-1 hypervisor boundary (separate kernel, memory, virtual NIC, virtual disk, zero host filesystem mounts by default). |
| **Resource Efficiency** | Headless guest (~250 MB idle RAM vs 2–4 GB in VirtualBox + GNOME), Hyper-V Dynamic Memory (`1024–6144 MB`), and `2 GB zram` swap to prevent OOM kills during browser sessions. |
| **Seamless Window UX** | Launch individual GUI apps (starting with Waterfox) on demand from CLI so each app renders as a native-looking window on Windows 11 without booting a full desktop environment. |
| **Network & Privacy Hygiene** | All egress forced through `ubuntu-vpn` kill-switch; independent VM-to-LAN firewall guard preventing home RFC1918 probing; zero DNS/WebRTC leaks; exit-node timezone alignment. |
| **Privilege Separation** | Interactive user (`dev`) has **no `sudo`** and cannot disable VPN kill-switch or read VPN credentials; host-side admin scripts authenticate via a separate `vmadmin` Ed25519 key. |
| **Reproducibility & Recovery** | Declarative `cloud-init` provisioning from official SHA256-verified Ubuntu 24.04 Cloud Image, clean offline Hyper-V checkpoints (`clean-base`), and safe rollback. |
| **Daily Usability** | One-time Admin preflight (`Hyper-V Administrators` group); all day-to-day commands (`up`, `down`, `shell`, `app-ctl`, `vpn-ctl`, `snap`) execute from standard non-Admin PowerShell. |
| **Portability Seam** | Guest OS provisioning and runtime scripts remain 100% hypervisor-agnostic so a future Linux KVM host driver can reuse them unchanged. |

---

## 3. Considered Options & Trade-Offs

| Criterion | Option A: Docker + X11/noVNC (`As-Is`) | Option B: QEMU/KVM inside Docker (L2 Nested) | Option C: Hardened WSL2 + WSLg | Option D: Native Hyper-V Gen2 Headless Ubuntu VM + Xpra 6.x (**Chosen**) |
| :--- | :--- | :--- | :--- | :--- |
| **Kernel & Host Isolation** | Weak (shared WSL2 kernel) | Strong kernel, weak Docker host boundary | Weak (shares WSL2 kernel & network with personal `Ubuntu` + `docker-desktop`) | **Strong** (Type-1 hardware hypervisor, isolated vNIC & VHDX) |
| **Idle Overhead** | Low (~150 MB) | High (Docker Desktop + WSL2 + QEMU L2) | Low (~200 MB) | **Low** (~250 MB headless + Hyper-V Dynamic Memory) |
| **Seamless Windows** | No (browser tab noVNC or raw X11) | Complex (extra tunnel hops) | Yes (WSLg), but always-on shared clipboard & `Linux+D3D12` WebGL leak | **Yes** (`Xpra 6.x` over SSH with hardened attack surface) |
| **Native Docker in Stage 2** | Docker-in-Docker hacks | L2 virtualization penalty | Requires Docker Desktop | **Native `docker-ce`** directly on VM kernel (zero nesting) |
| **Snapshots / Rollback** | None (volume hacks) | Manual qcow2 outside Docker | None (export/import tar only) | **Native Hyper-V Checkpoints** (instant clean rollback) |
| **Host Portability** | Cross-platform | Cross-platform (slow on Windows) | Windows-only | **Host driver thin; guest layer 100% portable** (Hyper-V now, KVM later) |

### Explicitly Rejected Approaches (`OOS-1`–`OOS-4`)
- **L2 QEMU-in-Docker (`OOS-1`) & `ghcr.io/munenick/docker-vm-runner` (`OOS-2`):** Rejected due to nested virtualization penalty on Windows 11, triple NAT, loss of Dynamic Memory/Hyper-V Checkpoints, and unnecessary Docker Desktop dependency.
- **Hardened WSL2 + WSLg:** Rejected because `F1` confirmed active personal `Ubuntu` and `docker-desktop` WSL2 distros sharing the same utility VM kernel/network, WSLg exposes shared clipboard and `D3D12` WebGL fingerprints, and WSL2 lacks instant snapshots.
- **Raw Host X11 Forwarding (`OOS-3`):** Rejected because raw X11 exposes full keystroke/window sniffing across the display server and performs poorly over virtual links.
- **GPU-P / WebRTC 60 FPS Streaming (`OOS-4`):** Deferred out of `lite` scope to keep complexity minimal; an explicit transport abstraction seam is kept in `app-ctl` for future adoption.

---

## 4. Decision

We pivot `developer-infra` completely to **Option D: Native Type-1 Hyper-V Gen2 Headless Ubuntu 24.04 Cloud VM** (`D1`, `D2`, `D15`), removing the legacy Docker-sidecar model from the v3.0 release layout and adopting the following locked architectural contracts (`D3–D26`):

1. **Staged Delivery (`D3`, `D13`, `OOS-5`):**
   - **Stage 1 (`lite` VM):** Preflight → Headless Ubuntu 24.04 Gen2 VM → `Xpra 6.x` over SSH → `app-ctl` + Waterfox → `ubuntu-vpn` cloned from GitHub + independent host LAN block + `diag-env`.
   - **Stage 2 (`full` VM — deferred):** Native `docker-ce`, `Node.js 22`, VS Code / `code-server`, isolated AI stack under `ai` user boundary, Telegram Desktop, optional Chromium — starts only after `lite` passes `V3` acceptance on the target Windows 11 Pro machine.
2. **Two-Key Privilege Separation (`D5`, `D17`):**
   - `vmadmin` (dedicated Ed25519 key used exclusively by Windows host scripts `vpn-ctl.ps1` and `diag-env.ps1`): scoped `sudo` for `ubuntu-vpn`, `timedatectl`, `chronyc`, and `systemd`.
   - `dev` (dedicated Ed25519 key for interactive shell and `app-ctl` GUI): **no `sudo`**, cannot alter `iptables`, stop `ubuntu-vpn`, or read `/etc/devinfra-vpn/vpn.env` (`0600 root:root`).
3. **Zero-Secret Declarative Config (`D6`, `D14`):**
   - `devvm.env` stores only non-secret VM parameters (names, CPU/RAM/disk, LAN guard toggle, optional bootstrap proxy, `ubuntu-vpn` repo/branch, Waterfox preset, Xpra flags).
   - **Zero secrets** enter `devvm.env`, `cloud-init`, `seed.iso`, or the `clean-base` checkpoint. VPN credentials/subscriptions are provisioned post-snapshot via `.\vpn-ctl.ps1 setup`.
4. **Six Mandatory Stress-Test `[ST]` Safeguards (`D21–D26`):**
   - **`P0-1` (`D21`) Independent LAN Guard (`DEVINFRA_VM_LAN_GUARD`):** Dedicated `iptables`/`ip6tables` chains (`DEVINFRA_VM_LAN_OUT` / `DEVINFRA_VM_LAN_IN`) inserted in the **`mangle` table** at rule position 1 of `OUTPUT` and `INPUT` via `devinfra-lan-guard.service` + `networkd-dispatcher` DHCP-renew hook. Because `mangle` always runs strictly before `nat` and `filter`, `ubuntu-vpn` flushing `filter/DEVINFRA_OUT` never weakens LAN isolation. Dynamically resolves the current primary uplink gateway `$GW`, allows only `UDP 67/68` (DHCP), `TCP 22` strictly to/from `$GW`, `fwmark 0xff`, and bootstrap-only DNS (`$GW:53`) strictly while `sing-tun` is inactive (pre-VPN bootstrap, explicit `--bootstrap-dns`, or `direct` mode — 100% blocked in `strict` mode), and drops all other RFC1918 + link-local ranges (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`, `169.254.0.0/16`) on the uplink interface.
   - **`P0-2` (`D22`) Gen2 UEFI & Zero-`Mount-VHD` Provisioning:** Enforce `Set-VMFirmware -SecureBootTemplate MicrosoftUEFICertificateAuthority`; use official generic `ubuntu-24.04-server-cloudimg-amd64.img` (`linux-generic` + `NoCloud`, never Azure `.vhd`) converted `qcow2 → dynamic vhdx` via existing WSL2 `qemu-img` (or portable fallback); build `seed.iso` (`cidata`) using native Windows COM `IMAPI2FS.MsftFileSystemImage` attached to SCSI DVD (eliminating `Mount-VHD` drive letters, Defender locks, and Admin mount races).
   - **`P0-3` (`D23`) Hardened `Xpra 6.x`, Waterfox Policies & TZ Sync:** Install `xpra.org` 6.x apt repository in Ubuntu to match the Windows Xpra 6.x client; disable clipboard, file-transfer, open-files, open-url, printing, webcam, microphone, speaker, and mDNS by default, and badge every window with `[VM]`. Install Waterfox from official SHA256-verified archive to `/opt/waterfox` with enterprise `policies.json` (`balanced` | `strict-rfp`), disabling telemetry, WebRTC IP leaks, and DoH bypass (forcing DNS through `ubuntu-vpn`), bundled with Linux fonts (`fonts-noto`, `fonts-liberation`, `fonts-dejavu`). Automatically synchronize guest timezone (`timedatectl set-timezone`) upon `.\vpn-ctl.ps1 select` via `vmadmin`.
   - **`P1-1` (`D24`) Anti-OOM & Clean Checkpoints:** Configure Hyper-V Dynamic Memory (`Startup=2048 MB`, `Min=1024 MB`, `Max=6144 MB`, `MemoryBuffer=25%`) plus `2 GB zram` swap inside Ubuntu. Default `.\run-env.ps1 snap` to clean offline/quiesced snapshots; `rollback` automatically invokes `chronyc makestep` and restarts `ubuntu-vpn`.
   - **`P1-2` (`D25`) Deterministic Xpra Transport & Lifecycle:** Run a single per-user `xpra@100.service` on `:100` under `dev`; Windows `app-ctl.ps1` forces native OpenSSH (`--ssh="ssh -i <dev_key> -o BatchMode=yes -o StrictHostKeyChecking=accept-new"`); guest `app-ctl` supports `--profile <name>`, `list`, `stop`, and `stop-all`.
   - **`P2-1` (`D26`) Non-Admin Daily UX:** One-time elevated preflight adds the current Windows user to the local `Hyper-V Administrators` group so all subsequent daily operations run unprivileged.
5. **Hypervisor-Agnostic Guest Layer (`D7`, `D20`):**
   - All guest assets under `vm/guest/` avoid Hyper-V hardcoding (KVP daemon is installed cleanly as an Ubuntu package without coupling business logic to Hyper-V).

---

## 5. Consequences

### Positive
- True Type-1 hardware isolation from Windows 11 host files, registry, personal WSL2 distros, and home LAN.
- ~250 MB idle RAM footprint while maintaining instant on-demand Waterfox windows on Windows 11.
- Clean path to Stage 2 native `docker-ce` and isolated AI agents without L2 nested virtualization.
- Reproducible rebuilds (`seed.iso` + SHA256-verified Ubuntu Cloud Image) and sub-minute recovery via Hyper-V checkpoints.

### Negative & Mitigations
- **Requires Windows 11 Pro/Enterprise/Education (Hyper-V):** Confirmed available on target workstation (`F1`). Mitigation for future Linux hosts: hypervisor-agnostic `vm/guest/` layer allows adding a thin `vm/host-kvm/` driver later.
- **Requires Windows Xpra 6.x Client & OpenSSH Client:** Verified automatically during `.\run-env.ps1 -Preflight` with exact remediation steps.
- **Xpra is not designed for 60 FPS gaming/HD video:** Acceptable for `lite` privacy browsing and Stage 2 dev/AI workflows; transport seam preserved for optional WebRTC/Sunshine/Moonlight upgrade (`OOS-4`).
- **`qemu-img` needed once for `qcow2 → vhdx` conversion:** Reuses existing WSL2 `Ubuntu` distro (`F1`) automatically, with a documented portable Windows `qemu-img.exe` fallback.

---

## 6. Assumptions & Review Triggers

### Active Assumptions (`ASM-#`)
- `ASM-1`: Target workstation has virtualization (VT-x/AMD-V) enabled in BIOS/UEFI and can enable the Hyper-V Windows feature (`-Preflight` verifies this before VM creation).
- `ASM-2`: User installs Windows Xpra 6.x client matching the guest `xpra.org` 6.x repository.
- `ASM-3`: `ubuntu-vpn` repository remains reachable over GitHub (or via optional `VM_BOOTSTRAP_PROXY` during initial bootstrap).
- `ASM-4`: `Hyper-V Default Switch` provides NAT + DHCP to the Gen2 VM without manual external vSwitch configuration.

### Review Triggers (When to Revisit ADR-001)
1. Target host shifts to **Windows Home** (no Hyper-V) or **Linux/macOS** → keep `vm/guest/` unchanged and add `vm/host-kvm/` or `vm/host-lima/` driver.
2. Workload requires **hardware-accelerated 3D / 60 FPS video streaming** → revisit `OOS-4` (GPU-P + WebRTC/Sunshine transport behind `app-ctl`).
3. `ubuntu-vpn` changes its firewall chain naming or `fwmark` (`0xff`) → re-verify `DEVINFRA_VM_LAN_GUARD` compatibility in `vm/guest/bin/devinfra-lan-guard.sh`.
