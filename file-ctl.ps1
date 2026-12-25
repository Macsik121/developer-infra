# ==============================================================================
# developer-infra v3.0 - Interactive Host <-> VM File Transfer CLI (file-ctl.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7) for Windows PowerShell 5.1 / 7+ safety.
# Solves all common Windows OpenSSH scp.exe pitfalls automatically:
#   - Auto-resolves active VM IP, dev SSH key, and known_hosts from devvm.env.
#   - Stages transfers through a pure-ASCII temp path (C:\Users\Public\...) so
#     Cyrillic Windows profile paths, spaces, and parentheses like `(1)` work.
#   - Transfers folders cleanly via uncompressed ZIP staging (fast & UTF-8 safe).
#   - Runs strictly as unprivileged `dev` user (least privilege).
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "wizard", "pull", "push", "ls", "help")]
    [string]$Action = "",

    [Parameter(Position = 1)]
    [string]$Source = "",

    [Parameter(Position = 2)]
    [string]$Destination = "",

    [switch]$Dir
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RepoRoot "vm\host\lib-common.ps1")
. (Join-Path $RepoRoot "vm\host\lib-hyperv.ps1")

function Show-Usage {
    @"
developer-infra v3.0 - Host <-> VM File & Folder Transfer Helper

Usage:
  .\file-ctl.ps1                                   Interactive wizard (asks direction, file/folder, paths)
  .\file-ctl.ps1 pull <vm-path> [host-dir] [-Dir]  Download file or folder from VM to Windows host
  .\file-ctl.ps1 push <host-path> [vm-dir] [-Dir]  Upload file or folder from Windows host to VM
  .\file-ctl.ps1 ls [vm-dir]                       List files inside VM directory (default: /home/dev/Downloads)

Examples:
  .\file-ctl.ps1
  .\file-ctl.ps1 pull /home/dev/Downloads/file.zip
  .\file-ctl.ps1 pull /home/dev/ubuntu-vpn C:\Users\me\projects -Dir
  .\file-ctl.ps1 push C:\Users\me\Downloads\app.deb /home/dev/Downloads
  .\file-ctl.ps1 push C:\Users\me\my-folder /home/dev -Dir
"@ | Write-Host
}

if ($Action -eq "help") {
    Show-Usage
    exit 0
}

function Clean-UserPath {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return "" }
    $s = $Raw.Trim()
    if (($s.StartsWith('"') -and $s.EndsWith('"')) -or ($s.StartsWith("'") -and $s.EndsWith("'"))) {
        if ($s.Length -ge 2) {
            $s = $s.Substring(1, $s.Length - 2).Trim()
        }
    }
    return $s
}

function Trim-HostTrailingSlash {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return "" }
    if ($Path -match '^[A-Za-z]:[\\/]+$') {
        return ($Path.Substring(0, 2) + "\")
    }
    return $Path.TrimEnd('\', '/')
}

function New-AsciiStagingDir {
    $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss") + "-" + (Get-Random -Minimum 1000 -Maximum 9999)
    $candidates = @("C:\Users\Public", $env:SystemDrive + "\Temp", $env:TEMP)
    foreach ($base in $candidates) {
        if ([string]::IsNullOrWhiteSpace($base)) { continue }
        if (Test-Path -LiteralPath $base) {
            $dir = Join-Path $base ("devinfra-xfer-" + $stamp)
            try {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                return (Get-ShortOrNormalPath -Path $dir)
            } catch {
                continue
            }
        }
    }
    throw "Could not create a writable temporary staging directory."
}

function Invoke-DevSshCapture {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][hashtable]$Paths,
        [Parameter(Mandatory)][string]$RemoteCommand
    )
    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) { throw "Windows OpenSSH ssh.exe not found." }
    $sshArgs = @(Get-SshBaseArgs -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath)
    $sshArgs += "dev@${Ip}"
    $sshArgs += $RemoteCommand

    $prevEap = $ErrorActionPreference
    $prevEnc = $null
    $ErrorActionPreference = "Continue"
    try {
        try {
            $prevEnc = [Console]::OutputEncoding
            [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        } catch {
            $prevEnc = $null
        }
        $output = (& $ssh.Source @sshArgs 2>&1)
        $rc = $LASTEXITCODE
    } finally {
        if ($null -ne $prevEnc) {
            try { [Console]::OutputEncoding = $prevEnc } catch {}
        }
        $ErrorActionPreference = $prevEap
    }
    return @{
        ExitCode = [int]$rc
        Lines    = @($output | ForEach-Object { [string]$_ })
    }
}

function Invoke-DevScp {
    param(
        [Parameter(Mandatory)][hashtable]$Paths,
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To
    )
    $scp = Get-Command scp.exe -ErrorAction SilentlyContinue
    if (-not $scp) { throw "Windows OpenSSH scp.exe not found." }
    $scpArgs = @(Get-SshBaseArgs -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath)
    $scpArgs += @("-o", "Ciphers=aes128-gcm@openssh.com,aes256-gcm@openssh.com,chacha20-poly1305@openssh.com", "-o", "Compression=no")
    $scpArgs += $From
    $scpArgs += $To

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $argLine = ConvertTo-Win32ArgString -ArgList $scpArgs
        $proc = Start-Process -FilePath $scp.Source -ArgumentList $argLine -NoNewWindow -Wait -PassThru
        return [int]$proc.ExitCode
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Invoke-PullFromVm {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][hashtable]$Paths,
        [Parameter(Mandatory)][string]$VmSource,
        [Parameter(Mandatory)][string]$HostDest,
        [Parameter(Mandatory)][bool]$IsDir
    )

    $vmSrcClean = Clean-UserPath $VmSource
    if ([string]::IsNullOrWhiteSpace($vmSrcClean)) {
        throw "Source path inside VM cannot be empty."
    }
    if (-not $vmSrcClean.StartsWith("/") -and -not $vmSrcClean.StartsWith("~")) {
        $vmSrcClean = "/home/dev/" + $vmSrcClean.TrimStart("/")
    }

    $hostDestClean = Clean-UserPath $HostDest
    if ([string]::IsNullOrWhiteSpace($hostDestClean)) {
        $hostDestClean = Join-Path $env:USERPROFILE "Downloads"
    }
    $hostDestClean = Trim-HostTrailingSlash (Expand-HostPath $hostDestClean)
    if (-not (Test-Path -LiteralPath $hostDestClean)) {
        New-Item -ItemType Directory -Path $hostDestClean -Force | Out-Null
    }
    $hostDestFull = (Resolve-Path -LiteralPath $hostDestClean).Path

    $stageLocal = New-AsciiStagingDir
    $token = "xfer-" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "-" + (Get-Random -Minimum 1000 -Maximum 9999)
    $remoteStageDir = "/tmp/devinfra-" + $token
    $srcB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($vmSrcClean))
    $expectDir = if ($IsDir) { "1" } else { "0" }

    $pyPrep = @'
import base64, json, os, pathlib, shutil, sys, zipfile

raw_src = base64.b64decode(sys.argv[2]).decode("utf-8")
stage_dir = pathlib.Path(sys.argv[3])
expect_dir = (sys.argv[4] == "1")

src = pathlib.Path(os.path.expanduser(raw_src))
if not src.exists():
    print("ERR:NOT_FOUND:" + str(src), file=sys.stderr)
    sys.exit(10)

actual_is_dir = src.is_dir()
if expect_dir and not actual_is_dir:
    print("WARN: Selected folder mode, but source is a single file; transferring as file.", file=sys.stderr)
elif (not expect_dir) and actual_is_dir:
    print("WARN: Selected file mode, but source is a folder; transferring recursively as folder.", file=sys.stderr)

stage_dir.mkdir(parents=True, exist_ok=True)
os.chmod(stage_dir, 0o700)

if actual_is_dir:
    payload = stage_dir / "payload.zip"
    with zipfile.ZipFile(payload, "w", compression=zipfile.ZIP_STORED) as zf:
        for root, dirs, files in os.walk(src):
            root_p = pathlib.Path(root)
            rel_root = root_p.relative_to(src)
            if not dirs and not files and str(rel_root) != ".":
                zf.writestr(rel_root.as_posix().rstrip("/") + "/", b"")
            for fn in files:
                fp = root_p / fn
                if fp.is_symlink():
                    continue
                arc = (rel_root / fn).as_posix() if str(rel_root) != "." else fn
                try:
                    zf.write(fp, arcname=arc)
                except OSError:
                    pass
    meta = {"kind": "dir", "name": src.name, "remote_file": str(payload)}
else:
    payload = stage_dir / "payload.bin"
    try:
        os.link(src, payload)
    except OSError:
        shutil.copy2(src, payload)
    meta = {"kind": "file", "name": src.name, "remote_file": str(payload)}

print("META:" + base64.b64encode(json.dumps(meta).encode("utf-8")).decode("ascii"))
'@
    $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyPrep.Replace("`r`n", "`n")))

    try {
        Write-Info "Preparing '$vmSrcClean' inside VM ($Ip)..."
        $prep = Invoke-DevSshCapture -Ip $Ip -Paths $Paths `
            -RemoteCommand "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64' '$srcB64' '$remoteStageDir' '$expectDir'"
        foreach ($line in $prep.Lines) {
            if ($line -notlike "META:*") { Write-Host $line }
        }
        if ($prep.ExitCode -ne 0) {
            throw "Failed to prepare source '$vmSrcClean' inside VM (exit=$($prep.ExitCode))."
        }

        $metaLine = ($prep.Lines | Where-Object { $_ -like "META:*" } | Select-Object -Last 1)
        if (-not $metaLine) {
            throw "Did not receive transfer metadata from VM."
        }
        $metaJson = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($metaLine.Substring(5).Trim()))
        $meta = $metaJson | ConvertFrom-Json

        $remoteFile = [string]$meta.remote_file
        $origName   = [string]$meta.name
        $kind       = [string]$meta.kind
        $localPay   = Join-Path $stageLocal (Split-Path -Leaf $remoteFile)

        Write-Info "Transferring via OpenSSH scp (pure-ASCII staging)..."
        $scpRc = Invoke-DevScp -Paths $Paths -From "dev@${Ip}:${remoteFile}" -To $localPay
        if ($scpRc -ne 0) {
            throw "scp download failed (exit=$scpRc)."
        }

        if ($kind -eq "dir") {
            $targetDir = Join-Path $hostDestFull $origName
            if (-not (Test-Path -LiteralPath $targetDir)) {
                New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
            }
            $targetRootFull = [System.IO.Path]::GetFullPath($targetDir).TrimEnd('\') + "\"
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($localPay)
            try {
                foreach ($entry in $zip.Entries) {
                    $relPath = $entry.FullName.Replace('/', '\').TrimStart('\')
                    if ([string]::IsNullOrWhiteSpace($relPath)) { continue }
                    $parts = $relPath -split '[\\/]'
                    if ($parts -contains "..") { continue }
                    $outPath = [System.IO.Path]::GetFullPath((Join-Path $targetDir $relPath))
                    if (-not $outPath.StartsWith($targetRootFull, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                    if ($entry.FullName.EndsWith("/")) {
                        if (-not (Test-Path -LiteralPath $outPath)) {
                            New-Item -ItemType Directory -Path $outPath -Force | Out-Null
                        }
                    } else {
                        $outParent = Split-Path -Parent $outPath
                        if (-not (Test-Path -LiteralPath $outParent)) {
                            New-Item -ItemType Directory -Path $outParent -Force | Out-Null
                        }
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $outPath, $true)
                    }
                }
            } finally {
                $zip.Dispose()
            }
            Write-Ok "Folder downloaded to: $targetDir"
        } else {
            $targetFile = Join-Path $hostDestFull $origName
            Move-Item -LiteralPath $localPay -Destination $targetFile -Force
            Write-Ok "File downloaded to: $targetFile"
        }
    } finally {
        [void](Invoke-DevSshCapture -Ip $Ip -Paths $Paths -RemoteCommand "rm -rf '$remoteStageDir'")
        Remove-Item -LiteralPath $stageLocal -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-PushToVm {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][hashtable]$Paths,
        [Parameter(Mandatory)][string]$HostSource,
        [Parameter(Mandatory)][string]$VmDest,
        [Parameter(Mandatory)][bool]$IsDir
    )

    $hostSrcClean = Clean-UserPath $HostSource
    if ([string]::IsNullOrWhiteSpace($hostSrcClean)) {
        throw "Source path on Windows host cannot be empty."
    }
    $hostSrcClean = Trim-HostTrailingSlash (Expand-HostPath $hostSrcClean)
    if (-not (Test-Path -LiteralPath $hostSrcClean)) {
        throw "Source path not found on Windows host: '$hostSrcClean'."
    }

    $item = Get-Item -LiteralPath $hostSrcClean
    $actualIsDir = $item.PSIsContainer
    if ($IsDir -and -not $actualIsDir) {
        Write-WarnMsg "Selected folder mode, but source is a single file; uploading as file."
    } elseif (-not $IsDir -and $actualIsDir) {
        Write-WarnMsg "Selected file mode, but source is a folder; uploading recursively as folder."
    }

    $vmDestClean = Clean-UserPath $VmDest
    if ([string]::IsNullOrWhiteSpace($vmDestClean)) {
        $vmDestClean = "/home/dev/Downloads"
    }
    if (-not $vmDestClean.StartsWith("/") -and -not $vmDestClean.StartsWith("~")) {
        $vmDestClean = "/home/dev/" + $vmDestClean.TrimStart("/")
    }

    $stageLocal = New-AsciiStagingDir
    $token = "xfer-" + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss") + "-" + (Get-Random -Minimum 1000 -Maximum 9999)
    $remoteStageDir = "/tmp/devinfra-" + $token

    try {
        if ($actualIsDir) {
            $localPay = Join-Path $stageLocal "payload.zip"
            Write-Info "Packing folder '$($item.FullName)' into temporary staging archive..."
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::CreateFromDirectory(
                $item.FullName,
                $localPay,
                [System.IO.Compression.CompressionLevel]::NoCompression,
                $false
            )
            $remotePay = $remoteStageDir + "/payload.zip"
            $kind = "dir"
        } else {
            $localPay = Join-Path $stageLocal "payload.bin"
            Copy-Item -LiteralPath $item.FullName -Destination $localPay -Force
            $remotePay = $remoteStageDir + "/payload.bin"
            $kind = "file"
        }

        $mkRes = Invoke-DevSshCapture -Ip $Ip -Paths $Paths -RemoteCommand "mkdir -p '$remoteStageDir' && chmod 0700 '$remoteStageDir'"
        if ($mkRes.ExitCode -ne 0) {
            throw "Failed to create staging directory in VM (exit=$($mkRes.ExitCode))."
        }

        Write-Info "Uploading via OpenSSH scp (pure-ASCII staging)..."
        $scpRc = Invoke-DevScp -Paths $Paths -From $localPay -To "dev@${Ip}:${remotePay}"
        if ($scpRc -ne 0) {
            throw "scp upload failed (exit=$scpRc)."
        }

        $destB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($vmDestClean))
        $nameB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($item.Name))

        $pyPlace = @'
import base64, os, pathlib, shutil, sys, zipfile

remote_pay = pathlib.Path(sys.argv[2])
dest_raw   = base64.b64decode(sys.argv[3]).decode("utf-8")
orig_name  = base64.b64decode(sys.argv[4]).decode("utf-8")
kind       = sys.argv[5]

dest_dir = pathlib.Path(os.path.expanduser(dest_raw))
dest_dir.mkdir(parents=True, exist_ok=True)

if kind == "dir":
    target = dest_dir / orig_name
    target.mkdir(parents=True, exist_ok=True)
    target_real = target.resolve()
    with zipfile.ZipFile(remote_pay, "r") as zf:
        for info in zf.infolist():
            rel = info.filename.replace("\\", "/").lstrip("/")
            if not rel or ".." in pathlib.PurePosixPath(rel).parts:
                continue
            out = (target / rel).resolve()
            if out != target_real and target_real not in out.parents:
                continue
            if rel.endswith("/"):
                out.mkdir(parents=True, exist_ok=True)
            else:
                out.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(info, "r") as src_f, open(out, "wb") as dst_f:
                    shutil.copyfileobj(src_f, dst_f)
    print("PLACED:" + str(target))
else:
    target = dest_dir / orig_name
    shutil.move(str(remote_pay), str(target))
    print("PLACED:" + str(target))
'@
        $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyPlace.Replace("`r`n", "`n")))
        $placeRes = Invoke-DevSshCapture -Ip $Ip -Paths $Paths `
            -RemoteCommand "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64' '$remotePay' '$destB64' '$nameB64' '$kind'"
        if ($placeRes.ExitCode -ne 0) {
            foreach ($line in $placeRes.Lines) { Write-Host $line }
            throw "Failed to place uploaded payload inside VM (exit=$($placeRes.ExitCode))."
        }
        $placedLine = ($placeRes.Lines | Where-Object { $_ -like "PLACED:*" } | Select-Object -Last 1)
        $finalPath = if ($placedLine) { $placedLine.Substring(7).Trim() } else { "$vmDestClean/$($item.Name)" }
        Write-Ok "Uploaded to VM: $finalPath"
    } finally {
        [void](Invoke-DevSshCapture -Ip $Ip -Paths $Paths -RemoteCommand "rm -rf '$remoteStageDir'")
        Remove-Item -LiteralPath $stageLocal -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$Config = Get-DevVmConfig -RepoRoot $RepoRoot
$Paths  = Get-DevVmPaths -Config $Config
$VmName = $Config["VM_NAME"]

if (-not (Test-Path -LiteralPath $Paths.DevKeyPath)) {
    throw "Dev SSH key not found at '$($Paths.DevKeyPath)'. Check VM_DATA_DIR in devvm.env or run '.\run-env.ps1 init'."
}
if (-not (Test-Path -LiteralPath $Paths.KnownHostsPath)) {
    New-Item -ItemType File -Path $Paths.KnownHostsPath -Force | Out-Null
}

Assert-HyperVAccess
Start-DevVm -VmName $VmName
$ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90

if ($Action -eq "ls") {
    $vmDir = if ([string]::IsNullOrWhiteSpace($Source)) { "/home/dev/Downloads" } else { Clean-UserPath $Source }
    $dirB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($vmDir))
    $pyLs = @'
import base64, os, subprocess, sys
p = os.path.expanduser(base64.b64decode(sys.argv[2]).decode("utf-8"))
sys.exit(subprocess.call(["ls", "-laht", p]))
'@
    $pyLsB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyLs.Replace("`r`n", "`n")))
    $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath `
        -RemoteCommand "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyLsB64' '$dirB64'"
    exit $rc
}

if ($Action -eq "pull") {
    Invoke-PullFromVm -Ip $ip -Paths $Paths -VmSource $Source -HostDest $Destination -IsDir:$Dir.IsPresent
    exit 0
}

if ($Action -eq "push") {
    Invoke-PushToVm -Ip $ip -Paths $Paths -HostSource $Source -VmDest $Destination -IsDir:$Dir.IsPresent
    exit 0
}

# Interactive wizard mode (default when run as .\file-ctl.ps1)
Write-Host ""
Write-Host "=== developer-infra File Transfer Wizard (VM '$VmName' @ $ip) ===" -ForegroundColor Cyan
Write-Host "Direction:"
Write-Host "  1) VM -> Host   (download from VM to Windows)"
Write-Host "  2) Host -> VM   (upload from Windows to VM)"
$dirChoice = (Read-Host "Select direction [1/2]").Trim()
if ($dirChoice -notin @("1", "2")) {
    throw "Invalid choice '$dirChoice'. Enter 1 or 2."
}

Write-Host ""
Write-Host "What are you transferring?"
Write-Host "  1) Single file"
Write-Host "  2) Folder (recursive)"
$typeChoice = (Read-Host "Select type [1/2]").Trim()
if ($typeChoice -notin @("1", "2")) {
    throw "Invalid choice '$typeChoice'. Enter 1 or 2."
}
$isDir = ($typeChoice -eq "2")

if ($dirChoice -eq "1") {
    Write-Host ""
    Write-Info "Recent items in /home/dev/Downloads:"
    [void](Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "ls -laht /home/dev/Downloads 2>/dev/null | head -n 15")
    Write-Host ""
    $srcPrompt = if ($isDir) { "Folder path inside VM (e.g. /home/dev/ubuntu-vpn)" } else { "File path inside VM (e.g. /home/dev/Downloads/file.zip)" }
    $vmSrc = Read-Host $srcPrompt
    $defaultHostDest = Join-Path $env:USERPROFILE "Downloads"
    $hostDst = Read-Host "Destination folder on Windows [Enter for $defaultHostDest]"
    if ([string]::IsNullOrWhiteSpace($hostDst)) { $hostDst = $defaultHostDest }
    Invoke-PullFromVm -Ip $ip -Paths $Paths -VmSource $vmSrc -HostDest $hostDst -IsDir:$isDir
} else {
    Write-Host ""
    $srcPrompt = if ($isDir) { "Folder path on Windows (e.g. C:\Users\...\my-folder)" } else { "File path on Windows (e.g. C:\Users\...\file.deb)" }
    $hostSrc = Read-Host $srcPrompt
    $vmDst = Read-Host "Destination folder inside VM [Enter for /home/dev/Downloads]"
    if ([string]::IsNullOrWhiteSpace($vmDst)) { $vmDst = "/home/dev/Downloads" }
    Invoke-PushToVm -Ip $ip -Paths $Paths -HostSource $hostSrc -VmDest $vmDst -IsDir:$isDir
}
