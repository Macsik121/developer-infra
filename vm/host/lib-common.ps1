# ==============================================================================
# developer-infra v3.0 - Windows Host Common Helpers (vm/host/lib-common.ps1)
# ==============================================================================
# Pure 7-bit ASCII so Windows PowerShell 5.1 parses identically under any locale
# (including Russian CP1251) without UTF-8 BOM issues.
# ==============================================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ForbiddenSecretKeys = @(
    "VPN_SUB_URL",
    "VPN_SUBSCRIPTION_URL",
    "SUB_URL",
    "SUBSCRIPTION_URL",
    "VLESS_URL",
    "TROJAN_URL",
    "CLASH_SECRET",
    "API_KEY",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
    "PASSWORD",
    "SSH_PRIVATE_KEY"
)

function Write-Info {
    param([string]$Message)
    Write-Host "[devinfra] $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[devinfra] OK: $Message" -ForegroundColor Green
}

function Write-WarnMsg {
    param([string]$Message)
    Write-Host "[devinfra] WARN: $Message" -ForegroundColor Yellow
}

function Expand-HostPath {
    param([string]$RawPath)
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
    $expanded = [Environment]::ExpandEnvironmentVariables($RawPath)
    if ($expanded.StartsWith("~")) {
        $expanded = Join-Path $env:USERPROFILE $expanded.Substring(1).TrimStart('\', '/')
    }
    return $expanded
}

function Get-ShortOrNormalPath {
    param([Parameter(Mandatory)][string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            $fso = New-Object -ComObject Scripting.FileSystemObject
            if (Test-Path -LiteralPath $Path -PathType Container) {
                $short = $fso.GetFolder($Path).ShortPath
            } else {
                $short = $fso.GetFile($Path).ShortPath
            }
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($fso)
            if (-not [string]::IsNullOrWhiteSpace($short)) {
                return $short
            }
        }
    } catch {
        # Fallback if 8.3 short names are disabled on NTFS volume
    }
    return $Path
}

function Parse-EnvFile {
    param([string]$Path)
    $map = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        return $map
    }
    foreach ($rawLine in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) {
            continue
        }
        $idx = $line.IndexOf("=")
        if ($idx -lt 1) { continue }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
            if ($val.Length -ge 2) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        $map[$key] = $val
    }
    return $map
}

$script:VerifiedKeyPaths = @{}

function Test-IsPureAscii {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $true }
    return ($Text -notmatch '[^\x00-\x7F]')
}

function Resolve-LiveHyperVDataDir {
    param([Parameter(Mandatory)][string]$VmName)
    try {
        if (-not (Get-Command Get-VMHardDiskDrive -ErrorAction SilentlyContinue)) {
            return ""
        }
        $disks = @(Get-VMHardDiskDrive -VMName $VmName -ErrorAction SilentlyContinue)
        foreach ($d in $disks) {
            $vhdPath = [string]$d.Path
            if ([string]::IsNullOrWhiteSpace($vhdPath)) { continue }
            # Standard layout: <DataDir>\vms\<VmName>\<VmName>.vhdx
            $vmDir = Split-Path -Parent $vhdPath
            if (-not $vmDir) { continue }
            $vmsDir = Split-Path -Parent $vmDir
            if (-not $vmsDir) { continue }
            if ((Split-Path -Leaf $vmsDir) -ieq "vms") {
                $candidateDataDir = Split-Path -Parent $vmsDir
                if (-not [string]::IsNullOrWhiteSpace($candidateDataDir) -and (Test-Path -LiteralPath $candidateDataDir)) {
                    return $candidateDataDir
                }
            }
        }
        $vm = Get-VM -Name $VmName -ErrorAction SilentlyContinue
        if ($vm -and -not [string]::IsNullOrWhiteSpace($vm.Path)) {
            $vmPath = [string]$vm.Path
            $parent = Split-Path -Parent $vmPath
            if ($parent -and (Split-Path -Leaf $parent) -ieq "vms") {
                $candidateDataDir = Split-Path -Parent $parent
                if (-not [string]::IsNullOrWhiteSpace($candidateDataDir) -and (Test-Path -LiteralPath $candidateDataDir)) {
                    return $candidateDataDir
                }
            }
        }
    } catch {
        # Best effort only (Hyper-V module or group membership may not be ready during -Preflight)
    }
    return ""
}

function Get-DevVmConfig {
    param([string]$RepoRoot)

    $examplePath = Join-Path $RepoRoot "devvm.env.example"
    $localPath   = Join-Path $RepoRoot "devvm.env"

    if (-not (Test-Path -LiteralPath $examplePath)) {
        throw "Missing template configuration file: $examplePath"
    }

    $cfg = Parse-EnvFile -Path $examplePath
    $explicitDataDir = $false
    if (Test-Path -LiteralPath $localPath) {
        $overrides = Parse-EnvFile -Path $localPath
        foreach ($k in $overrides.Keys) {
            if ($script:ForbiddenSecretKeys -contains $k.ToUpperInvariant()) {
                throw "SECURITY VIOLATION (D6/D14): Secret key '$k' is forbidden in devvm.env. Configure VPN secrets via '.\vpn-ctl.ps1 setup' after clean-base snapshot."
            }
            if ($k -eq "VM_DATA_DIR" -and -not [string]::IsNullOrWhiteSpace($overrides[$k])) {
                $explicitDataDir = $true
            }
            $cfg[$k] = $overrides[$k]
        }
    }

    foreach ($k in $cfg.Keys) {
        $v = [string]$cfg[$k]
        if ($v -match '(?i)(vless://|vmess://|trojan://|ss://|hysteria2://|-----BEGIN [A-Z ]*PRIVATE KEY-----)') {
            throw "SECURITY VIOLATION (D6/D14): Potential secret URI or private key detected in devvm.env under '$k'."
        }
    }

    if ([string]::IsNullOrWhiteSpace($cfg["VM_NAME"])) { $cfg["VM_NAME"] = "devinfra-lite" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_HOSTNAME"])) { $cfg["VM_HOSTNAME"] = "workstation" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_SWITCH_NAME"])) { $cfg["VM_SWITCH_NAME"] = "Default Switch" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_DATA_DIR"])) { $cfg["VM_DATA_DIR"] = "%USERPROFILE%\.devinfra-vm" }
    if ([string]::IsNullOrWhiteSpace($cfg["XPRA_DISPLAY"])) { $cfg["XPRA_DISPLAY"] = ":100" }
    if ([string]::IsNullOrWhiteSpace($cfg["XPRA_WINDOW_TITLE_SUFFIX"])) { $cfg["XPRA_WINDOW_TITLE_SUFFIX"] = "[VM]" }
    if ([string]::IsNullOrWhiteSpace($cfg["WATERFOX_PRIVACY_PRESET"])) { $cfg["WATERFOX_PRIVACY_PRESET"] = "balanced" }
    if ([string]::IsNullOrWhiteSpace($cfg["WATERFOX_DEFAULT_PROFILE"])) { $cfg["WATERFOX_DEFAULT_PROFILE"] = "default" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_BLOCK_HOST_LAN"])) { $cfg["VM_BLOCK_HOST_LAN"] = "1" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_DISABLE_IPV6"])) { $cfg["VM_DISABLE_IPV6"] = "1" }
    if ([string]::IsNullOrWhiteSpace($cfg["VPN_AUTO_SYNC_TZ"])) { $cfg["VPN_AUTO_SYNC_TZ"] = "1" }
    if ([string]::IsNullOrWhiteSpace($cfg["VM_KEYBOARD_LAYOUTS"])) { $cfg["VM_KEYBOARD_LAYOUTS"] = "us,ru" }
    if ([string]::IsNullOrWhiteSpace($cfg["XPRA_PERF_PROFILE"])) { $cfg["XPRA_PERF_PROFILE"] = "fast" }
    if ([string]::IsNullOrWhiteSpace($cfg["XPRA_TRANSPORT_MODE"])) { $cfg["XPRA_TRANSPORT_MODE"] = "tunnel" }

    $resolvedDir = Expand-HostPath $cfg["VM_DATA_DIR"]
    $dataDirSource = if ($explicitDataDir) { "devvm.env" } else { "default" }

    # Permanent fix for split-brain SSH keys (C:\devinfra-vm vs %USERPROFILE%\.devinfra-vm):
    # Query Hyper-V for the live VM's actual VHDX directory and use its matching keys folder.
    $vmName = $cfg["VM_NAME"]
    $liveDataDir = Resolve-LiveHyperVDataDir -VmName $vmName
    if (-not [string]::IsNullOrWhiteSpace($liveDataDir)) {
        $liveDevKey = Join-Path (Join-Path $liveDataDir "keys") "${vmName}_dev_ed25519"
        $normResolved = $resolvedDir.TrimEnd('\', '/')
        $normLive     = $liveDataDir.TrimEnd('\', '/')
        if ((Test-Path -LiteralPath $liveDevKey) -and ($normResolved -ine $normLive)) {
            if ($explicitDataDir) {
                Write-WarnMsg "Live Hyper-V VM '$vmName' resides in '$liveDataDir' (not '$resolvedDir' from devvm.env). Using '$liveDataDir' to match active SSH keys."
            }
            $resolvedDir = $liveDataDir
            $dataDirSource = "hyperv-autodetect"
        }
    } elseif (-not $explicitDataDir) {
        # No live VM yet and devvm.env did not pin VM_DATA_DIR: avoid Cyrillic/non-ASCII profile paths on Windows OpenSSH/Xpra
        if (-not (Test-IsPureAscii $resolvedDir)) {
            $asciiCandidate = "C:\devinfra-vm"
            $asciiDevKey = Join-Path (Join-Path $asciiCandidate "keys") "${vmName}_dev_ed25519"
            $curDevKey   = Join-Path (Join-Path $resolvedDir "keys") "${vmName}_dev_ed25519"
            if ((Test-Path -LiteralPath $asciiDevKey) -or (-not (Test-Path -LiteralPath $curDevKey))) {
                $resolvedDir = $asciiCandidate
                $dataDirSource = "ascii-default"
            }
        }
    }

    $cfg["VM_DATA_DIR_RESOLVED"] = $resolvedDir
    $cfg["VM_DATA_DIR_SOURCE"]   = $dataDirSource
    return $cfg
}

function Get-DevVmPaths {
    param([hashtable]$Config)

    $dataDir   = $Config["VM_DATA_DIR_RESOLVED"]
    $vmName    = $Config["VM_NAME"]
    $keysDir   = Join-Path $dataDir "keys"
    $imagesDir = Join-Path $dataDir "images"
    $vmDir     = Join-Path (Join-Path $dataDir "vms") $vmName
    $diagDir   = Join-Path $dataDir "diag"

    return @{
        DataDir          = $dataDir
        KeysDir          = $keysDir
        ImagesDir        = $imagesDir
        VmDir            = $vmDir
        DiagDir          = $diagDir
        DevKeyPath       = Join-Path $keysDir "${vmName}_dev_ed25519"
        DevPubPath       = Join-Path $keysDir "${vmName}_dev_ed25519.pub"
        AdminKeyPath     = Join-Path $keysDir "${vmName}_vmadmin_ed25519"
        AdminPubPath     = Join-Path $keysDir "${vmName}_vmadmin_ed25519.pub"
        KnownHostsPath   = Join-Path $keysDir "${vmName}_known_hosts"
        DevSshConfigPath = Join-Path $keysDir "${vmName}_dev_ssh_config"
        VhdxPath         = Join-Path $vmDir "${vmName}.vhdx"
        SeedIsoPath      = Join-Path $vmDir "seed.iso"
    }
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Protect-PrivateKeyAcl {
    param([string]$KeyPath)
    if (-not (Test-Path -LiteralPath $KeyPath)) { return }
    # Locale-independent SIDs (works on Russian/English Windows & Cyrillic usernames):
    # *S-1-5-32-545 = Users, *S-1-5-11 = Authenticated Users, *S-1-1-0 = Everyone
    # Owner-only (F) equals Unix 0600 (read+write for owner, zero access for others).
    $userSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $grantSpec = if (Test-Path -LiteralPath $KeyPath -PathType Container) { "*${userSid}:(OI)(CI)(F)" } else { "*${userSid}:(F)" }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & icacls.exe $KeyPath /inheritance:r /grant:r $grantSpec /remove "*S-1-5-32-545" "*S-1-5-11" "*S-1-1-0" 2>$null | Out-Null
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Ensure-UsableSshKey {
    param([Parameter(Mandatory)][string]$KeyPath)
    if (-not (Test-Path -LiteralPath $KeyPath)) {
        throw "SSH private key not found at '$KeyPath'. Run '.\run-env.ps1 doctor' to check VM_DATA_DIR and Hyper-V VM location."
    }
    if ($script:VerifiedKeyPaths.ContainsKey($KeyPath)) {
        $cached = [string]$script:VerifiedKeyPaths[$KeyPath]
        if (Test-Path -LiteralPath $cached) {
            return $cached
        }
    }

    Protect-PrivateKeyAcl -KeyPath $KeyPath
    $safePath = Get-ShortOrNormalPath -Path $KeyPath

    # If NTFS 8.3 short names are disabled on a non-ASCII Windows profile (e.g. Cyrillic username),
    # mirror the key into an owner-only (0600) pure-ASCII cache path so Win32-OpenSSH never fails to load it.
    if (-not (Test-IsPureAscii $safePath)) {
        $userSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $sidHash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($userSid))) -replace '-', '').Substring(0, 12).ToLowerInvariant()
            $keyHash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($KeyPath.ToLowerInvariant()))) -replace '-', '').Substring(0, 12).ToLowerInvariant()
        } finally {
            $sha.Dispose()
        }
        $cacheDir = Join-Path "C:\Users\Public" ("devinfra-keys-" + $sidHash)
        Ensure-Directory $cacheDir
        Protect-PrivateKeyAcl -KeyPath $cacheDir

        $cacheKey = Join-Path $cacheDir ($keyHash + "_" + (Split-Path -Leaf $KeyPath))
        if (-not (Test-Path -LiteralPath $cacheKey)) {
            New-Item -ItemType File -Path $cacheKey -Force | Out-Null
        }
        Protect-PrivateKeyAcl -KeyPath $cacheKey
        $srcBytes = [System.IO.File]::ReadAllBytes($KeyPath)
        [System.IO.File]::WriteAllBytes($cacheKey, $srcBytes)
        Protect-PrivateKeyAcl -KeyPath $cacheKey
        $safePath = $cacheKey
    }

    $script:VerifiedKeyPaths[$KeyPath] = $safePath
    return $safePath
}

function Ensure-DevSshConfig {
    param([hashtable]$Paths)
    Ensure-Directory $Paths.KeysDir
    if (-not (Test-Path -LiteralPath $Paths.KnownHostsPath)) {
        New-Item -ItemType File -Path $Paths.KnownHostsPath -Force | Out-Null
    }
    if (Test-Path -LiteralPath $Paths.DevSshConfigPath) {
        Protect-PrivateKeyAcl -KeyPath $Paths.DevSshConfigPath
    }
    $keySafe   = (Ensure-UsableSshKey -KeyPath $Paths.DevKeyPath).Replace('\', '/')
    $knownSafe = (Get-ShortOrNormalPath -Path $Paths.KnownHostsPath).Replace('\', '/')
    $content = @(
        "Host *",
        "    IdentityFile `"$keySafe`"",
        "    IdentitiesOnly yes",
        "    BatchMode yes",
        "    StrictHostKeyChecking accept-new",
        "    UserKnownHostsFile `"$knownSafe`"",
        "    Ciphers aes128-gcm@openssh.com,aes256-gcm@openssh.com,chacha20-poly1305@openssh.com",
        "    Compression no",
        "    ConnectTimeout 8",
        "    ServerAliveInterval 15",
        "    ServerAliveCountMax 3",
        ""
    ) -join "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Paths.DevSshConfigPath, $content, $utf8NoBom)
    Protect-PrivateKeyAcl -KeyPath $Paths.DevSshConfigPath
    return (Get-ShortOrNormalPath -Path $Paths.DevSshConfigPath).Replace('\', '/')
}

function Ensure-DevVmKeys {
    param([hashtable]$Paths)

    Ensure-Directory $Paths.KeysDir

    $sshKeygen = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
    if (-not $sshKeygen) {
        throw "OpenSSH ssh-keygen.exe not found. Enable Windows Optional Feature 'OpenSSH Client'."
    }

    $pairs = @(
        @{ Key = $Paths.DevKeyPath;   Pub = $Paths.DevPubPath;   Comment = "devinfra-dev" },
        @{ Key = $Paths.AdminKeyPath; Pub = $Paths.AdminPubPath; Comment = "devinfra-vmadmin" }
    )

    foreach ($p in $pairs) {
        if (-not (Test-Path -LiteralPath $p.Key) -or -not (Test-Path -LiteralPath $p.Pub)) {
            if (Test-Path -LiteralPath $p.Key) { Remove-Item -LiteralPath $p.Key -Force }
            if (Test-Path -LiteralPath $p.Pub) { Remove-Item -LiteralPath $p.Pub -Force }
            Write-Info "Generating Ed25519 SSH keypair: $($p.Key)"
            $proc = Start-Process -FilePath $sshKeygen.Source -ArgumentList @("-t", "ed25519", "-N", '""', "-C", $p.Comment, "-f", "`"$($p.Key)`"", "-q") -NoNewWindow -Wait -PassThru
            if ($proc.ExitCode -ne 0) {
                throw "ssh-keygen failed for $($p.Key) (exit=$($proc.ExitCode))"
            }
        }
        Protect-PrivateKeyAcl -KeyPath $p.Key
    }

    if (-not (Test-Path -LiteralPath $Paths.KnownHostsPath)) {
        New-Item -ItemType File -Path $Paths.KnownHostsPath -Force | Out-Null
    }
    [void](Ensure-DevSshConfig -Paths $Paths)
}

function Test-IsWindowsAdmin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-InHyperVAdminsGroup {
    # Well-known SID S-1-5-32-578 = Hyper-V Administrators (locale-independent)
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $hvSid     = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-578")
    return ($principal.IsInRole($hvSid) -or (Test-IsWindowsAdmin))
}

function Get-WslLinuxDistro {
    $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wsl) { return "" }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = (& $wsl.Source -l -q 2>$null)
        $rc  = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($rc -ne 0 -or -not $raw) { return "" }
    $distros = @()
    foreach ($line in $raw) {
        $clean = ($line -replace "`0", "").Trim()
        if ([string]::IsNullOrWhiteSpace($clean)) { continue }
        if ($clean -match '^docker-desktop') { continue }
        $distros += $clean
    }
    if ($distros -contains "Ubuntu") { return "Ubuntu" }
    if ($distros.Count -gt 0) { return $distros[0] }
    return ""
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$ExpectedHex
    )
    $expected = $ExpectedHex.Trim().ToLowerInvariant()
    if ($expected -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid expected SHA256 format: '$ExpectedHex'"
    }
    $actual = (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "SHA256 mismatch for '$FilePath'! Expected=$expected Actual=$actual"
    }
}

function Get-DevVmIp {
    param(
        [Parameter(Mandatory)][string]$VmName,
        [int]$TimeoutSec = 90
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $adapters = @(Get-VMNetworkAdapter -VMName $VmName -ErrorAction SilentlyContinue)
        # 1. Primary: Hyper-V KVP reported IPv4
        foreach ($nic in $adapters) {
            foreach ($ip in @($nic.IPAddresses)) {
                if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$' -and -not $ip.StartsWith("169.254.") -and $ip -ne "0.0.0.0") {
                    return $ip
                }
            }
        }
        # 2. Fallback: Host ARP/neighbor table matched by VM MAC (works immediately on first boot before hv_kvp_daemon)
        foreach ($nic in $adapters) {
            $rawMac = [string]$nic.MacAddress
            if ($rawMac -match '^[0-9A-Fa-f]{12}$') {
                $dashMac = ($rawMac.ToUpperInvariant() -replace '(..)(?=.)', '$1-')
                $neighbors = @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
                    $_.LinkLayerAddress -ieq $dashMac -and $_.State -notin @("Unreachable", "Incomplete")
                })
                foreach ($n in $neighbors) {
                    $ip = [string]$n.IPAddress
                    if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$' -and -not $ip.StartsWith("169.254.") -and $ip -ne "0.0.0.0") {
                        return $ip
                    }
                }
            }
        }
        Start-Sleep -Seconds 2
    }
    throw "Timed out waiting for IPv4 address (KVP + ARP/NetNeighbor) for VM '$VmName'. Check serial console via '.\run-env.ps1 console'."
}

function Get-SshBaseArgs {
    param(
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$KnownHostsPath
    )
    $keySafe = Ensure-UsableSshKey -KeyPath $KeyPath
    if (-not (Test-Path -LiteralPath $KnownHostsPath)) {
        Ensure-Directory (Split-Path -Parent $KnownHostsPath)
        New-Item -ItemType File -Path $KnownHostsPath -Force | Out-Null
    }
    $knownSafe = Get-ShortOrNormalPath -Path $KnownHostsPath
    return @(
        "-i", $keySafe,
        "-o", "BatchMode=yes",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "UserKnownHostsFile=$knownSafe",
        "-o", "ConnectTimeout=8",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=3"
    )
}

function ConvertTo-Win32ArgString {
    param([string[]]$ArgList)
    $quoted = foreach ($a in $ArgList) {
        if ($null -eq $a -or $a.Length -eq 0) {
            '""'
        } elseif ($a -notmatch '[\s"]') {
            $a
        } else {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.Append('"')
            $bs = 0
            for ($i = 0; $i -lt $a.Length; $i++) {
                $ch = $a[$i]
                if ($ch -eq '\') {
                    $bs++
                } elseif ($ch -eq '"') {
                    [void]$sb.Append('\', $bs * 2 + 1)
                    [void]$sb.Append('"')
                    $bs = 0
                } else {
                    if ($bs -gt 0) {
                        [void]$sb.Append('\', $bs)
                        $bs = 0
                    }
                    [void]$sb.Append($ch)
                }
            }
            if ($bs -gt 0) {
                [void]$sb.Append('\', $bs * 2)
            }
            [void]$sb.Append('"')
            $sb.ToString()
        }
    }
    return ($quoted -join " ")
}

function Invoke-VmSshInteractive {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$KnownHostsPath,
        [string]$RemoteCommand = ""
    )

    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) {
        throw "Windows OpenSSH client (ssh.exe) not found."
    }

    $sshArgs = @(Get-SshBaseArgs -KeyPath $KeyPath -KnownHostsPath $KnownHostsPath)
    $sshArgs += "-t"
    $sshArgs += "${User}@${Ip}"
    if (-not [string]::IsNullOrEmpty($RemoteCommand)) {
        $sshArgs += $RemoteCommand
    }

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        # Void function (no return value, never assign to $rc): keeps Win32 console
        # handles unredirected so SSH prompt, colors, and TUI apps render live.
        & $ssh.Source @sshArgs
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Invoke-VmSsh {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$KnownHostsPath,
        [string]$RemoteCommand = "",
        [switch]$Interactive,
        [switch]$Quiet,
        [string]$StdinText = $null
    )

    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) {
        throw "Windows OpenSSH client (ssh.exe) not found."
    }

    $sshArgs = @(Get-SshBaseArgs -KeyPath $KeyPath -KnownHostsPath $KnownHostsPath)
    if ($Interactive) {
        $sshArgs += "-t"
    }
    $sshArgs += "${User}@${Ip}"
    if (-not [string]::IsNullOrEmpty($RemoteCommand)) {
        $sshArgs += $RemoteCommand
    }

    $prevEap = $ErrorActionPreference
    $prevOutEnc = $null
    $ErrorActionPreference = "Continue"
    try {
        if ($Interactive) {
            # Start-Process -NoNewWindow inherits real console handles even when caller assigns $rc = Invoke-VmSsh
            $argLine = ConvertTo-Win32ArgString -ArgList $sshArgs
            $proc = Start-Process -FilePath $ssh.Source -ArgumentList $argLine -NoNewWindow -Wait -PassThru
            return [int]$proc.ExitCode
        }
        try {
            $prevOutEnc = [Console]::OutputEncoding
            [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        } catch {
            $prevOutEnc = $null
        }
        if ($null -ne $StdinText) {
            $StdinText | & $ssh.Source @sshArgs | Out-Host
            return [int]$LASTEXITCODE
        }
        if ($Quiet) {
            & $ssh.Source @sshArgs 2>$null | Out-Null
            return [int]$LASTEXITCODE
        }

        & $ssh.Source @sshArgs | Out-Host
        return [int]$LASTEXITCODE
    } finally {
        if ($null -ne $prevOutEnc) {
            try { [Console]::OutputEncoding = $prevOutEnc } catch {}
        }
        $ErrorActionPreference = $prevEap
    }
}

function Wait-VmSshReady {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$KnownHostsPath,
        [int]$TimeoutSec = 180
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $rc = Invoke-VmSsh -Ip $Ip -User $User -KeyPath $KeyPath -KnownHostsPath $KnownHostsPath -RemoteCommand "true" -Quiet
        if ($rc -eq 0) {
            return
        }
        Start-Sleep -Seconds 3
    }
    throw "Timed out waiting for SSH readiness on ${User}@${Ip}. Use '.\run-env.ps1 console' to inspect boot logs."
}

function Find-XpraClient {
    param([hashtable]$Config)
    $configured = [string]$Config["XPRA_CLIENT_PATH"]
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        $resolved = Expand-HostPath $configured
        if (Test-Path -LiteralPath $resolved) { return $resolved }
    }
    $candidates = @(
        "C:\Program Files\Xpra\Xpra_cmd.exe",
        "C:\Program Files\Xpra\Xpra.exe",
        "$env:LOCALAPPDATA\Programs\Xpra\Xpra_cmd.exe",
        "$env:LOCALAPPDATA\Programs\Xpra\Xpra.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    foreach ($cmdName in @("Xpra_cmd.exe", "Xpra.exe", "xpra")) {
        $found = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($found) { return $found.Source }
    }
    return ""
}

function Resolve-XpraPerfProfile {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [string]$XpraExePath = ""
    )
    $rawProfile = if ($Config.ContainsKey("XPRA_PERF_PROFILE") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_PERF_PROFILE"])) {
        $Config["XPRA_PERF_PROFILE"].Trim().ToLowerInvariant()
    } else {
        "fast"
    }
    if ($rawProfile -notin @("fast", "sharp")) {
        Write-WarnMsg "Unknown XPRA_PERF_PROFILE='$rawProfile'; defaulting to 'fast'."
        $rawProfile = "fast"
    }

    if ($rawProfile -eq "sharp") {
        $scaling     = "off"
        $minSpeed    = "90"
        $quality     = "95"
        $minQuality  = "80"
        $autoRefresh = "0.25"
        $compress    = "1"
        $refreshRate = "60"
        # Include png on client so Xpra advertises window-icon=png; server omits png so 0 window frames use PNG
        $encodings   = "scroll,rgb,png,h264"
    } else {
        # 2560x1600 / 1.6 = exact 1600x1000 (workarea 2560x1504 / 1.6 = exact 1600x940, zero fractional texel drift)
        $scaling     = "1.6"
        $minSpeed    = "95"
        $quality     = "90"
        $minQuality  = "80"
        $autoRefresh = "0.25"
        $compress    = "1"
        $refreshRate = "60"
        # Include png on client so Xpra advertises window-icon=png; server omits png so 0 window frames use PNG
        $encodings   = "scroll,rgb,png"
    }

    if ($Config.ContainsKey("XPRA_DESKTOP_SCALING") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_DESKTOP_SCALING"])) {
        $scaling = $Config["XPRA_DESKTOP_SCALING"].Trim()
    }
    if ($Config.ContainsKey("XPRA_ENCODINGS") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_ENCODINGS"])) {
        $encodings = $Config["XPRA_ENCODINGS"].Trim()
    }
    if ($Config.ContainsKey("XPRA_MIN_SPEED") -and ($Config["XPRA_MIN_SPEED"].Trim() -match '^\d{1,3}$')) {
        $minSpeed = $Config["XPRA_MIN_SPEED"].Trim()
    }
    if ($Config.ContainsKey("XPRA_QUALITY") -and ($Config["XPRA_QUALITY"].Trim() -match '^\d{1,3}$')) {
        $quality = $Config["XPRA_QUALITY"].Trim()
    }
    if ($Config.ContainsKey("XPRA_MIN_QUALITY") -and ($Config["XPRA_MIN_QUALITY"].Trim() -match '^\d{1,3}$')) {
        $minQuality = $Config["XPRA_MIN_QUALITY"].Trim()
    }
    if ($Config.ContainsKey("XPRA_AUTO_REFRESH_DELAY") -and ($Config["XPRA_AUTO_REFRESH_DELAY"].Trim() -match '^\d+(\.\d+)?$')) {
        $autoRefresh = $Config["XPRA_AUTO_REFRESH_DELAY"].Trim()
    }
    if ($Config.ContainsKey("XPRA_REFRESH_RATE") -and ($Config["XPRA_REFRESH_RATE"].Trim() -match '^\d{2,3}$')) {
        $refreshRate = $Config["XPRA_REFRESH_RATE"].Trim()
    }
    if ($Config.ContainsKey("XPRA_COMPRESS") -and ($Config["XPRA_COMPRESS"].Trim() -match '^\d$')) {
        $compress = $Config["XPRA_COMPRESS"].Trim()
    }

    $encoding = if ($Config.ContainsKey("XPRA_ENCODING") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_ENCODING"])) {
        $Config["XPRA_ENCODING"].Trim().ToLowerInvariant()
    } else {
        "auto"
    }

    $openglMode = if ($Config.ContainsKey("XPRA_OPENGL") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_OPENGL"])) {
        $Config["XPRA_OPENGL"].Trim().ToLowerInvariant()
    } else {
        "noprobe"
    }
    # Xpra 6.5.x glprobe.py crashes on Cyrillic Windows profiles (Fontconfig CP1251 stderr -> Python 3.14 UTF-8 UnicodeDecodeError)
    if ($openglMode -eq "probe" -and ($env:USERPROFILE -match '[^\x00-\x7F]')) {
        $openglMode = "noprobe"
    }

    $videoDecoders = ""
    if ($Config.ContainsKey("XPRA_VIDEO_DECODERS") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_VIDEO_DECODERS"])) {
        $videoDecoders = $Config["XPRA_VIDEO_DECODERS"].Trim()
    } else {
        $resolvedExe = if (-not [string]::IsNullOrWhiteSpace($XpraExePath)) { $XpraExePath } else { Find-XpraClient -Config $Config }
        $hasGstCodec = $false
        if (-not [string]::IsNullOrWhiteSpace($resolvedExe)) {
            $exeDir = Split-Path -Parent $resolvedExe
            if ($exeDir -and (Test-Path -LiteralPath (Join-Path $exeDir "lib\xpra\codecs\gstreamer"))) {
                $hasGstCodec = $true
            }
        }
        # Skip Windows MediaFoundation self-test (avoids 3s mf:av1 startup stall on Intel UHD) while keeping all other HW/SW H.264 High/VPX/AV1 decoders
        $videoDecoders = if ($hasGstCodec) { "all,no-mf,no-gstreamer" } else { "all,no-mf" }
    }

    $transport = if ($Config.ContainsKey("XPRA_TRANSPORT_MODE") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_TRANSPORT_MODE"])) {
        $Config["XPRA_TRANSPORT_MODE"].Trim().ToLowerInvariant()
    } else {
        "tunnel"
    }
    if ($transport -notin @("tunnel", "ssh")) {
        Write-WarnMsg "Unknown XPRA_TRANSPORT_MODE='$transport'; defaulting to 'tunnel'."
        $transport = "tunnel"
    }

    $rawKb = if ($Config.ContainsKey("VM_KEYBOARD_LAYOUTS") -and -not [string]::IsNullOrWhiteSpace($Config["VM_KEYBOARD_LAYOUTS"])) {
        $Config["VM_KEYBOARD_LAYOUTS"].Trim()
    } else {
        "us,ru"
    }
    $kbParts = @()
    foreach ($tok in $rawKb.Split([char[]]@(','))) {
        $t = $tok.Trim().ToLowerInvariant()
        if ($t -match '^[a-z0-9_-]{1,16}$' -and ($kbParts -notcontains $t)) {
            $kbParts += $t
        }
    }
    if ($kbParts.Count -eq 0) {
        $kbParts = @("us", "ru")
    } elseif ($kbParts[0] -ne "us") {
        # Pin Latin 'us' in XKB Group 0 so Ctrl+C/V/T/W hotkeys keep working when Windows is on Russian layout
        $kbParts = @("us") + @($kbParts | Where-Object { $_ -ne "us" })
    }
    $keyboardLayout = $kbParts -join ","

    $sigToken = "prof=${rawProfile};tr=${transport};enc=${encoding};gl=${openglMode};vd=${videoDecoders};sc=${scaling};sp=${minSpeed};q=${quality};mq=${minQuality};ar=${autoRefresh};c=${compress};rr=${refreshRate};encs=${encodings};kb=${keyboardLayout}"
    return @{
        ProfileName      = $rawProfile
        Encoding         = $encoding
        Encodings        = $encodings
        KeyboardLayout   = $keyboardLayout
        OpenGl           = $openglMode
        VideoDecoders    = $videoDecoders
        DesktopScaling   = $scaling
        MinSpeed         = $minSpeed
        Quality          = $quality
        MinQuality       = $minQuality
        AutoRefreshDelay = $autoRefresh
        Compress         = $compress
        RefreshRate      = $refreshRate
        TransportMode    = $transport
        SignatureToken   = $sigToken
    }
}

function Get-FreeLocalTcpPort {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally {
        $listener.Stop()
    }
}
