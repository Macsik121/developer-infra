# ==============================================================================
# developer-infra v3.0 - Redacted Host + Guest Diagnostics Collector (diag-env.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7).
# ==============================================================================
[CmdletBinding()]
param(
    [string]$OutFile = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RepoRoot "vm\host\lib-common.ps1")
. (Join-Path $RepoRoot "vm\host\lib-hyperv.ps1")

function Redact-Secrets {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return "" }
    $r = $Text
    $r = [regex]::Replace($r, '(?i)(vless|vmess|trojan|ss|ssr|hysteria2|tuic)://[^\s"''<>]+', '$1://<REDACTED>')
    $r = [regex]::Replace($r, '(?i)(Authorization\s*:\s*Bearer\s+)[^\s"''<>]+', '$1<REDACTED>')
    $r = [regex]::Replace($r, '(?i)(VPN_SUBSCRIPTION_URL|VPN_SUB_URL|SUB_URL|CLASH_SECRET|API_KEY|TOKEN|PASSWORD)\s*=\s*[^\s\r\n]+', '$1=<REDACTED>')
    $r = [regex]::Replace($r, '(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----', '<REDACTED_PRIVATE_KEY>')
    return $r
}

$Config = Get-DevVmConfig -RepoRoot $RepoRoot
$Paths  = Get-DevVmPaths -Config $Config
$VmName = $Config["VM_NAME"]

Ensure-Directory $Paths.DiagDir
if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $ts = [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss")
    $OutFile = Join-Path $Paths.DiagDir "diag-${VmName}-${ts}.txt"
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("=== developer-infra v3.0 Diagnostics Bundle (Redacted) ===")
[void]$sb.AppendLine("Timestamp UTC: $([DateTime]::UtcNow.ToString('u'))")
[void]$sb.AppendLine("VM Name:       $VmName")
[void]$sb.AppendLine("Profile:       $($Config['VM_PROFILE'])")
[void]$sb.AppendLine("Xpra Client:   $(Find-XpraClient -Config $Config)")
[void]$sb.AppendLine("")

[void]$sb.AppendLine("=== [1/2] Host Hyper-V Telemetry ===")
try {
    $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
    if ($vm) {
        [void]$sb.AppendLine("State: $($vm.State) | Generation: $($vm.Generation) | CPU: $($vm.ProcessorCount) | AssignedMB: $([math]::Round($vm.MemoryAssigned / 1MB))")
        $fw = Get-VMFirmware -VMName $VmName -ErrorAction SilentlyContinue
        if ($fw) {
            [void]$sb.AppendLine("SecureBoot: $($fw.SecureBoot) | Template: $($fw.SecureBootTemplate)")
        }
        $snaps = @(Get-VMSnapshot -VMName $VmName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        [void]$sb.AppendLine("Checkpoints: $(if ($snaps.Count -gt 0) { $snaps -join ', ' } else { 'none' })")
    } else {
        [void]$sb.AppendLine("VM '$VmName' not found on Hyper-V host.")
    }
} catch {
    [void]$sb.AppendLine("Host Hyper-V query error: $($_.Exception.Message)")
}
[void]$sb.AppendLine("")

[void]$sb.AppendLine("=== [2/2] Guest Diagnostics (via vmadmin SSH) ===")
try {
    $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
    if ($vm -and $vm.State -eq "Running") {
        $ip = Get-DevVmIp -VmName $VmName -TimeoutSec 15
        [void]$sb.AppendLine("Guest IP: $ip")

        $remoteScript = @'
echo "--- cloud-init ---"
cloud-init status --long 2>&1 || true
echo "--- memory & zram ---"
free -m 2>&1 || true
zramctl 2>&1 || true
echo "--- clock & timezone ---"
timedatectl status 2>&1 || true
chronyc tracking 2>&1 || true
echo "--- LAN guard ---"
sudo /usr/local/sbin/devinfra-lan-guard.sh status 2>&1 || true
echo "--- xpra & app-ctl (dev) ---"
xpra --version 2>&1 || true
sudo -u dev /usr/local/bin/app-ctl status 2>&1 || true
echo "--- waterfox & policies ---"
command -v waterfox 2>&1 || true
ls -la /etc/waterfox/policies/policies.json /usr/lib/waterfox/distribution/policies.json /opt/waterfox/distribution/policies.json 2>&1 || true
echo "--- ubuntu-vpn ---"
if command -v vpn-ctl >/dev/null 2>&1; then
  sudo vpn-ctl status 2>&1 || true
  sudo vpn-ctl diag 2>&1 || true
else
  echo "(ubuntu-vpn not installed yet)"
fi
'@
        $ssh = (Get-Command ssh.exe).Source
        $sshArgs = @(Get-SshBaseArgs -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath) + @("vmadmin@${ip}", "tr -d '\r' | bash -s")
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
            $guestOut = ($remoteScript | & $ssh @sshArgs 2>&1) -join "`n"
        } finally {
            if ($null -ne $prevOutEnc) {
                try { [Console]::OutputEncoding = $prevOutEnc } catch {}
            }
            $ErrorActionPreference = $prevEap
        }
        [void]$sb.AppendLine($guestOut)
    } else {
        [void]$sb.AppendLine("VM is not running; skipped live guest diagnostics.")
    }
} catch {
    [void]$sb.AppendLine("Guest diagnostics error: $($_.Exception.Message)")
}

$redacted = Redact-Secrets -Text $sb.ToString()
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($OutFile, $redacted.Replace("`r`n", "`n"), $utf8NoBom)

Write-Ok "Redacted diagnostics saved to: $OutFile"
