# ==============================================================================
# developer-infra v3.0 - Companion `ubuntu-vpn` Host Proxy (vpn-ctl.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7). Enforces [ST] fixes + ST-1:
#   - Uses dedicated `vmadmin` Ed25519 key (unprivileged `dev` cannot control VPN).
#   - Clones companion `ubuntu-vpn` repo from GitHub inside the VM (never vendored).
#   - Updates `VPN_SUBSCRIPTION_URL`, `VPN_FAIL_MODE=strict`, `VPN_ALLOW_LAN=1`
#     in-place inside root-only 0600 `/etc/devinfra-vpn/vpn.env` over SSH stdin
#     (preserves all vpn.env.example defaults; zero secrets in devvm.env or argv).
#   - Refreshes independent mangle DEVINFRA_VM_LAN_GUARD after VPN transitions.
#   - Automatically syncs guest IANA timezone via sync-exit-tz.sh after `select`.
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "install", "setup", "status", "list", "select", "update", "strict", "direct", "start", "stop", "restart", "diag", "tz-sync", "help")]
    [string]$Action = "",

    [Parameter(Position = 1)]
    [string]$Arg1 = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RepoRoot "vm\host\lib-common.ps1")
. (Join-Path $RepoRoot "vm\host\lib-hyperv.ps1")

function Show-Usage {
    @"
developer-infra v3.0 - Guest VPN Controller (via vmadmin SSH)

Usage:
  .\vpn-ctl.ps1 install         Clone ubuntu-vpn from GitHub and run its installer inside the VM
  .\vpn-ctl.ps1 setup           Install (if needed), securely set VPN_SUBSCRIPTION_URL in /etc/devinfra-vpn/vpn.env (0600), start VPN & sync TZ
  .\vpn-ctl.ps1 status          Show active VPN status & exit IP
  .\vpn-ctl.ps1 list            List available VPN nodes
  .\vpn-ctl.ps1 select <id>     Switch VPN exit node, refresh LAN guard, and auto-sync guest timezone
  .\vpn-ctl.ps1 update          Refresh subscription catalog
  .\vpn-ctl.ps1 strict|direct   Switch kill-switch policy mode
  .\vpn-ctl.ps1 start|stop|restart
  .\vpn-ctl.ps1 diag            Run ubuntu-vpn diagnostic check inside VM
  .\vpn-ctl.ps1 tz-sync [TZ]    Manually align VM timezone to active VPN exit (or explicit IANA TZ)
"@ | Write-Host
}

if ([string]::IsNullOrWhiteSpace($Action) -or $Action -eq "help") {
    Show-Usage
    exit 0
}

$Config = Get-DevVmConfig -RepoRoot $RepoRoot
$Paths  = Get-DevVmPaths -Config $Config
$VmName = $Config["VM_NAME"]

Assert-HyperVAccess
Start-DevVm -VmName $VmName
$ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90

function Invoke-AdminSsh {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$StdinText = $null
    )
    return Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $Command -StdinText $StdinText
}

function Invoke-VpnInstall {
    $repoUrl = $Config["UBUNTU_VPN_REPO"]
    $branch  = $Config["UBUNTU_VPN_BRANCH"]
    $proxy   = [string]$Config["VM_BOOTSTRAP_PROXY"]

    if ($repoUrl -notmatch '^https://[A-Za-z0-9._:/-]+$') {
        throw "Invalid UBUNTU_VPN_REPO URL: '$repoUrl'"
    }
    if ($branch -notmatch '^[A-Za-z0-9._/-]+$') {
        throw "Invalid UBUNTU_VPN_BRANCH: '$branch'"
    }

    $proxyPrefix = ""
    if (-not [string]::IsNullOrWhiteSpace($proxy)) {
        $safeProxy = $proxy.Replace("'", "'\''")
        $proxyPrefix = "export http_proxy='$safeProxy' https_proxy='$safeProxy'; "
    }

    Write-Info "Cloning companion ubuntu-vpn ($repoUrl @ $branch) inside VM '$VmName'..."
    $installCmd = "set -euo pipefail; ${proxyPrefix}if [ -d /opt/ubuntu-vpn/.git ]; then sudo git -C /opt/ubuntu-vpn fetch origin '$branch' && sudo git -C /opt/ubuntu-vpn checkout '$branch' && sudo git -C /opt/ubuntu-vpn reset --hard 'origin/$branch'; else sudo rm -rf /opt/ubuntu-vpn && sudo git clone --depth 1 --branch '$branch' '$repoUrl' /opt/ubuntu-vpn; fi; sudo chmod +x /opt/ubuntu-vpn/install.sh; sudo /opt/ubuntu-vpn/install.sh; sudo /usr/local/sbin/devinfra-lan-guard.sh apply"
    $rc = Invoke-AdminSsh -Command $installCmd
    if ($rc -ne 0) {
        throw "ubuntu-vpn installation inside VM failed (exit=$rc)."
    }
    Write-Ok "ubuntu-vpn installed cleanly inside VM."
}

function Invoke-TzSync {
    param([string]$ExplicitTz = "")
    if (-not [string]::IsNullOrWhiteSpace($ExplicitTz)) {
        if ($ExplicitTz -notmatch '^[A-Za-z_]+(/[A-Za-z0-9_+.-]+){1,2}$') {
            throw "Invalid IANA timezone format: '$ExplicitTz'"
        }
        [void](Invoke-AdminSsh -Command "sudo /usr/local/sbin/sync-exit-tz.sh '$ExplicitTz'")
    } else {
        [void](Invoke-AdminSsh -Command "sudo /usr/local/sbin/sync-exit-tz.sh")
    }
}

switch ($Action) {
    "install" {
        Invoke-VpnInstall
    }

    "setup" {
        $hasVpn = Invoke-AdminSsh -Command "command -v vpn-ctl >/dev/null 2>&1"
        if ($hasVpn -ne 0) {
            Invoke-VpnInstall
        }

        Write-Info "Enter your VPN subscription URL (input is hidden, streamed via SSH stdin to root-only /etc/devinfra-vpn/vpn.env 0600):"
        $sec = Read-Host -Prompt "VPN_SUBSCRIPTION_URL" -AsSecureString
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            $subUrl = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr).Trim()
        } finally {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        if ([string]::IsNullOrWhiteSpace($subUrl)) {
            throw "VPN_SUBSCRIPTION_URL cannot be empty."
        }

        # ST-1: Update VPN_SUBSCRIPTION_URL, VPN_FAIL_MODE=strict, VPN_ALLOW_LAN=1 in-place
        # (preserves all vpn.env.example defaults; mangle DEVINFRA_VM_LAN_GUARD blocks home LAN)
        $pyScript = @'
import pathlib, sys
sub = sys.stdin.read().strip()
p = pathlib.Path("/etc/devinfra-vpn/vpn.env")
ex = pathlib.Path("/etc/devinfra-vpn/vpn.env.example")
p.parent.mkdir(parents=True, exist_ok=True)
lines = (p.read_text() if p.exists() else (ex.read_text() if ex.exists() else "")).splitlines()
updates = {"VPN_SUBSCRIPTION_URL": sub, "VPN_FAIL_MODE": "strict", "VPN_ALLOW_LAN": "1"}
seen = set()
out = []
for ln in lines:
    s = ln.strip()
    replaced = False
    for k, v in updates.items():
        if s.startswith(k + "="):
            out.append(f"{k}={v}")
            seen.add(k)
            replaced = True
            break
    if not replaced:
        out.append(ln)
for k, v in updates.items():
    if k not in seen:
        out.append(f"{k}={v}")
p.write_text("\n".join(out) + "\n")
'@
        $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyScript.Replace("`r`n", "`n")))
        $pyUpdate = "set -euo pipefail; sudo python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64' && sudo chown root:root /etc/devinfra-vpn/vpn.env && sudo chmod 0600 /etc/devinfra-vpn/vpn.env"
        $rc = Invoke-AdminSsh -Command $pyUpdate -StdinText ($subUrl + "`n")
        if ($rc -ne 0) {
            throw "Failed to update /etc/devinfra-vpn/vpn.env (exit=$rc)."
        }

        Write-Info "Updating catalog, starting ubuntu-vpn, and locking down bootstrap DNS via LAN guard..."
        $startCmd = "set -euo pipefail; sudo vpn-ctl direct >/dev/null 2>&1 || true; sudo /usr/local/sbin/devinfra-lan-guard.sh apply --bootstrap-dns; sudo resolvectl flush-caches 2>/dev/null || true; sudo vpn-ctl update; sudo vpn-ctl start; sudo /usr/local/sbin/devinfra-lan-guard.sh apply"
        $rc = Invoke-AdminSsh -Command $startCmd
        if ($rc -ne 0) {
            throw "Failed to start ubuntu-vpn (exit=$rc). Run '.\vpn-ctl.ps1 diag'."
        }

        if ($Config["VPN_AUTO_SYNC_TZ"] -eq "1") {
            Invoke-TzSync
        }
        Write-Ok "ubuntu-vpn setup complete. Verify status with '.\vpn-ctl.ps1 status'."
    }

    "select" {
        if ([string]::IsNullOrWhiteSpace($Arg1) -or $Arg1 -notmatch '^[A-Za-z0-9._:@/-]+$') {
            throw "Specify valid node ID/tag: .\vpn-ctl.ps1 select <id>"
        }
        $rc = Invoke-AdminSsh -Command "set -euo pipefail; sudo vpn-ctl select '$Arg1'; sudo /usr/local/sbin/devinfra-lan-guard.sh apply"
        if ($rc -ne 0) { exit $rc }
        if ($Config["VPN_AUTO_SYNC_TZ"] -eq "1") {
            Invoke-TzSync
        }
    }

    "tz-sync" {
        Invoke-TzSync -ExplicitTz $Arg1
    }

    { $_ -in @("status", "list", "diag") } {
        $rc = Invoke-AdminSsh -Command "sudo vpn-ctl $Action"
        exit $rc
    }

    { $_ -in @("update", "strict", "direct", "start", "stop", "restart") } {
        $guardArgs = if ($Action -in @("direct", "stop")) { "apply --bootstrap-dns" } else { "apply" }
        $flushDns  = if ($Action -in @("direct", "stop")) { "; sudo resolvectl flush-caches 2>/dev/null || true" } else { "" }
        $rc = Invoke-AdminSsh -Command "set -euo pipefail; sudo vpn-ctl $Action; sudo /usr/local/sbin/devinfra-lan-guard.sh $guardArgs$flushDns"
        if ($rc -ne 0) { exit $rc }
        if ($Action -in @("start", "restart") -and $Config["VPN_AUTO_SYNC_TZ"] -eq "1") {
            Invoke-TzSync
        }
    }
}
