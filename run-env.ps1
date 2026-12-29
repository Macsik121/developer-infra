# ==============================================================================
# developer-infra v3.0 - Windows 11 Pro Hyper-V VM Lifecycle CLI (run-env.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7) for full Windows PowerShell 5.1/7+ compatibility.
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "init", "up", "resume", "down", "status", "doctor", "shell", "exec", "console", "snap", "rollback", "sync-guest", "destroy", "help")]
    [string]$Command = "",

    [Parameter(Position = 1)]
    [string]$Target = "",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs = @(),

    [switch]$Preflight,
    [switch]$Live,
    [switch]$Force,
    [switch]$Admin,
    [switch]$NoTty
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RepoRoot "vm\host\lib-common.ps1")
. (Join-Path $RepoRoot "vm\host\lib-image.ps1")
. (Join-Path $RepoRoot "vm\host\lib-hyperv.ps1")

function Show-Usage {
    @"
developer-infra v3.0 (Hyper-V VM-First - Stage 1 lite)

Usage:
  .\run-env.ps1 -Preflight            One-time Admin check + add user to Hyper-V Administrators
  .\run-env.ps1 init                  Download Ubuntu 24.04 Cloud Image, build seed.iso, create Gen2 VM & clean-base snapshot
  .\run-env.ps1 up                    Start VM and wait for KVP IP + SSH readiness
  .\run-env.ps1 resume                Recover after laptop sleep/wake (clock, LAN guard, VPN, TZ, Xpra viewer)
  .\run-env.ps1 down                  Gracefully shut down VM
  .\run-env.ps1 status                Show VM state, IP, memory, and checkpoints
  .\run-env.ps1 doctor                Run fast host + guest PASS/WARN/FAIL health checks with fix hints
  .\run-env.ps1 shell [-Admin]        Open interactive SSH shell as 'dev' (default, no sudo) or 'vmadmin' (-Admin)
  .\run-env.ps1 exec [-Admin] <cmd>   Run any Linux CLI/TUI command inside VM from Windows (auto IP/key, login PATH, TTY)
  .\run-env.ps1 console               Attach to Hyper-V COM1 serial console (Ctrl+] to detach)
  .\run-env.ps1 snap [name] [-Live]   Create clean offline checkpoint (default) or live checkpoint
  .\run-env.ps1 rollback <name>       Restore checkpoint, resync clock (chronyc), restart ubuntu-vpn
  .\run-env.ps1 sync-guest            Sync updated vm/guest scripts, default browser guard & systemd units into VM
  .\run-env.ps1 destroy [-Force]      Remove Hyper-V VM and VHDX (keeps cached image & keys)

Companion CLIs:
  .\app-ctl.ps1 waterfox [-Profile p] [-Url u] [-Clipboard]
  .\vpn-ctl.ps1 setup | status | list | select <id> | strict | direct | diag
  .\diag-env.ps1
"@ | Write-Host
}

$Config = Get-DevVmConfig -RepoRoot $RepoRoot
$Paths  = Get-DevVmPaths -Config $Config
$VmName = $Config["VM_NAME"]

if ($Preflight) {
    Invoke-HyperVPreflight -Config $Config -Paths $Paths
    exit 0
}

if ([string]::IsNullOrWhiteSpace($Command) -or $Command -eq "help") {
    Show-Usage
    exit 0
}

switch ($Command) {
    "init" {
        Assert-HyperVAccess
        $existingVm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
        if ($existingVm) {
            throw "Hyper-V VM '$VmName' already exists (State=$($existingVm.State)). Run '.\run-env.ps1 destroy' first to recreate from scratch, or '.\run-env.ps1 up' to resume it."
        }
        Ensure-DevVmKeys -Paths $Paths

        $qcow2 = Get-UbuntuCloudImage -Config $Config -Paths $Paths
        Convert-Qcow2ToVhdx -Qcow2Path $qcow2 -VhdxPath $Paths.VhdxPath -Paths $Paths -DiskSizeGb ([int]$Config["VM_DISK_SIZE_GB"])
        New-CloudInitSeedIso -RepoRoot $RepoRoot -Config $Config -Paths $Paths
        New-DevHyperVGuest -Config $Config -Paths $Paths

        Start-DevVm -VmName $VmName
        Write-Info "Waiting for Hyper-V KVP IP and first-boot SSH (may take 1-2 minutes)..."
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 180
        Write-Ok "Guest IP discovered: $ip"

        Wait-VmSshReady -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 240
        Write-Info "Waiting for cloud-init provisioning (Xpra 6.x, Waterfox, zram, LAN guard)..."
        $ciRc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "cloud-init status --wait"
        if ($ciRc -eq 2) {
            Write-WarnMsg "cloud-init completed with recoverable warnings (exit code 2). Inspect via '.\diag-env.ps1' if needed."
        } elseif ($ciRc -ne 0) {
            throw "cloud-init exited with code $ciRc. Inspect logs via '.\run-env.ps1 console' or '.\diag-env.ps1'."
        }

        Write-Info "Verifying privilege boundary: 'dev' must have zero sudo..."
        $devSudoRc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "sudo -n true" -Quiet
        if ($devSudoRc -eq 0) {
            throw "SECURITY CHECK FAILED: unprivileged user 'dev' unexpectedly succeeded running 'sudo -n true'!"
        }
        Write-Ok "Privilege boundary verified: 'dev' has no sudo."

        Stop-DevVm -VmName $VmName
        Eject-SeedIso -VmName $VmName
        Checkpoint-VM -Name $VmName -SnapshotName "clean-base"
        Write-Ok "Created clean offline zero-secret checkpoint 'clean-base'."

        Start-DevVm -VmName $VmName
        $ip2 = Get-DevVmIp -VmName $VmName -TimeoutSec 120
        Wait-VmSshReady -Ip $ip2 -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120

        Write-Ok "VM '$VmName' is READY at $ip2."
        Write-Info "Next steps:"
        Write-Host "  1) Configure VPN:   .\vpn-ctl.ps1 setup"
        Write-Host "  2) Launch browser:  .\app-ctl.ps1 waterfox"
        Write-Host "  3) Open shell:      .\run-env.ps1 shell"
    }

    "up" {
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 120
        if (Test-Path -LiteralPath $Paths.DevKeyPath) {
            [void](Ensure-DevSshConfig -Paths $Paths)
        }
        Wait-VmSshReady -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120
        Write-Ok "VM '$VmName' is Running and SSH-ready at $ip."
    }

    "resume" {
        Assert-HyperVAccess
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 120
        if (Test-Path -LiteralPath $Paths.DevKeyPath) {
            [void](Ensure-DevSshConfig -Paths $Paths)
        }
        Wait-VmSshReady -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120

        $syncTzFlag = if ($Config["VPN_AUTO_SYNC_TZ"] -eq "1") { "1" } else { "0" }
        $displayNum = ($Config["XPRA_DISPLAY"] -replace '^:', '')
        $resumeSh = @'
#!/usr/bin/env bash
set -euo pipefail

echo "[resume] Resyncing guest clock (chronyc)..."
chronyc -a makestep || true

echo "[resume] Reapplying DEVINFRA_VM_LAN_GUARD..."
if [ -x /usr/local/sbin/devinfra-lan-guard.sh ]; then
    /usr/local/sbin/devinfra-lan-guard.sh apply || true
fi

VPN_MODE=""
for mf in /run/host-vpn/mode /run/devinfra-vpn/mode; do
    if [ -f "$mf" ]; then
        VPN_MODE="$(cat "$mf" 2>/dev/null || true)"
        break
    fi
done

VPN_CTL=""
for cand in /usr/local/bin/vpn-ctl /usr/local/sbin/vpn-ctl; do
    if [ -x "$cand" ]; then
        VPN_CTL="$cand"
        break
    fi
done
if [ -z "$VPN_CTL" ] && command -v vpn-ctl >/dev/null 2>&1; then
    VPN_CTL="$(command -v vpn-ctl)"
fi

if [ -n "$VPN_CTL" ]; then
    if [ "$VPN_MODE" = "direct" ]; then
        echo "[resume] ubuntu-vpn is in direct mode (skipping tunnel restart)."
    else
        echo "[resume] Restarting ubuntu-vpn tunnel..."
        "$VPN_CTL" restart || true
        if [ -x /usr/local/sbin/devinfra-lan-guard.sh ]; then
            /usr/local/sbin/devinfra-lan-guard.sh apply || true
        fi
        resolvectl flush-caches 2>/dev/null || true
    fi
fi

if [ "${SYNC_TZ:-0}" = "1" ] && [ -x /usr/local/sbin/sync-exit-tz.sh ]; then
    echo "[resume] Syncing guest timezone to VPN exit..."
    /usr/local/sbin/sync-exit-tz.sh || true
fi

if [ -S "/tmp/.X11-unix/X${XPRA_DISP:-100}" ] && command -v setxkbmap >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1; then
    KB_LAYOUTS="us,ru"
    if [ -f /etc/devinfra/vm.conf ]; then
        CONF_KB="$(grep -E '^VM_KEYBOARD_LAYOUTS=' /etc/devinfra/vm.conf | tail -n1 | cut -d= -f2- | tr -d "\"'\r" || true)"
        if [ -n "$CONF_KB" ]; then
            KB_LAYOUTS="$CONF_KB"
        fi
    fi
    runuser -u dev -- env "DISPLAY=:${XPRA_DISP:-100}" setxkbmap -layout "$KB_LAYOUTS" -option grp:alt_shift_toggle >/dev/null 2>&1 || true
fi
'@
        $resumeB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($resumeSh.Replace("`r`n", "`n")))
        Write-Info "Recovering guest clock, LAN guard, and VPN tunnel on '$VmName' ($ip)..."
        $rc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath `
            -RemoteCommand "sudo SYNC_TZ='$syncTzFlag' XPRA_DISP='$displayNum' python3 -c 'import base64,subprocess,sys; sys.exit(subprocess.run([sys.argv[2]], input=base64.b64decode(sys.argv[1])).returncode)' '$resumeB64' bash"
        if ($rc -ne 0) {
            Write-WarnMsg "Guest resume routine returned exit=$rc. Run '.\run-env.ps1 doctor' to inspect state."
        }

        $xpraPidFile   = Join-Path $Paths.DataDir ("xpra-{0}.pid" -f $VmName)
        $xpraFlagsFile = Join-Path $Paths.DataDir ("xpra-{0}.flags" -f $VmName)
        if ((Test-Path -LiteralPath $xpraPidFile) -or (Test-Path -LiteralPath $xpraFlagsFile)) {
            $reattachArgs = @()
            if (Test-Path -LiteralPath $xpraFlagsFile) {
                $sigRaw = ([string](Get-Content -LiteralPath $xpraFlagsFile -ErrorAction SilentlyContinue | Select-Object -First 1)).Trim()
                $sigParts = $sigRaw.Split([char[]]@('|'))
                if ($sigParts.Count -ge 4) {
                    if ($sigParts[2] -eq "--clipboard=yes") { $reattachArgs += "-Clipboard" }
                    if ($sigParts[3] -eq "--speaker=on")    { $reattachArgs += "-Audio" }
                }
            }
            Write-Info "Re-attaching local Xpra viewer after sleep/wake..."
            & (Join-Path $RepoRoot "app-ctl.ps1") detach
            & (Join-Path $RepoRoot "app-ctl.ps1") attach @reattachArgs
        } else {
            Write-Info "No previous local Xpra viewer session to re-attach (launch apps via .\app-ctl.ps1)."
        }
        Write-Ok "Resume completed for VM '$VmName' ($ip)."
    }

    "down" {
        Stop-DevVm -VmName $VmName
    }

    "status" {
        Assert-HyperVAccess
        $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
        if (-not $vm) {
            Write-WarnMsg "VM '$VmName' does not exist yet. Run '.\run-env.ps1 init'."
            exit 0
        }
        $ip = "(offline)"
        if ($vm.State -eq "Running") {
            try { $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 5 } catch { $ip = "(waiting KVP)" }
        }
        $memMb = [math]::Round($vm.MemoryAssigned / 1MB)
        $snaps = @(Get-VMSnapshot -VMName $VmName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        Write-Host "VM Name:      $($vm.Name)"
        Write-Host "State:        $($vm.State)"
        Write-Host "IP Address:   $ip"
        Write-Host "Assigned RAM: ${memMb} MB (Dynamic $($Config['VM_RAM_MIN_MB'])-$($Config['VM_RAM_MAX_MB']) MB)"
        Write-Host "Checkpoints:  $(if ($snaps.Count -gt 0) { $snaps -join ', ' } else { 'none' })"
    }

    "doctor" {
        $script:docPass = 0
        $script:docWarn = 0
        $script:docFail = 0

        $emitCheck = {
            param([string]$Level, [string]$Name, [string]$Detail, [string]$Hint = "")
            $color = "White"
            switch ($Level) {
                "PASS" { $script:docPass++; $color = "Green" }
                "WARN" { $script:docWarn++; $color = "Yellow" }
                "FAIL" { $script:docFail++; $color = "Red" }
            }
            Write-Host ("[{0}] {1}: {2}" -f $Level, $Name, $Detail) -ForegroundColor $color
            if (-not [string]::IsNullOrWhiteSpace($Hint)) {
                Write-Host ("       Fix: {0}" -f $Hint) -ForegroundColor DarkGray
            }
        }

        Write-Host "=== developer-infra v3.0 Doctor (VM: $VmName) ===" -ForegroundColor Cyan

        # 1. Host checks
        if (Test-InHyperVAdminsGroup) {
            & $emitCheck "PASS" "host.hyperv-access" "Current user has Hyper-V access (non-Admin CLI ready)"
        } else {
            & $emitCheck "FAIL" "host.hyperv-access" "User is not in Hyper-V Administrators (S-1-5-32-578)" ".\run-env.ps1 -Preflight (run once as Administrator, then re-login)"
        }

        $xpraExe = Find-XpraClient -Config $Config
        if (-not [string]::IsNullOrWhiteSpace($xpraExe)) {
            & $emitCheck "PASS" "host.xpra-client" "Found $xpraExe"
        } else {
            & $emitCheck "WARN" "host.xpra-client" "Windows Xpra 6.x client not found" "Install Xpra 6.x or set XPRA_CLIENT_PATH in devvm.env"
        }

        $dataDirSource = if ($Config.ContainsKey("VM_DATA_DIR_SOURCE")) { [string]$Config["VM_DATA_DIR_SOURCE"] } else { "default" }
        & $emitCheck "PASS" "host.vm-datadir" "Resolved VM_DATA_DIR='$($Paths.DataDir)' (source=$dataDirSource)"

        $keysOk = (Test-Path -LiteralPath $Paths.DevKeyPath) -and (Test-Path -LiteralPath $Paths.AdminKeyPath)
        if ($keysOk) {
            [void](Ensure-UsableSshKey -KeyPath $Paths.DevKeyPath)
            [void](Ensure-UsableSshKey -KeyPath $Paths.AdminKeyPath)
            & $emitCheck "PASS" "host.ssh-keys" "dev and vmadmin Ed25519 keys present & ACL-verified in $($Paths.KeysDir)"
        } else {
            & $emitCheck "FAIL" "host.ssh-keys" "Missing dev or vmadmin SSH key under $($Paths.KeysDir)" ".\run-env.ps1 init"
        }

        # Detect stale duplicate key directories (root cause of recurring Permission denied publickey)
        $candDirs = @(
            "C:\devinfra-vm",
            (Expand-HostPath "%USERPROFILE%\.devinfra-vm")
        ) | Select-Object -Unique
        $activeNorm = $Paths.DataDir.TrimEnd('\', '/')
        $staleKeyDirs = @()
        foreach ($cd in $candDirs) {
            if ($cd.TrimEnd('\', '/') -ieq $activeNorm) { continue }
            $kDir = Join-Path $cd "keys"
            $kFile = Join-Path $kDir "${VmName}_dev_ed25519"
            if (Test-Path -LiteralPath $kFile) {
                $staleKeyDirs += $kDir
            }
        }
        if ($staleKeyDirs.Count -gt 0) {
            $rmHint = ($staleKeyDirs | ForEach-Object { "Remove-Item -Recurse -Force '$_'" }) -join "; "
            & $emitCheck "WARN" "host.key-duplicates" "Stale leftover SSH key folder(s) found outside active VM_DATA_DIR: $($staleKeyDirs -join ', ')" "$rmHint (active keys are in $($Paths.KeysDir))"
        } else {
            & $emitCheck "PASS" "host.key-duplicates" "No duplicate/stale SSH key folders detected"
        }

        $vm = $null
        try {
            $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
        } catch {
            & $emitCheck "FAIL" "host.vm-query" "Could not query Hyper-V VM '$VmName': $($_.Exception.Message)" ".\run-env.ps1 -Preflight"
        }

        if (-not $vm) {
            & $emitCheck "FAIL" "host.vm-state" "VM '$VmName' does not exist yet" ".\run-env.ps1 init"
            Write-Host ""
            Write-Host ("Doctor summary: PASS={0} WARN={1} FAIL={2}" -f $script:docPass, $script:docWarn, $script:docFail) -ForegroundColor Red
            exit 1
        }

        try {
            $gsi = Get-VMIntegrationService -VMName $VmName -Name "Guest Service Interface" -ErrorAction SilentlyContinue
            if ($gsi -and $gsi.Enabled) {
                & $emitCheck "WARN" "host.hv-guest-svc" "Unused Hyper-V 'Guest Service Interface' is Enabled (extra host<->guest channel)" ".\run-env.ps1 sync-guest"
            } else {
                & $emitCheck "PASS" "host.hv-guest-svc" "Unused Hyper-V 'Guest Service Interface' is Disabled (minimal host<->guest surface)"
            }
        } catch {
            & $emitCheck "WARN" "host.hv-guest-svc" "Could not query Hyper-V Guest Service Interface: $($_.Exception.Message)" ""
        }

        if ($vm.State -ne "Running") {
            & $emitCheck "WARN" "host.vm-state" "VM '$VmName' is $($vm.State) (guest checks skipped while VM is offline)" ".\run-env.ps1 up"
            Write-Host ""
            $sumColor = if ($script:docFail -gt 0) { "Red" } elseif ($script:docWarn -gt 0) { "Yellow" } else { "Green" }
            Write-Host ("Doctor summary: PASS={0} WARN={1} FAIL={2}" -f $script:docPass, $script:docWarn, $script:docFail) -ForegroundColor $sumColor
            if ($script:docFail -gt 0) { exit 1 } else { exit 0 }
        }

        $memMb = [math]::Round($vm.MemoryAssigned / 1MB)
        $ip = ""
        try {
            $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 15
            & $emitCheck "PASS" "host.vm-state" "Running at $ip (Assigned RAM: ${memMb} MB)"
        } catch {
            & $emitCheck "FAIL" "host.vm-ip" "VM is Running but IP could not be resolved via KVP/ARP" ".\run-env.ps1 console (check networkd / hv-kvp-daemon)"
            Write-Host ""
            Write-Host ("Doctor summary: PASS={0} WARN={1} FAIL={2}" -f $script:docPass, $script:docWarn, $script:docFail) -ForegroundColor Red
            exit 1
        }

        # Check for stale local Xpra clients targeting an outdated VM IP
        $displayNum = ($Config["XPRA_DISPLAY"] -replace '^:', '')
        try {
            $xpraProcs = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue)
            $stalePids = @()
            $activePids = @()
            foreach ($p in $xpraProcs) {
                if ($p.CommandLine -and $p.CommandLine.Contains("ssh://dev@") -and $p.CommandLine.Contains("/${displayNum}")) {
                    if ($p.CommandLine.Contains("ssh://dev@${ip}/${displayNum}")) {
                        $activePids += [int]$p.ProcessId
                    } else {
                        $stalePids += [int]$p.ProcessId
                    }
                }
            }
            if ($stalePids.Count -gt 0) {
                & $emitCheck "WARN" "host.xpra-viewer" "Stale Xpra client PID(s) targeting an old VM IP: $($stalePids -join ', ')" ".\app-ctl.ps1 detach; .\app-ctl.ps1 attach"
            } elseif ($activePids.Count -gt 0) {
                & $emitCheck "PASS" "host.xpra-viewer" "Active local Xpra client PID(s): $($activePids -join ', ') -> ${ip}:${displayNum}"
            } else {
                & $emitCheck "PASS" "host.xpra-viewer" "No local Xpra viewer attached (launch any app via .\app-ctl.ps1)"
            }
        } catch {
            # Best effort WMI check
        }

        # 2. Guest SSH & privilege boundary check (as unprivileged dev)
        $devSshRc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "true" -Quiet
        if ($devSshRc -ne 0) {
            & $emitCheck "FAIL" "guest.ssh-dev" "SSH login as unprivileged user 'dev' failed (exit=$devSshRc)" ".\run-env.ps1 shell -Admin (check sshd / dev_ed25519 / VM_DATA_DIR in devvm.env)"
        } else {
            & $emitCheck "PASS" "guest.ssh-dev" "SSH login as unprivileged user 'dev' succeeded"
            $devSudoRc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "sudo -n true" -Quiet
            if ($devSudoRc -eq 0) {
                & $emitCheck "FAIL" "guest.priv-boundary" "SECURITY: user 'dev' unexpectedly succeeded with 'sudo -n true'" "Inspect /etc/sudoers.d/ as vmadmin"
            } elseif ($devSudoRc -eq 255) {
                & $emitCheck "WARN" "guest.priv-boundary" "SSH transport error (exit=255) while verifying sudo restriction for 'dev'" "Re-run .\run-env.ps1 doctor"
            } else {
                & $emitCheck "PASS" "guest.priv-boundary" "Unprivileged user 'dev' has zero sudo privileges (sudo -n true exit=$devSudoRc)"
            }
        }

        # 3. Batched guest health probe via vmadmin
        $pyDoc = @'
import os, pathlib, re, shutil, subprocess, sys

disp = sys.argv[2]

def emit(level, name, detail, hint=""):
    print(f"CHECK|{level}|{name}|{detail}|{hint}")

def run(cmd):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False)
    except FileNotFoundError:
        return subprocess.CompletedProcess(cmd, 127, "", "not found")

vm_conf_vals = {}
vm_conf_path = pathlib.Path("/etc/devinfra/vm.conf")
if vm_conf_path.is_file():
    for raw in vm_conf_path.read_text(errors="ignore").splitlines():
        s = raw.strip()
        if s and not s.startswith("#") and "=" in s:
            k, v = s.split("=", 1)
            vm_conf_vals[k.strip()] = v.strip().strip('"').strip("'")

# 1. DEVINFRA_VM_LAN_GUARD
lg_out = run(["iptables", "-t", "mangle", "-S", "DEVINFRA_VM_LAN_OUT"])
lg_in  = run(["iptables", "-t", "mangle", "-S", "DEVINFRA_VM_LAN_IN"])
if vm_conf_vals.get("VM_BLOCK_HOST_LAN", "1") == "0":
    emit("WARN", "guest.lan-guard", "DEVINFRA_VM_LAN_GUARD disabled by VM_BLOCK_HOST_LAN=0 in /etc/devinfra/vm.conf", "Set VM_BLOCK_HOST_LAN=1 if LAN isolation is desired")
elif lg_out.returncode == 0 and lg_in.returncode == 0 and "DROP" in lg_out.stdout:
    emit("PASS", "guest.lan-guard", "mangle DEVINFRA_VM_LAN_OUT/IN active (RFC1918 LAN blocked)")
else:
    emit("FAIL", "guest.lan-guard", "DEVINFRA_VM_LAN_GUARD mangle chains missing or inactive", ".\\run-env.ps1 sync-guest")

# 2. Xpra server & policy
xpra_env_path = pathlib.Path("/etc/devinfra/xpra.env")
clip_pol = "unknown"
spk_pol  = "unknown"
if xpra_env_path.is_file():
    for line in xpra_env_path.read_text(errors="ignore").splitlines():
        s = line.strip()
        if s.startswith("XPRA_CLIPBOARD_FLAG="):
            clip_pol = s.split("=", 1)[1]
        elif s.startswith("XPRA_SPEAKER_FLAG="):
            spk_pol = s.split("=", 1)[1]

rdir = ""
try:
    import pwd
    rdir = f"/run/user/{pwd.getpwnam('dev').pw_uid}"
except Exception:
    rdir = "/run/user/1001"

xpra_unit = run(["runuser", "-u", "dev", "--", "env", f"XDG_RUNTIME_DIR={rdir}",
                 f"DBUS_SESSION_BUS_ADDRESS=unix:path={rdir}/bus",
                 "systemctl", "--user", "is-active", f"xpra@{disp}.service"])
xpra_sock = pathlib.Path(f"/tmp/.X11-unix/X{disp}").is_socket()
if xpra_unit.returncode == 0 and xpra_sock:
    cli = run(["runuser", "-u", "dev", "--", "env", f"XDG_RUNTIME_DIR={rdir}",
               f"DBUS_SESSION_BUS_ADDRESS=unix:path={rdir}/bus",
               "/usr/local/bin/app-ctl", "clients"])
    cnt = cli.stdout.strip() if cli.returncode == 0 and cli.stdout.strip().isdigit() else "?"
    emit("PASS", "guest.xpra", f"xpra@{disp}.service active, socket live, clients={cnt}, policy=({clip_pol}, {spk_pol})")
elif not shutil.which("xpra"):
    emit("FAIL", "guest.xpra", "xpra is not installed in guest", "Install xpra via vmadmin or run .\\run-env.ps1 sync-guest")
else:
    emit("WARN", "guest.xpra", f"xpra@{disp}.service state={xpra_unit.stdout.strip() or 'inactive'} sock={xpra_sock} (starts on demand when launching an app)", ".\\app-ctl.ps1 waterfox")

# 3. Waterfox default browser + VPN-guard dialog
missing_browser_bits = []
if not os.access("/usr/local/bin/devinfra-open-url", os.X_OK):
    missing_browser_bits.append("devinfra-open-url")
if not shutil.which("xdg-open"):
    missing_browser_bits.append("xdg-utils")
if not shutil.which("zenity"):
    missing_browser_bits.append("zenity")
if not pathlib.Path("/usr/share/applications/devinfra-waterfox-guard.desktop").is_file():
    missing_browser_bits.append("desktop-entry")
mime_ok = False
for mp in ("/etc/xdg/mimeapps.list", "/home/dev/.config/mimeapps.list"):
    p = pathlib.Path(mp)
    if p.is_file() and "devinfra-waterfox-guard.desktop" in p.read_text(errors="ignore"):
        mime_ok = True
        break
if not mime_ok:
    missing_browser_bits.append("mimeapps.list")
if os.path.realpath("/usr/bin/x-www-browser") != "/usr/local/bin/devinfra-open-url":
    missing_browser_bits.append("x-www-browser-alternative")
if not missing_browser_bits:
    emit("PASS", "guest.default-browser", "Waterfox VPN-guard registered (devinfra-open-url + xdg-open + zenity + mimeapps + x-www-browser)")
else:
    emit("WARN", "guest.default-browser", "Missing/misconfigured components: " + ", ".join(missing_browser_bits), ".\\run-env.ps1 sync-guest")

# 4. Clock sync (chronyc)
chr_res = run(["chronyc", "tracking"])
if chr_res.returncode == 0:
    m = re.search(r"System time\s*:\s*([0-9.]+)\s+seconds\s+(fast|slow)", chr_res.stdout)
    if m:
        offset = float(m.group(1))
        direction = m.group(2)
        if offset >= 5.0:
            emit("WARN", "guest.clock", f"Clock drift {offset:.3f}s {direction} (can break TLS/VPN after host sleep)", ".\\run-env.ps1 resume")
        else:
            emit("PASS", "guest.clock", f"chrony synced (offset {offset:.4f}s {direction})")
    else:
        emit("PASS", "guest.clock", "chronyd active")
else:
    emit("WARN", "guest.clock", "chronyc tracking unavailable", "sudo systemctl enable --now chrony")

# 5. Root disk space & zram
st = os.statvfs("/")
total_gb = (st.f_blocks * st.f_frsize) / (1024 ** 3)
avail_gb = (st.f_bavail * st.f_frsize) / (1024 ** 3)
used_pct = int(round((1.0 - (st.f_bfree / max(st.f_blocks, 1))) * 100))
if used_pct >= 92:
    emit("FAIL", "guest.disk", f"Root / critically full: {used_pct}% used ({avail_gb:.1f} GB free of {total_gb:.1f} GB)", "Clean /home/dev/Downloads or apt cache (sudo apt-get clean)")
elif used_pct >= 80:
    emit("WARN", "guest.disk", f"Root / high usage: {used_pct}% used ({avail_gb:.1f} GB free of {total_gb:.1f} GB)", "Free disk space or expand VHDX")
else:
    emit("PASS", "guest.disk", f"Root / healthy: {used_pct}% used ({avail_gb:.1f} GB free of {total_gb:.1f} GB)")

# 6. ubuntu-vpn (forward-compatible: host-vpn or devinfra-vpn)
vpn_ctl_path = shutil.which("vpn-ctl") or next(
    (p for p in ("/usr/local/bin/vpn-ctl", "/usr/local/sbin/vpn-ctl") if os.access(p, os.X_OK)),
    None,
)
active_svc = ""
for unit in ("host-vpn.service", "devinfra-vpn.service", "devinfra-vpn.target", "sing-box.service"):
    if run(["systemctl", "is-active", "--quiet", unit]).returncode == 0:
        active_svc = unit
        break
tun_iface = ""
ip_res = run(["ip", "-o", "link", "show"])
for line in ip_res.stdout.splitlines():
    parts = line.split(": ")
    if len(parts) >= 2:
        iface = parts[1].split("@")[0]
        if re.match(r"^(sing-tun|tun[0-9]+|utun[0-9]+|wg[0-9]+)$", iface):
            tun_iface = iface
            break
vpn_mode = ""
for mf in ("/run/host-vpn/mode", "/run/devinfra-vpn/mode"):
    p = pathlib.Path(mf)
    if p.is_file():
        vpn_mode = p.read_text(errors="ignore").strip()
        break

if not vpn_ctl_path and not active_svc:
    emit("WARN", "guest.ubuntu-vpn", "ubuntu-vpn not installed yet", ".\\vpn-ctl.ps1 setup")
elif vpn_mode == "direct":
    emit("WARN", "guest.ubuntu-vpn", f"ubuntu-vpn is in DIRECT mode (bypass active; svc={active_svc or 'none'})", ".\\vpn-ctl.ps1 strict")
elif tun_iface:
    emit("PASS", "guest.ubuntu-vpn", f"Tunnel active (iface={tun_iface}, svc={active_svc or 'ok'}, mode={vpn_mode or 'strict'})")
else:
    emit("FAIL", "guest.ubuntu-vpn", f"vpn-ctl installed, but no active TUN interface (svc={active_svc or 'inactive'})", ".\\vpn-ctl.ps1 restart (or .\\vpn-ctl.ps1 status)")

# 7. Required v3.0 guest scripts
expected_bins = [
    "/usr/local/bin/app-ctl",
    "/usr/local/bin/devinfra-open-url",
    "/usr/local/sbin/devinfra-app-install.sh",
    "/usr/local/sbin/devinfra-lan-guard.sh",
    "/usr/local/sbin/install-waterfox.sh",
    "/usr/local/sbin/sync-exit-tz.sh",
]
missing_bins = [b for b in expected_bins if not os.access(b, os.X_OK)]
if not missing_bins:
    emit("PASS", "guest.scripts", f"All {len(expected_bins)} v3.0 guest scripts present and executable")
else:
    emit("WARN", "guest.scripts", "Missing/non-exec guest scripts: " + ", ".join(missing_bins), ".\\run-env.ps1 sync-guest")

# 8. IPv6 leak hardening (non-loopback NICs disabled by default)
ipv6_want = vm_conf_vals.get("VM_DISABLE_IPV6", "1")
ipv6_def_p = pathlib.Path("/proc/sys/net/ipv6/conf/default/disable_ipv6")
ipv6_all_p = pathlib.Path("/proc/sys/net/ipv6/conf/all/disable_ipv6")
ipv6_lo_p  = pathlib.Path("/proc/sys/net/ipv6/conf/lo/disable_ipv6")
ipv6_def = ipv6_def_p.read_text(errors="ignore").strip() if ipv6_def_p.is_file() else ""
ipv6_all = ipv6_all_p.read_text(errors="ignore").strip() if ipv6_all_p.is_file() else ""
ipv6_lo  = ipv6_lo_p.read_text(errors="ignore").strip() if ipv6_lo_p.is_file() else ""
if ipv6_want == "0":
    emit("WARN", "guest.ipv6", f"IPv6 hardening disabled by VM_DISABLE_IPV6=0 (all={ipv6_all}, default={ipv6_def})", "Set VM_DISABLE_IPV6=1 in devvm.env and run .\\run-env.ps1 sync-guest")
elif ipv6_def == "1" and ipv6_all == "1":
    emit("PASS", "guest.ipv6", f"Non-loopback IPv6 disabled (all=1, default=1, lo={ipv6_lo or '?'})")
else:
    emit("WARN", "guest.ipv6", f"IPv6 still enabled on non-loopback NICs (all={ipv6_all or '?'}, default={ipv6_def or '?'})", ".\\run-env.ps1 sync-guest")

# 9. Keyboard layout tooling (us,ru Alt+Shift toggle on Xpra)
kb_layouts = vm_conf_vals.get("VM_KEYBOARD_LAYOUTS", "us,ru")
if shutil.which("setxkbmap"):
    emit("PASS", "guest.keyboard", f"setxkbmap installed (configured layouts='{kb_layouts}', toggle=Alt+Shift)")
else:
    emit("WARN", "guest.keyboard", f"setxkbmap missing (cannot switch '{kb_layouts}' layouts in Xpra)", ".\\run-env.ps1 sync-guest")
'@
        $pyDocB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyDoc.Replace("`r`n", "`n")))
        $ssh = (Get-Command ssh.exe).Source
        $sshArgs = @(Get-SshBaseArgs -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath) + @(
            "vmadmin@${ip}",
            "sudo python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyDocB64' '$displayNum'"
        )
        $prevEap = $ErrorActionPreference
        $prevOutEnc = $null
        $ErrorActionPreference = "Continue"
        try {
            try {
                $prevOutEnc = [Console]::OutputEncoding
                [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
            } catch {
                $prevOutEnc = $null
            }
            $docOut = @(& $ssh @sshArgs 2>&1)
            $docRc = $LASTEXITCODE
        } finally {
            if ($null -ne $prevOutEnc) {
                try { [Console]::OutputEncoding = $prevOutEnc } catch {}
            }
            $ErrorActionPreference = $prevEap
        }

        if ($docRc -ne 0) {
            & $emitCheck "FAIL" "guest.ssh-probe" "Guest doctor probe failed via vmadmin SSH (exit=$docRc)" ".\run-env.ps1 shell -Admin"
        } else {
            foreach ($rawLine in $docOut) {
                $line = [string]$rawLine
                if ($line -like "CHECK|*") {
                    $parts = $line.Split([char[]]@('|'), 5)
                    if ($parts.Count -ge 4) {
                        $hintVal = if ($parts.Count -ge 5) { $parts[4] } else { "" }
                        & $emitCheck $parts[1] $parts[2] $parts[3] $hintVal
                    }
                }
            }
        }

        Write-Host ""
        $sumColor = if ($script:docFail -gt 0) { "Red" } elseif ($script:docWarn -gt 0) { "Yellow" } else { "Green" }
        Write-Host ("Doctor summary: PASS={0} WARN={1} FAIL={2}" -f $script:docPass, $script:docWarn, $script:docFail) -ForegroundColor $sumColor
        if ($script:docFail -gt 0) {
            exit 1
        }
    }

    "shell" {
        Assert-HyperVAccess
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90
        $sshUser = if ($Admin) { "vmadmin" } else { "dev" }
        $sshKey  = if ($Admin) { $Paths.AdminKeyPath } else { $Paths.DevKeyPath }
        Write-Info "Connecting to interactive shell ${sshUser}@${ip}..."
        Invoke-VmSshInteractive -Ip $ip -User $sshUser -KeyPath $sshKey -KnownHostsPath $Paths.KnownHostsPath
        exit ([int]$LASTEXITCODE)
    }

    "exec" {
        if ([string]::IsNullOrWhiteSpace($Target)) {
            throw "Specify a command to run inside VM: .\run-env.ps1 exec agy   or   .\run-env.ps1 exec `"cd ~/proj && agy`""
        }
        Assert-HyperVAccess
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90
        $sshUser = if ($Admin) { "vmadmin" } else { "dev" }
        $sshKey  = if ($Admin) { $Paths.AdminKeyPath } else { $Paths.DevKeyPath }

        if ($ExtraArgs -and $ExtraArgs.Count -gt 0) {
            $allTokens = @($Target) + @($ExtraArgs)
            $escapedTokens = @($allTokens | ForEach-Object {
                "'" + ([string]$_).Replace("'", "'`"'`"'") + "'"
            })
            $cmdText = $escapedTokens -join " "
        } else {
            $cmdText = $Target
        }

        $pyExec = @'
import base64, os, sys
cmd = base64.b64decode(sys.argv[2]).decode("utf-8")
disp = sys.argv[3] if len(sys.argv) > 3 else ""
if disp:
    os.environ["DISPLAY"] = disp
    os.environ["BROWSER"] = "/usr/local/bin/devinfra-open-url"
os.execvp("/bin/bash", ["bash", "-lc", cmd])
'@
        $pyExecB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyExec.Replace("`r`n", "`n")))
        $cmdB64    = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($cmdText))
        $dispArg   = if ($Admin) { "" } else { ":" + ($Config["XPRA_DISPLAY"] -replace '^:', '') }
        $remoteCmd = "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyExecB64' '$cmdB64' '$dispArg'"

        $useTty = -not $NoTty
        if ($useTty) {
            Invoke-VmSshInteractive -Ip $ip -User $sshUser -KeyPath $sshKey -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $remoteCmd
            exit ([int]$LASTEXITCODE)
        } else {
            $rc = Invoke-VmSsh -Ip $ip -User $sshUser -KeyPath $sshKey -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $remoteCmd
            exit $rc
        }
    }

    "console" {
        Assert-HyperVAccess
        Connect-DevVmCom1 -PipePath $Config["VM_COM1_PIPE"]
    }

    "snap" {
        $snapName = if ([string]::IsNullOrWhiteSpace($Target)) {
            "manual-" + ([DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss"))
        } else {
            $Target
        }
        New-DevVmSnapshot -VmName $VmName -SnapshotName $snapName -Live:$Live
    }

    "rollback" {
        if ([string]::IsNullOrWhiteSpace($Target)) {
            throw "Specify checkpoint name: .\run-env.ps1 rollback <name> (e.g. clean-base)"
        }
        Restore-DevVmSnapshot -Config $Config -Paths $Paths -SnapshotName $Target
    }

    "sync-guest" {
        Assert-HyperVAccess
        try {
            Disable-VMIntegrationService -VMName $VmName -Name "Guest Service Interface" -ErrorAction SilentlyContinue
        } catch {
            # Non-fatal if already disabled or unsupported
        }
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90
        Wait-VmSshReady -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120

        $guestRoot = Join-Path $RepoRoot "vm\guest"
        $syncManifest = @(
            @{ src = "bin\devinfra-lan-guard.sh";             dst = "/usr/local/sbin/devinfra-lan-guard.sh";                       mode = "0755" }
            @{ src = "bin\app-ctl";                           dst = "/usr/local/bin/app-ctl";                                      mode = "0755" }
            @{ src = "bin\devinfra-open-url";                 dst = "/usr/local/bin/devinfra-open-url";                            mode = "0755" }
            @{ src = "desktop\devinfra-waterfox-guard.desktop"; dst = "/usr/share/applications/devinfra-waterfox-guard.desktop";   mode = "0644" }
            @{ src = "bin\devinfra-app-install.sh";           dst = "/usr/local/sbin/devinfra-app-install.sh";                     mode = "0755" }
            @{ src = "bin\install-waterfox.sh";               dst = "/usr/local/sbin/install-waterfox.sh";                         mode = "0755" }
            @{ src = "bin\sync-exit-tz.sh";                   dst = "/usr/local/sbin/sync-exit-tz.sh";                             mode = "0755" }
            @{ src = "systemd\devinfra-lan-guard.service";    dst = "/etc/systemd/system/devinfra-lan-guard.service";              mode = "0644" }
            @{ src = "systemd\90-devinfra-lan-guard";         dst = "/etc/networkd-dispatcher/routable.d/90-devinfra-lan-guard";   mode = "0755" }
            @{ src = "systemd\xpra@.service";                 dst = "/etc/systemd/user/xpra@.service";                             mode = "0644" }
            @{ src = "xpra\xorg.conf";                        dst = "/etc/devinfra/xpra-xorg.conf";                                mode = "0644" }
            @{ src = "bin\devinfra-xpra-xserver";             dst = "/usr/local/bin/devinfra-xpra-xserver";                        mode = "0755" }
            @{ src = "waterfox\policies.balanced.json";       dst = "/etc/devinfra/waterfox/policies.balanced.json";               mode = "0644" }
            @{ src = "waterfox\policies.strict-rfp.json";     dst = "/etc/devinfra/waterfox/policies.strict-rfp.json";             mode = "0644" }
        )

        $payloadItems = @()
        foreach ($item in $syncManifest) {
            $fullSrc = Join-Path $guestRoot $item.src
            $payloadItems += @{
                dst  = $item.dst
                mode = $item.mode
                b64  = Read-GuestFileBase64 -FilePath $fullSrc
            }
        }
        $payloadJson = ($payloadItems | ConvertTo-Json -Compress -Depth 4)

        $pySync = @'
import base64, json, os, pathlib, pwd, shutil, subprocess, sys

items = json.loads(sys.stdin.read())
xpra_restart_needed = False
xpra_watch_paths = {
    "/etc/systemd/user/xpra@.service",
    "/etc/devinfra/xpra-xorg.conf",
    "/usr/local/bin/devinfra-xpra-xserver",
}
for it in items:
    dst = pathlib.Path(it["dst"])
    dst.parent.mkdir(parents=True, exist_ok=True)
    data = base64.b64decode(it["b64"])
    old_data = dst.read_bytes() if dst.is_file() else None
    if str(dst) in xpra_watch_paths and old_data != data:
        xpra_restart_needed = True
    dst.write_bytes(data)
    os.chown(dst, 0, 0)
    os.chmod(dst, int(it["mode"], 8))
    print(f"SYNCED {it['mode']} {dst}")

# Remove only genuine shadowing unit copies (on Ubuntu 24.04 /etc/xdg/systemd/user symlinks to /etc/systemd/user!)
canonical_xpra_unit = pathlib.Path("/etc/systemd/user/xpra@.service")
for shadow_unit in (
    pathlib.Path("/etc/xdg/systemd/user/xpra@.service"),
    pathlib.Path("/home/dev/.config/systemd/user/xpra@.service"),
):
    if shadow_unit.exists() or shadow_unit.is_symlink():
        try:
            if canonical_xpra_unit.exists() and os.path.samefile(shadow_unit, canonical_xpra_unit):
                continue
        except OSError:
            pass
        shadow_unit.unlink()
        xpra_restart_needed = True
        print(f"REMOVED_SHADOW_UNIT {shadow_unit}")

# Enable scoped loopback-only SSH tunnel for Xpra (PermitOpen 127.0.0.1:14599; zero LAN/remote forwarding; no Match block before UsePAM)
sshd_dropin = pathlib.Path("/etc/ssh/sshd_config.d/99-devinfra-hardening.conf")
sshd_dropin.parent.mkdir(parents=True, exist_ok=True)
sshd_existed = sshd_dropin.is_file()
sshd_cur = sshd_dropin.read_text(errors="ignore") if sshd_existed else ""
if (
    ("AllowTcpForwarding local" not in sshd_cur)
    or ("PermitOpen 127.0.0.1:14599" not in sshd_cur)
    or ("AllowStreamLocalForwarding local" in sshd_cur)
    or ("Match User dev" in sshd_cur)
):
    sshd_new = (
        "# Hardened SSH configuration for developer-infra v3.0\n"
        "PermitRootLogin no\n"
        "PasswordAuthentication no\n"
        "KbdInteractiveAuthentication no\n"
        "ChallengeResponseAuthentication no\n"
        "PubkeyAuthentication yes\n"
        "AllowUsers dev vmadmin\n"
        "X11Forwarding no\n"
        "AllowTcpForwarding local\n"
        "PermitOpen 127.0.0.1:14599\n"
        "AllowStreamLocalForwarding no\n"
        "AllowAgentForwarding no\n"
        "PermitTunnel no\n"
        "ClientAliveInterval 30\n"
        "ClientAliveCountMax 3\n"
    )
    backup = sshd_cur
    sshd_dropin.write_text(sshd_new)
    os.chown(sshd_dropin, 0, 0)
    os.chmod(sshd_dropin, 0o644)
    chk = subprocess.run(["sshd", "-t"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=False)
    if chk.returncode == 0:
        subprocess.run(["systemctl", "try-reload-or-restart", "ssh"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        print("CONFIGURED_SSH_TUNNEL PermitOpen=127.0.0.1:14599")
    else:
        if sshd_existed:
            sshd_dropin.write_text(backup)
        else:
            sshd_dropin.unlink(missing_ok=True)
        print(f"WARN: sshd -t failed after SSH tunnel update, reverted: {chk.stderr.strip()}")

# P0-2: Ensure root-owned /etc/devinfra/xpra.env exists; safely migrate valid clipboard opt-in if present
sys_xpra_env = pathlib.Path("/etc/devinfra/xpra.env")
old_dev_env = pathlib.Path("/home/dev/.config/devinfra/xpra.env")
if not sys_xpra_env.exists():
    clip_flag = "--clipboard=no"
    if old_dev_env.is_file():
        for raw in old_dev_env.read_text(errors="ignore").splitlines():
            if raw.strip() == "XPRA_CLIPBOARD_FLAG=--clipboard=yes":
                clip_flag = "--clipboard=yes"
                break
    sys_xpra_env.parent.mkdir(parents=True, exist_ok=True)
    sys_xpra_env.write_text(
        "# Managed by vmadmin (root:root 0644) - unprivileged dev cannot modify server flags.\n"
        f"XPRA_CLIPBOARD_FLAG={clip_flag}\n"
        "XPRA_SPEAKER_FLAG=--speaker=off\n"
    )
    os.chown(sys_xpra_env, 0, 0)
    os.chmod(sys_xpra_env, 0o644)
    print(f"CREATED {sys_xpra_env} ({clip_flag}, --speaker=off)")

disable_ipv6 = sys.argv[2] if len(sys.argv) > 2 else "1"
kb_layouts = sys.argv[3] if len(sys.argv) > 3 else "us,ru"
disp = sys.argv[4] if len(sys.argv) > 4 else "100"

bbr_modules = pathlib.Path("/etc/modules-load.d/90-devinfra-bbr.conf")
bbr_modules.parent.mkdir(parents=True, exist_ok=True)
bbr_modules.write_text(
    "# Load TCP BBR congestion control and Fair Queueing scheduler on boot (avoids Hyper-V hv_netvsc cubic false retransmits)\n"
    "tcp_bbr\n"
    "sch_fq\n"
)
os.chown(bbr_modules, 0, 0)
os.chmod(bbr_modules, 0o644)

perf_sysctl = pathlib.Path("/etc/sysctl.d/90-devinfra-perf.conf")
perf_sysctl.parent.mkdir(parents=True, exist_ok=True)
perf_sysctl.write_text(
    "# Lean interactive GUI / Xpra VM tuning (prevent zram thrashing + local TCP frame jitter)\n"
    "vm.swappiness=15\n"
    "vm.vfs_cache_pressure=50\n"
    "vm.dirty_background_ratio=5\n"
    "vm.dirty_ratio=15\n"
    "net.core.default_qdisc=fq\n"
    "net.ipv4.tcp_congestion_control=bbr\n"
    "net.ipv4.tcp_slow_start_after_idle=0\n"
    "net.ipv4.tcp_autocorking=0\n"
    "net.ipv4.tcp_no_metrics_save=1\n"
    "net.core.rmem_max=16777216\n"
    "net.core.wmem_max=16777216\n"
    "net.ipv4.tcp_rmem=4096 262144 16777216\n"
    "net.ipv4.tcp_wmem=4096 262144 16777216\n"
)
os.chown(perf_sysctl, 0, 0)
os.chmod(perf_sysctl, 0o644)

ipv6_sysctl = pathlib.Path("/etc/sysctl.d/91-devinfra-ipv6.conf")
if disable_ipv6 == "1":
    ipv6_sysctl.write_text(
        "# Disable IPv6 on external/virtual NICs to reduce dual-stack leak surface (keep lo ::1)\n"
        "net.ipv6.conf.all.disable_ipv6=1\n"
        "net.ipv6.conf.default.disable_ipv6=1\n"
        "net.ipv6.conf.lo.disable_ipv6=0\n"
    )
    os.chown(ipv6_sysctl, 0, 0)
    os.chmod(ipv6_sysctl, 0o644)
    print("CONFIGURED_IPV6_HARDENING disabled=1 (lo=0)")
else:
    if ipv6_sysctl.exists():
        ipv6_sysctl.unlink()
    subprocess.run(["sysctl", "-w", "net.ipv6.conf.all.disable_ipv6=0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    subprocess.run(["sysctl", "-w", "net.ipv6.conf.default.disable_ipv6=0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    print("CONFIGURED_IPV6_HARDENING disabled=0")

for kmod in ("tcp_bbr", "sch_fq"):
    subprocess.run(["modprobe", kmod], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
subprocess.run(["sysctl", "--system"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)

# Switch live qdisc on active primary interface immediately (sysctl default_qdisc alone only applies on NIC bring-up)
primary_iface = "eth0"
try:
    rt = subprocess.run(["ip", "route", "show", "default"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    for rline in (rt.stdout or "").splitlines():
        toks = rline.split()
        if "dev" in toks:
            idx = toks.index("dev")
            if idx + 1 < len(toks) and toks[idx + 1]:
                primary_iface = toks[idx + 1]
                break
except Exception:
    pass
if shutil.which("tc"):
    tc_res = subprocess.run(["tc", "qdisc", "replace", "dev", primary_iface, "root", "fq"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=False)
    if tc_res.returncode == 0:
        print(f"CONFIGURED_TCP_BBR iface={primary_iface} qdisc=fq cc=bbr")
    else:
        print(f"WARN: tc qdisc replace dev {primary_iface} root fq returned {tc_res.returncode}: {(tc_res.stderr or '').strip()}")

# Allow user@<uid>.service (xpra@100.service + Xorg) to run at Nice=-5 without granting sudo to dev
user_nice_dropin = pathlib.Path("/etc/systemd/system/user@.service.d/90-devinfra-nice.conf")
user_nice_dropin.parent.mkdir(parents=True, exist_ok=True)
nice_dropin_content = (
    "# Allow user@<uid>.service (xpra@100.service + Xorg) to run at Nice=-5\n"
    "[Service]\n"
    "LimitNICE=-5\n"
)
if (not user_nice_dropin.is_file()) or (user_nice_dropin.read_text(errors="ignore") != nice_dropin_content):
    user_nice_dropin.write_text(nice_dropin_content)
    os.chown(user_nice_dropin, 0, 0)
    os.chmod(user_nice_dropin, 0o644)
    xpra_restart_needed = True
    print(f"CONFIGURED_USER_SLICE_NICE {user_nice_dropin} (LimitNICE=-5)")

pam_nice = pathlib.Path("/etc/security/limits.d/90-devinfra-nice.conf")
pam_nice.parent.mkdir(parents=True, exist_ok=True)
pam_nice_content = (
    "# Allow unprivileged GUI user dev to schedule xpra/Xorg down to Nice=-5\n"
    "dev - nice -5\n"
)
if (not pam_nice.is_file()) or (pam_nice.read_text(errors="ignore") != pam_nice_content):
    pam_nice.write_text(pam_nice_content)
    os.chown(pam_nice, 0, 0)
    os.chmod(pam_nice, 0o644)

# Persist preempt=full in GRUB (survives 50-cloudimg-settings.cfg) + best-effort live debugfs switch
grub_preempt = pathlib.Path("/etc/default/grub.d/90-devinfra-preempt.cfg")
grub_preempt_content = (
    "# Enable full kernel preemption on stock Ubuntu PREEMPT_DYNAMIC kernel for low-latency Xpra GUI\n"
    'GRUB_CMDLINE_LINUX="${GRUB_CMDLINE_LINUX:+$GRUB_CMDLINE_LINUX }preempt=full"\n'
)
grub_cfg = pathlib.Path("/boot/grub/grub.cfg")
grub_needs_update = False
if grub_preempt.parent.is_dir():
    if (not grub_preempt.is_file()) or (grub_preempt.read_text(errors="ignore") != grub_preempt_content):
        grub_preempt.write_text(grub_preempt_content)
        os.chown(grub_preempt, 0, 0)
        os.chmod(grub_preempt, 0o644)
        grub_needs_update = True
    elif grub_cfg.is_file() and ("preempt=full" not in grub_cfg.read_text(errors="ignore")):
        grub_needs_update = True
    if grub_needs_update and shutil.which("update-grub"):
        ug = subprocess.run(["update-grub"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=False)
        if ug.returncode == 0:
            print("CONFIGURED_GRUB_PREEMPT preempt=full")
        else:
            print(f"WARN: update-grub returned {ug.returncode}: {(ug.stderr or '').strip()}")

try:
    sched_preempt = pathlib.Path("/sys/kernel/debug/sched/preempt")
    if not sched_preempt.exists():
        subprocess.run(["mount", "-t", "debugfs", "debugfs", "/sys/kernel/debug"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    if sched_preempt.exists():
        cur_preempt = sched_preempt.read_text(errors="ignore")
        if "(full)" not in cur_preempt:
            sched_preempt.write_text("full\n")
            print("ENABLED_LIVE_PREEMPT full")
except Exception as exc:
    print(f"INFO: live debugfs preempt switch skipped (UEFI Secure Boot lockdown or debugfs unavailable: {exc}); GRUB preempt=full will activate on VM reboot")
subprocess.run(
    ["systemctl", "disable", "--now",
     "apt-daily.timer", "apt-daily-upgrade.timer", "motd-news.timer",
     "snapd.service", "snapd.socket", "xpra.socket", "xpra-proxy.service",
     "unattended-upgrades.service", "fwupd.service", "ModemManager.service",
     "udisks2.service", "multipathd.service", "multipathd.socket", "packagekit.service"],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
)

subprocess.run(["systemctl", "daemon-reload"], check=False)
subprocess.run(["/usr/local/sbin/devinfra-lan-guard.sh", "apply"], check=True)
wf_preset = "balanced"
bootstrap_proxy = ""
vm_conf = pathlib.Path("/etc/devinfra/vm.conf")
vm_conf_lines = vm_conf.read_text(errors="ignore").splitlines() if vm_conf.is_file() else []
updated_keys = {"VM_DISABLE_IPV6": disable_ipv6, "VM_KEYBOARD_LAYOUTS": kb_layouts}
seen_keys = set()
new_conf_lines = []
for raw in vm_conf_lines:
    s = raw.strip()
    if s.startswith("WATERFOX_PRIVACY_PRESET="):
        cand = s.split("=", 1)[1].strip().strip('"').strip("'")
        if cand in ("balanced", "strict-rfp"):
            wf_preset = cand
    elif s.startswith("VM_BOOTSTRAP_PROXY="):
        bootstrap_proxy = s.split("=", 1)[1].strip().strip('"').strip("'")
    replaced = False
    for uk, uv in updated_keys.items():
        if s.startswith(uk + "="):
            new_conf_lines.append(f"{uk}={uv}")
            seen_keys.add(uk)
            replaced = True
            break
    if not replaced:
        new_conf_lines.append(raw)
for uk, uv in updated_keys.items():
    if uk not in seen_keys:
        new_conf_lines.append(f"{uk}={uv}")
vm_conf.parent.mkdir(parents=True, exist_ok=True)
vm_conf.write_text("\n".join(new_conf_lines).rstrip() + "\n")
os.chown(vm_conf, 0, 0)
os.chmod(vm_conf, 0o644)
if pathlib.Path("/usr/local/sbin/install-waterfox.sh").is_file():
    subprocess.run(["/usr/local/sbin/install-waterfox.sh", "--apply-policy", wf_preset], check=False)
try:
    dev_pw = pwd.getpwnam("dev")
    dev_uid, dev_gid = dev_pw.pw_uid, dev_pw.pw_gid
    kr_dir = pathlib.Path("/home/dev/.local/share/keyrings")
    kr_file = kr_dir / "Default_keyring.keyring"
    if not kr_file.exists():
        kr_dir.mkdir(parents=True, exist_ok=True)
        os.chown(kr_dir, dev_uid, dev_gid)
        os.chmod(kr_dir, 0o700)
        (kr_dir / "default").write_text("Default_keyring")
        kr_file.write_text(
            "[keyring]\n"
            "display-name=Default keyring\n"
            "ctime=0\n"
            "mtime=0\n"
            "lock-on-idle=false\n"
            "lock-after=false\n"
        )
        for p_kr in (kr_dir / "default", kr_file):
            os.chown(p_kr, dev_uid, dev_gid)
            os.chmod(p_kr, 0o600)
        print(f"CREATED {kr_file} (unlocked headless dev keyring)")

    # Configure Waterfox VPN-guard as default browser (xdg-open, mimeapps.list, x-www-browser)
    browser_mimes = [
        ("x-scheme-handler/http", "devinfra-waterfox-guard.desktop"),
        ("x-scheme-handler/https", "devinfra-waterfox-guard.desktop"),
        ("text/html", "devinfra-waterfox-guard.desktop"),
        ("application/xhtml+xml", "devinfra-waterfox-guard.desktop"),
    ]
    browser_keys = {k for k, _ in browser_mimes}

    def merge_mimeapps(existing_text):
        lines = existing_text.splitlines()
        out = []
        in_default = False
        saw_default = False
        inserted = False
        for line in lines:
            stripped = line.strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                if in_default and not inserted:
                    for k, v in browser_mimes:
                        out.append(f"{k}={v}")
                    inserted = True
                in_default = (stripped == "[Default Applications]")
                if in_default:
                    saw_default = True
                out.append(line)
                continue
            if in_default and "=" in stripped:
                key = stripped.split("=", 1)[0].strip()
                if key in browser_keys:
                    continue
            out.append(line)
        if not saw_default:
            if out and out[-1].strip():
                out.append("")
            out.append("[Default Applications]")
            for k, v in browser_mimes:
                out.append(f"{k}={v}")
        elif in_default and not inserted:
            for k, v in browser_mimes:
                out.append(f"{k}={v}")
        return "\n".join(out) + "\n"

    sys_mime = pathlib.Path("/etc/xdg/mimeapps.list")
    sys_mime.parent.mkdir(parents=True, exist_ok=True)
    sys_mime.write_text(merge_mimeapps(sys_mime.read_text(errors="ignore") if sys_mime.is_file() else ""))
    os.chown(sys_mime, 0, 0)
    os.chmod(sys_mime, 0o644)

    dev_mime = pathlib.Path("/home/dev/.config/mimeapps.list")
    dev_mime.parent.mkdir(parents=True, exist_ok=True)
    dev_mime.write_text(merge_mimeapps(dev_mime.read_text(errors="ignore") if dev_mime.is_file() else ""))
    os.chown(dev_mime, dev_uid, dev_gid)
    os.chmod(dev_mime, 0o644)

    if shutil.which("update-alternatives"):
        for alt_name in ("x-www-browser", "gnome-www-browser"):
            subprocess.run(
                ["update-alternatives", "--install", f"/usr/bin/{alt_name}", alt_name, "/usr/local/bin/devinfra-open-url", "200"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
            subprocess.run(
                ["update-alternatives", "--set", alt_name, "/usr/local/bin/devinfra-open-url"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )

    need_pkgs = []
    if not shutil.which("xdg-open"):
        need_pkgs.append("xdg-utils")
    if not shutil.which("zenity"):
        need_pkgs.append("zenity")
    if not shutil.which("setxkbmap"):
        need_pkgs.append("x11-xkb-utils")
    if not (pathlib.Path("/usr/lib/xorg/Xorg").is_file() or shutil.which("Xorg")):
        need_pkgs.append("xserver-xorg-core")
    if not (pathlib.Path("/usr/lib/xorg/modules/drivers/dummy_drv.so").is_file() or pathlib.Path("/usr/lib/x86_64-linux-gnu/xorg/modules/drivers/dummy_drv.so").is_file()):
        need_pkgs.append("xserver-xorg-video-dummy")
    if shutil.which("xpra") and not pathlib.Path("/usr/lib/python3/dist-packages/xpra/codecs/jpeg").is_dir():
        need_pkgs.append("xpra-codecs")
    if need_pkgs:
        env = dict(os.environ, DEBIAN_FRONTEND="noninteractive")
        if bootstrap_proxy:
            env["http_proxy"] = bootstrap_proxy
            env["https_proxy"] = bootstrap_proxy
        subprocess.run(
            ["apt-get", "update", "-y", "-o", "Acquire::Retries=1", "-o", "Acquire::http::Timeout=15", "-o", "Acquire::https::Timeout=15"],
            env=env, check=False,
        )
        inst_res = subprocess.run(
            ["apt-get", "install", "-y", "--no-install-recommends"] + need_pkgs,
            env=env, check=False,
        )
        if inst_res.returncode == 0:
            print("INSTALLED_GUEST_DEPS " + " ".join(need_pkgs))
            if "xserver-xorg-core" in need_pkgs or "xserver-xorg-video-dummy" in need_pkgs or "xpra-codecs" in need_pkgs:
                xpra_restart_needed = True
        else:
            print(
                "WARN: failed to install guest deps ("
                + " ".join(need_pkgs)
                + f", exit={inst_res.returncode}). Install manually via vmadmin after VPN is up."
            )

    if shutil.which("update-desktop-database"):
        subprocess.run(["update-desktop-database", "/usr/share/applications"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    print("CONFIGURED_DEFAULT_BROWSER /usr/local/bin/devinfra-open-url")

    # Ensure user wants symlink targets /etc/systemd/user/xpra@.service cleanly
    wants_dir = pathlib.Path("/home/dev/.config/systemd/user/default.target.wants")
    wants_dir.mkdir(parents=True, exist_ok=True)
    os.chown(wants_dir, dev_uid, dev_gid)
    wants_link = wants_dir / f"xpra@{disp}.service"
    if wants_link.is_symlink() or wants_link.exists():
        try:
            if not wants_link.is_symlink() or os.readlink(wants_link) != "/etc/systemd/user/xpra@.service":
                wants_link.unlink()
                os.symlink("/etc/systemd/user/xpra@.service", wants_link)
                os.lchown(wants_link, dev_uid, dev_gid)
                xpra_restart_needed = True
        except OSError:
            pass
    else:
        os.symlink("/etc/systemd/user/xpra@.service", wants_link)
        os.lchown(wants_link, dev_uid, dev_gid)

    rdir = f"/run/user/{dev_uid}"
    if os.path.isdir(rdir) and shutil.which("runuser"):
        # Raise live systemd --user RLIMIT_NICE to 25 (20 - (-5) = 25) so Nice=-5 works even before reboot
        user_mgr_show = subprocess.run(
            ["systemctl", "show", "-p", "MainPID", f"user@{dev_uid}.service"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
        )
        for uline in (user_mgr_show.stdout or "").splitlines():
            if uline.startswith("MainPID="):
                upid = uline.split("=", 1)[1].strip()
                if upid.isdigit() and int(upid) > 0 and shutil.which("prlimit"):
                    subprocess.run(
                        ["prlimit", "--pid", upid, "--nice=25:25"],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
                    )
        user_env = ["runuser", "-u", "dev", "--", "env", f"XDG_RUNTIME_DIR={rdir}", f"DBUS_SESSION_BUS_ADDRESS=unix:path={rdir}/bus"]
        subprocess.run(user_env + ["systemctl", "--user", "daemon-reload"], check=False)
        if pathlib.Path("/usr/lib/systemd/user/gnome-keyring-daemon.socket").is_file():
            subprocess.run(user_env + ["systemctl", "--user", "enable", "--now", "gnome-keyring-daemon.socket"], check=False)
        xpra_unit_name = f"xpra@{disp}.service"
        xpra_active = subprocess.run(
            user_env + ["systemctl", "--user", "is-active", "--quiet", xpra_unit_name],
            check=False,
        ).returncode == 0
        devinfra_auth = pathlib.Path(f"{rdir}/xpra/devinfra-{disp}.auth")
        if xpra_active and not xpra_restart_needed:
            show_res = subprocess.run(
                user_env + ["systemctl", "--user", "show", "-p", "FragmentPath", "-p", "MainPID", xpra_unit_name],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
            )
            frag_path = ""
            main_pid = ""
            for line in (show_res.stdout or "").splitlines():
                if line.startswith("FragmentPath="):
                    frag_path = line.split("=", 1)[1].strip()
                elif line.startswith("MainPID="):
                    main_pid = line.split("=", 1)[1].strip()
            if (not frag_path) or (os.path.realpath(frag_path) != os.path.realpath("/etc/systemd/user/xpra@.service")):
                xpra_restart_needed = True
            elif main_pid.isdigit() and int(main_pid) > 0:
                cmd_p = pathlib.Path(f"/proc/{main_pid}/cmdline")
                if cmd_p.is_file():
                    cmdline = cmd_p.read_bytes().replace(b"\x00", b" ").decode("utf-8", errors="ignore")
                    if ("--video-encoders=none" in cmdline) or ("127.0.0.1:14599" not in cmdline) or ("--refresh-rate=60" not in cmdline) or ("--compress=1" not in cmdline) or ("--ssh-upgrade=no" not in cmdline) or ("--encodings=scroll,rgb,h264" not in cmdline) or ("--quality=90" not in cmdline):
                        xpra_restart_needed = True
                    else:
                        try:
                            if os.getpriority(os.PRIO_PROCESS, int(main_pid)) > -5:
                                xpra_restart_needed = True
                        except OSError:
                            pass
        if xpra_active and (xpra_restart_needed or not devinfra_auth.is_file()):
            print(f"RESTARTING_XPRA {xpra_unit_name} (applying Xorg Xdummy + low-latency codec + 127.0.0.1:14599 tunnel config)...")
            subprocess.run(user_env + ["systemctl", "--user", "restart", xpra_unit_name], check=False)
        elif not xpra_active:
            print(f"STARTING_XPRA {xpra_unit_name} (reset-failed + restart)...")
            subprocess.run(user_env + ["systemctl", "--user", "reset-failed", xpra_unit_name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
            subprocess.run(user_env + ["systemctl", "--user", "restart", xpra_unit_name], check=False)
        if kb_layouts and shutil.which("setxkbmap") and pathlib.Path(f"/tmp/.X11-unix/X{disp}").is_socket():
            subprocess.run(
                ["runuser", "-u", "dev", "--", "env", f"DISPLAY=:{disp}",
                 "setxkbmap", "-layout", kb_layouts, "-option", "grp:alt_shift_toggle"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
            print(f"CONFIGURED_KEYBOARD_LAYOUTS {kb_layouts} (grp:alt_shift_toggle)")
except KeyError:
    pass
print("SYNC_GUEST_OK")
'@
        $disableIpv6 = if ($Config.ContainsKey("VM_DISABLE_IPV6") -and $Config["VM_DISABLE_IPV6"] -eq "0") { "0" } else { "1" }
        $kbLayouts   = if ($Config.ContainsKey("VM_KEYBOARD_LAYOUTS") -and ($Config["VM_KEYBOARD_LAYOUTS"].Trim() -match '^[A-Za-z0-9,_+-]{1,64}$')) { $Config["VM_KEYBOARD_LAYOUTS"].Trim() } else { "us,ru" }
        $displayNum  = ($Config["XPRA_DISPLAY"] -replace '^:', '')
        $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pySync.Replace("`r`n", "`n")))
        Write-Info "Syncing vm/guest scripts, hardening, and systemd units into VM '$VmName' ($ip)..."
        $rc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath `
            -RemoteCommand "sudo python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64' '$disableIpv6' '$kbLayouts' '$displayNum'" `
            -StdinText ($payloadJson + "`n")
        if ($rc -ne 0) {
            throw "sync-guest failed (exit=$rc)."
        }
        if (Test-Path -LiteralPath $Paths.DevKeyPath) {
            [void](Ensure-DevSshConfig -Paths $Paths)
        }
        Write-Ok "Guest scripts, LAN guard, default browser guard, and systemd units synced cleanly."
        Write-Info "Note: If Waterfox was already open before this sync, run '.\app-ctl.ps1 restart waterfox' once so external links open cleanly in new tabs."
    }

    "destroy" {
        if (-not $Force) {
            $confirm = Read-Host "Destroy VM '$VmName' and delete its VHDX + checkpoints? Type 'yes' to confirm"
            if ($confirm -ne "yes") {
                Write-Info "Aborted."
                exit 0
            }
        }
        Remove-DevVm -Config $Config -Paths $Paths
    }
}
