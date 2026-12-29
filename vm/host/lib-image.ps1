# ==============================================================================
# developer-infra v3.0 - Cloud Image, VHDX Conversion & Native IMAPI2FS seed.iso
# ==============================================================================
# Pure 7-bit ASCII (ST-7). Satisfies [ST] P0-2 (D22) and ST-4:
#   - Official generic Ubuntu 24.04 Cloud Image + mandatory SHA256SUMS check.
#   - qcow2 -> dynamic VHDX via Windows qemu-img.exe or non-docker WSL2 distro
#     piped over stdin (zero PowerShell 5.1 double-quote stripping).
#   - Native Windows COM IMAPI2FS.MsftFileSystemImage builds ISO9660+Joliet
#     seed.iso (volume label `cidata`) with ZERO Mount-VHD usage.
# ==============================================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Invoke-FileDownload {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile,
        [string]$ProxyUrl = ""
    )
    $params = @{
        Uri                = $Uri
        OutFile            = $OutFile
        UseBasicParsing    = $true
        MaximumRedirection = 10
    }
    if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) {
        $params["Proxy"] = $ProxyUrl
    }
    Invoke-WebRequest @params
}

function Get-UbuntuCloudImage {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths
    )
    Ensure-Directory $Paths.ImagesDir

    $imgUrl   = $Config["UBUNTU_CLOUDIMG_URL"]
    $sumsUrl  = $Config["UBUNTU_CLOUDIMG_SHA256_URL"]
    $proxyUrl = [string]$Config["VM_BOOTSTRAP_PROXY"]

    $imgName  = Split-Path -Leaf ([System.Uri]$imgUrl).AbsolutePath
    $imgPath  = Join-Path $Paths.ImagesDir $imgName
    $sumsPath = Join-Path $Paths.ImagesDir "SHA256SUMS"

    Write-Info "Fetching official SHA256SUMS from $sumsUrl ..."
    Invoke-FileDownload -Uri $sumsUrl -OutFile $sumsPath -ProxyUrl $proxyUrl

    $expectedHash = $null
    foreach ($line in (Get-Content -LiteralPath $sumsPath -Encoding UTF8)) {
        if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
            $candidateName = $Matches[2].Trim()
            if ($candidateName -eq $imgName) {
                $expectedHash = $Matches[1].ToLowerInvariant()
                break
            }
        }
    }
    if (-not $expectedHash) {
        throw "Could not find SHA256 entry for '$imgName' in $sumsUrl."
    }

    if (Test-Path -LiteralPath $imgPath) {
        $cachedHash = (Get-FileHash -LiteralPath $imgPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($cachedHash -eq $expectedHash) {
            Write-Ok "Cached Ubuntu Cloud Image verified (SHA256 matches): $imgPath"
            return $imgPath
        }
        Write-WarnMsg "Cached image checksum differs from latest SHA256SUMS; re-downloading..."
        Remove-Item -LiteralPath $imgPath -Force
    }

    Write-Info "Downloading Ubuntu 24.04 Cloud Image ($imgName)..."
    Invoke-FileDownload -Uri $imgUrl -OutFile $imgPath -ProxyUrl $proxyUrl

    try {
        Assert-FileSha256 -FilePath $imgPath -ExpectedHex $expectedHash
    } catch {
        Remove-Item -LiteralPath $imgPath -Force -ErrorAction SilentlyContinue
        throw
    }

    Write-Ok "Verified Ubuntu Cloud Image SHA256: $expectedHash"
    return $imgPath
}

function Convert-Qcow2ToVhdx {
    param(
        [Parameter(Mandatory)][string]$Qcow2Path,
        [Parameter(Mandatory)][string]$VhdxPath,
        [Parameter(Mandatory)][hashtable]$Paths,
        [int]$DiskSizeGb = 40
    )
    Ensure-Directory (Split-Path -Parent $VhdxPath)
    if (Test-Path -LiteralPath $VhdxPath) {
        Remove-Item -LiteralPath $VhdxPath -Force
    }

    $localTool = Join-Path (Join-Path $Paths.DataDir "tools") "qemu-img.exe"
    $qemuWin   = Get-Command qemu-img.exe -ErrorAction SilentlyContinue
    if (-not $qemuWin -and (Test-Path -LiteralPath $localTool)) {
        $qemuWin = @{ Source = $localTool }
    }

    if ($qemuWin) {
        Write-Info "Converting qcow2 -> dynamic VHDX using Windows qemu-img.exe..."
        & $qemuWin.Source convert -f qcow2 -O vhdx -o subformat=dynamic $Qcow2Path $VhdxPath | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "Windows qemu-img.exe conversion failed (exit=$LASTEXITCODE)."
        }
    } else {
        $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
        $distro = Get-WslLinuxDistro
        if (-not $wsl -or [string]::IsNullOrWhiteSpace($distro)) {
            throw "Neither qemu-img.exe nor a Linux WSL2 distro (non-docker-desktop) was found. Install qemu-img or WSL2 Ubuntu + qemu-utils."
        }
        $srcWin = Get-ShortOrNormalPath -Path $Qcow2Path
        $dstDir = Get-ShortOrNormalPath -Path (Split-Path -Parent $VhdxPath)
        $dstWin = Join-Path $dstDir (Split-Path -Leaf $VhdxPath)
        $srcEsc = $srcWin.Replace("'", "'\''")
        $dstEsc = $dstWin.Replace("'", "'\''")

        # Pipe script through tr -d '\r' | bash -s to strip PowerShell CRLF and avoid PS 5.1 quote stripping
        $bashScript = @(
            "set -euo pipefail"
            "if ! command -v qemu-img >/dev/null 2>&1; then echo 'MISSING_QEMU_IMG' >&2; exit 42; fi"
            "SRC=`$(wslpath -u '$srcEsc')"
            "DST=`$(wslpath -u '$dstEsc')"
            "qemu-img convert -f qcow2 -O vhdx -o subformat=dynamic `"`$SRC`" `"`$DST`""
        ) -join "`n"

        Write-Info "Converting qcow2 -> dynamic VHDX via WSL2 distro '$distro'..."
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $bashScript | & $wsl.Source -d $distro -- sh -c "tr -d '\r' | bash -s" | Out-Host
            $wslRc = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }
        if ($wslRc -eq 42) {
            throw "qemu-img is not installed in WSL2 '$distro'. Install once with: wsl -d $distro -- sudo apt-get update; wsl -d $distro -- sudo apt-get install -y qemu-utils"
        }
        if ($wslRc -ne 0) {
            throw "WSL2 qemu-img conversion failed (exit=$wslRc)."
        }
    }

    if (-not (Test-Path -LiteralPath $VhdxPath)) {
        throw "Expected VHDX was not created at $VhdxPath."
    }

    $targetBytes = [uint64]$DiskSizeGb * 1GB
    $vhdInfo = Get-VHD -Path $VhdxPath
    if ($vhdInfo.Size -lt $targetBytes) {
        Write-Info "Resizing dynamic VHDX to ${DiskSizeGb} GB..."
        Resize-VHD -Path $VhdxPath -SizeBytes $targetBytes
    }
    Write-Ok "Dynamic VHDX ready: $VhdxPath (${DiskSizeGb} GB max)"
}

function Read-GuestFileBase64 {
    param([Parameter(Mandatory)][string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) {
        throw "Missing required guest asset: $FilePath"
    }
    $bytes = [System.IO.File]::ReadAllBytes($FilePath)
    $text  = [System.Text.Encoding]::UTF8.GetString($bytes).Replace("`r`n", "`n")
    $lfBytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    return [System.Convert]::ToBase64String($lfBytes)
}

function Write-Utf8NoBomLf {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content
    )
    $normalized = $Content.Replace("`r`n", "`n")
    $utf8NoBom  = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8NoBom)
}

function Ensure-ImapiStreamHelper {
    if ("DevInfra.ImapiIsoWriter" -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace DevInfra {
    public static class ImapiIsoWriter {
        public static void WriteIStreamToFile(object comStream, string outputPath) {
            IStream stream = (IStream)comStream;
            using (FileStream fs = new FileStream(outputPath, FileMode.Create, FileAccess.Write, FileShare.None)) {
                byte[] buffer = new byte[65536];
                IntPtr bytesReadPtr = Marshal.AllocHGlobal(sizeof(int));
                try {
                    while (true) {
                        stream.Read(buffer, buffer.Length, bytesReadPtr);
                        int bytesRead = Marshal.ReadInt32(bytesReadPtr);
                        if (bytesRead <= 0) break;
                        fs.Write(buffer, 0, bytesRead);
                    }
                } finally {
                    Marshal.FreeHGlobal(bytesReadPtr);
                    Marshal.ReleaseComObject(stream);
                }
            }
        }
    }
}
"@
}

function New-CloudInitSeedIso {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths
    )

    $guestRoot    = Join-Path $RepoRoot "vm\guest"
    $userDataTmpl = Join-Path $guestRoot "cloud-init\user-data.tmpl"
    $metaDataTmpl = Join-Path $guestRoot "cloud-init\meta-data.tmpl"

    $devPub   = (Get-Content -LiteralPath $Paths.DevPubPath -Raw -Encoding UTF8).Trim()
    $adminPub = (Get-Content -LiteralPath $Paths.AdminPubPath -Raw -Encoding UTF8).Trim()
    $instId   = "{0}-{1}" -f $Config["VM_NAME"], ([DateTime]::UtcNow.ToString("yyyyMMddHHmmss"))

    $userData = [System.IO.File]::ReadAllText($userDataTmpl, [System.Text.Encoding]::UTF8)
    $metaData = [System.IO.File]::ReadAllText($metaDataTmpl, [System.Text.Encoding]::UTF8)

    $replacements = @{
        "__VM_HOSTNAME__"             = [string]$Config["VM_HOSTNAME"]
        "__VMADMIN_SSH_PUBKEY__"      = $adminPub
        "__DEV_SSH_PUBKEY__"          = $devPub
        "__VM_ZRAM_SIZE_MB__"         = [string]$Config["VM_ZRAM_SIZE_MB"]
        "__VM_BLOCK_HOST_LAN__"       = [string]$Config["VM_BLOCK_HOST_LAN"]
        "__VM_DISABLE_IPV6__"         = [string]$Config["VM_DISABLE_IPV6"]
        "__VM_KEYBOARD_LAYOUTS__"     = [string]$Config["VM_KEYBOARD_LAYOUTS"]
        "__VM_BOOTSTRAP_PROXY__"      = [string]$Config["VM_BOOTSTRAP_PROXY"]
        "__WATERFOX_PRIVACY_PRESET__" = [string]$Config["WATERFOX_PRIVACY_PRESET"]
        "__WATERFOX_DOWNLOAD_URL__"   = [string]$Config["WATERFOX_DOWNLOAD_URL"]
        "__WATERFOX_SHA256__"         = [string]$Config["WATERFOX_SHA256"]
        "__B64_LAN_GUARD_SH__"        = Read-GuestFileBase64 (Join-Path $guestRoot "bin\devinfra-lan-guard.sh")
        "__B64_LAN_GUARD_SERVICE__"   = Read-GuestFileBase64 (Join-Path $guestRoot "systemd\devinfra-lan-guard.service")
        "__B64_LAN_GUARD_HOOK__"      = Read-GuestFileBase64 (Join-Path $guestRoot "systemd\90-devinfra-lan-guard")
        "__B64_APP_CTL__"                  = Read-GuestFileBase64 (Join-Path $guestRoot "bin\app-ctl")
        "__B64_OPEN_URL__"                 = Read-GuestFileBase64 (Join-Path $guestRoot "bin\devinfra-open-url")
        "__B64_WATERFOX_GUARD_DESKTOP__"   = Read-GuestFileBase64 (Join-Path $guestRoot "desktop\devinfra-waterfox-guard.desktop")
        "__B64_APP_INSTALL_SH__"           = Read-GuestFileBase64 (Join-Path $guestRoot "bin\devinfra-app-install.sh")
        "__B64_INSTALL_WATERFOX_SH__" = Read-GuestFileBase64 (Join-Path $guestRoot "bin\install-waterfox.sh")
        "__B64_SYNC_EXIT_TZ_SH__"     = Read-GuestFileBase64 (Join-Path $guestRoot "bin\sync-exit-tz.sh")
        "__B64_XPRA_SERVICE__"        = Read-GuestFileBase64 (Join-Path $guestRoot "systemd\xpra@.service")
        "__B64_XPRA_XORG_CONF__"      = Read-GuestFileBase64 (Join-Path $guestRoot "xpra\xorg.conf")
        "__B64_XPRA_XSERVER__"        = Read-GuestFileBase64 (Join-Path $guestRoot "bin\devinfra-xpra-xserver")
        "__B64_WF_POLICY_BALANCED__"  = Read-GuestFileBase64 (Join-Path $guestRoot "waterfox\policies.balanced.json")
        "__B64_WF_POLICY_STRICT__"    = Read-GuestFileBase64 (Join-Path $guestRoot "waterfox\policies.strict-rfp.json")
    }

    foreach ($k in $replacements.Keys) {
        $userData = $userData.Replace($k, $replacements[$k])
    }
    if ($userData -match '__[A-Z0-9_]+__') {
        throw "Unreplaced placeholder detected in rendered user-data: $($Matches[0])"
    }

    $metaData = $metaData.Replace("__INSTANCE_ID__", $instId).Replace("__VM_HOSTNAME__", [string]$Config["VM_HOSTNAME"])

    $stageDir = Join-Path ([System.IO.Path]::GetTempPath()) ("devinfra-cidata-" + [Guid]::NewGuid().ToString("N"))
    Ensure-Directory $stageDir
    try {
        Write-Utf8NoBomLf -Path (Join-Path $stageDir "user-data") -Content $userData
        Write-Utf8NoBomLf -Path (Join-Path $stageDir "meta-data") -Content $metaData

        Ensure-Directory (Split-Path -Parent $Paths.SeedIsoPath)
        if (Test-Path -LiteralPath $Paths.SeedIsoPath) {
            Remove-Item -LiteralPath $Paths.SeedIsoPath -Force
        }

        Write-Info "Building NoCloud seed.iso (label 'cidata') via native Windows IMAPI2FS..."
        Ensure-ImapiStreamHelper

        $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        # FileSystemsToCreate: 3 = ISO9660 (1) + Joliet (2)
        $fsi.FileSystemsToCreate = 3
        $fsi.VolumeName = "cidata"
        $fsi.Root.AddTree($stageDir, $false)

        $result = $fsi.CreateResultImage()
        [DevInfra.ImapiIsoWriter]::WriteIStreamToFile($result.ImageStream, $Paths.SeedIsoPath)

        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($result)
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($fsi)
    } finally {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path -LiteralPath $Paths.SeedIsoPath)) {
        throw "Failed to create seed.iso at $($Paths.SeedIsoPath)"
    }
    Write-Ok "Created NoCloud seed.iso (native IMAPI2FS): $($Paths.SeedIsoPath)"
}
