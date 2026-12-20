# ==============================================================================
# developer-infra v3.0 - Windows 11 Pro Hyper-V VM Lifecycle CLI (run-env.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7) for full Windows PowerShell 5.1/7+ compatibility.
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "init", "up", "down", "status", "shell", "console", "snap", "rollback", "sync-guest", "destroy", "help")]
    [string]$Command = "",

    [Parameter(Position = 1)]
    [string]$Target = "",

    [switch]$Preflight,
    [switch]$Live,
    [switch]$Force,
    [switch]$Admin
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
  .\run-env.ps1 down                  Gracefully shut down VM
  .\run-env.ps1 status                Show VM state, IP, memory, and checkpoints
  .\run-env.ps1 shell [-Admin]        Open interactive SSH shell as 'dev' (default, no sudo) or 'vmadmin' (-Admin)
  .\run-env.ps1 console               Attach to Hyper-V COM1 serial console (Ctrl+] to detach)
  .\run-env.ps1 snap [name] [-Live]   Create clean offline checkpoint (default) or live checkpoint
  .\run-env.ps1 rollback <name>       Restore checkpoint, resync clock (chronyc), restart ubuntu-vpn
  .\run-env.ps1 sync-guest            Sync updated vm/guest scripts & systemd units into running VM (via vmadmin)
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
        Wait-VmSshReady -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120
        Write-Ok "VM '$VmName' is Running and SSH-ready at $ip."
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

    "shell" {
        Assert-HyperVAccess
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90
        $sshUser = if ($Admin) { "vmadmin" } else { "dev" }
        $sshKey  = if ($Admin) { $Paths.AdminKeyPath } else { $Paths.DevKeyPath }
        Write-Info "Connecting to interactive shell ${sshUser}@${ip}..."
        $rc = Invoke-VmSsh -Ip $ip -User $sshUser -KeyPath $sshKey -KnownHostsPath $Paths.KnownHostsPath -Interactive
        exit $rc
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
        Start-DevVm -VmName $VmName
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90
        Wait-VmSshReady -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120

        $guestRoot = Join-Path $RepoRoot "vm\guest"
        $syncManifest = @(
            @{ src = "bin\devinfra-lan-guard.sh";         dst = "/usr/local/sbin/devinfra-lan-guard.sh";                   mode = "0755" }
            @{ src = "bin\app-ctl";                       dst = "/usr/local/bin/app-ctl";                                  mode = "0755" }
            @{ src = "bin\devinfra-app-install.sh";       dst = "/usr/local/sbin/devinfra-app-install.sh";                 mode = "0755" }
            @{ src = "bin\install-waterfox.sh";           dst = "/usr/local/sbin/install-waterfox.sh";                     mode = "0755" }
            @{ src = "bin\sync-exit-tz.sh";               dst = "/usr/local/sbin/sync-exit-tz.sh";                         mode = "0755" }
            @{ src = "systemd\devinfra-lan-guard.service";dst = "/etc/systemd/system/devinfra-lan-guard.service";          mode = "0644" }
            @{ src = "systemd\90-devinfra-lan-guard";     dst = "/etc/networkd-dispatcher/routable.d/90-devinfra-lan-guard"; mode = "0755" }
            @{ src = "systemd\xpra@.service";             dst = "/etc/systemd/user/xpra@.service";                         mode = "0644" }
            @{ src = "waterfox\policies.balanced.json";   dst = "/etc/devinfra/waterfox/policies.balanced.json";           mode = "0644" }
            @{ src = "waterfox\policies.strict-rfp.json"; dst = "/etc/devinfra/waterfox/policies.strict-rfp.json";         mode = "0644" }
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
import base64, json, os, pathlib, pwd, subprocess, sys

items = json.loads(sys.stdin.read())
for it in items:
    dst = pathlib.Path(it["dst"])
    dst.parent.mkdir(parents=True, exist_ok=True)
    data = base64.b64decode(it["b64"])
    dst.write_bytes(data)
    os.chown(dst, 0, 0)
    os.chmod(dst, int(it["mode"], 8))
    print(f"SYNCED {it['mode']} {dst}")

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

perf_sysctl = pathlib.Path("/etc/sysctl.d/90-devinfra-perf.conf")
perf_sysctl.parent.mkdir(parents=True, exist_ok=True)
perf_sysctl.write_text(
    "# Lean interactive GUI / Xpra VM tuning (prevent premature zram swap thrashing)\n"
    "vm.swappiness=15\n"
    "vm.vfs_cache_pressure=50\n"
    "vm.dirty_background_ratio=5\n"
    "vm.dirty_ratio=15\n"
)
os.chown(perf_sysctl, 0, 0)
os.chmod(perf_sysctl, 0o644)
subprocess.run(["sysctl", "--system"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
subprocess.run(
    ["systemctl", "disable", "--now",
     "apt-daily.timer", "apt-daily-upgrade.timer", "motd-news.timer", "snapd.service", "snapd.socket"],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
)

subprocess.run(["systemctl", "daemon-reload"], check=False)
subprocess.run(["/usr/local/sbin/devinfra-lan-guard.sh", "apply"], check=True)
wf_preset = "balanced"
vm_conf = pathlib.Path("/etc/devinfra/vm.conf")
if vm_conf.is_file():
    for raw in vm_conf.read_text(errors="ignore").splitlines():
        if raw.strip().startswith("WATERFOX_PRIVACY_PRESET="):
            cand = raw.split("=", 1)[1].strip().strip('"').strip("'")
            if cand in ("balanced", "strict-rfp"):
                wf_preset = cand
            break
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
    rdir = f"/run/user/{dev_uid}"
    if os.path.isdir(rdir):
        subprocess.run(
            ["runuser", "-u", "dev", "--", "env", f"XDG_RUNTIME_DIR={rdir}",
             f"DBUS_SESSION_BUS_ADDRESS=unix:path={rdir}/bus",
             "systemctl", "--user", "daemon-reload"],
            check=False,
        )
        if pathlib.Path("/usr/lib/systemd/user/gnome-keyring-daemon.socket").is_file():
            subprocess.run(
                ["runuser", "-u", "dev", "--", "env", f"XDG_RUNTIME_DIR={rdir}",
                 f"DBUS_SESSION_BUS_ADDRESS=unix:path={rdir}/bus",
                 "systemctl", "--user", "enable", "--now", "gnome-keyring-daemon.socket"],
                check=False,
            )
except KeyError:
    pass
print("SYNC_GUEST_OK")
'@
        $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pySync.Replace("`r`n", "`n")))
        Write-Info "Syncing vm/guest scripts & systemd units into VM '$VmName' ($ip)..."
        $rc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath `
            -RemoteCommand "sudo python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64'" `
            -StdinText ($payloadJson + "`n")
        if ($rc -ne 0) {
            throw "sync-guest failed (exit=$rc)."
        }
        Write-Ok "Guest scripts, LAN guard, and systemd units synced cleanly. Restart xpra@100.service or reboot VM to apply updated Xpra unit."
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
