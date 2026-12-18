# ==============================================================================
# developer-infra v3.0 - Seamless GUI Launcher via Xpra 6.x + OpenSSH (app-ctl.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7). Enforces [ST] P0-3, P1-2, ST-4, ST-8:
#   - Forces native Windows OpenSSH via ACL-protected ssh config (`--ssh=ssh -F ...`)
#     with ZERO nested double quotes (safe on PS 5.1, PS 7+, and Cyrillic paths).
#   - Disables clipboard, file-transfer, open-files, open-url, printing, webcam,
#     microphone, speaker, and notifications by default.
#   - Appends visual `[VM]` badge to every forwarded window title.
#   - Runs strictly as unprivileged `dev` user (never `vmadmin`).
#   - Multi-window UX: launches Xpra client in background by default and auto-reuses
#     an already-running Xpra session so multiple VM apps stay open simultaneously
#     without blocking PowerShell or needing `-NoAttach`.
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "waterfox", "terminal", "run", "apps", "list", "attach", "detach", "stop", "stop-all", "status", "help")]
    [string]$Action = "",

    [Parameter(Position = 1)]
    [string]$TargetApp = "",

    [string]$Profile = "",
    [string]$Url = "",
    [string[]]$AppArgs = @(),
    [switch]$Clipboard,
    [switch]$Audio,
    [switch]$NoAttach,
    [switch]$Foreground
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $RepoRoot "vm\host\lib-common.ps1")
. (Join-Path $RepoRoot "vm\host\lib-hyperv.ps1")

function Show-Usage {
    @"
developer-infra v3.0 - Seamless VM GUI Controller (Xpra over OpenSSH)

Usage:
  .\app-ctl.ps1 waterfox [-Profile <name>] [-Url <url>] [-Clipboard] [-Audio] [-Foreground]
  .\app-ctl.ps1 terminal [-Profile <name>] [-Clipboard] [-Audio] [-Foreground]
  .\app-ctl.ps1 run <app|/path/to/bin> [-Profile <name>] [-AppArgs @(...)] [-Clipboard] [-Audio] [-Foreground]
  .\app-ctl.ps1 apps                Show all built-in and installed GUI apps in VM
  .\app-ctl.ps1 list                Show currently running GUI apps in VM
  .\app-ctl.ps1 attach [-Clipboard] [-Audio] [-Foreground]  Re-attach Xpra to running VM windows
  .\app-ctl.ps1 detach              Close local Windows Xpra viewer (keeps apps running in VM)
  .\app-ctl.ps1 stop <app> [-Profile <name>]
  .\app-ctl.ps1 stop-all
  .\app-ctl.ps1 status

Multi-window mode:
  By default, Xpra attaches in the background (tray icon) and is reused automatically.
  You can run multiple apps one after another from the same PowerShell window and all
  windows will stay open together on your Windows desktop.
  Pass -Foreground to keep Xpra logs attached to the current terminal (debug mode).
"@ | Write-Host
}

if ([string]::IsNullOrWhiteSpace($Action) -or $Action -eq "help") {
    Show-Usage
    exit 0
}

$Config = Get-DevVmConfig -RepoRoot $RepoRoot
$Paths  = Get-DevVmPaths -Config $Config
$VmName = $Config["VM_NAME"]

if ([string]::IsNullOrWhiteSpace($Profile)) {
    $Profile = $Config["WATERFOX_DEFAULT_PROFILE"]
}
if ($Profile -notmatch '^[A-Za-z0-9._-]{1,48}$') {
    throw "Invalid profile name '$Profile'. Allowed: [A-Za-z0-9._-] (1..48 chars)."
}

$XpraPidFile   = Join-Path $Paths.DataDir ("xpra-{0}.pid" -f $VmName)
$XpraFlagsFile = Join-Path $Paths.DataDir ("xpra-{0}.flags" -f $VmName)
$XpraOutLog    = Join-Path $Paths.DataDir ("xpra-{0}.out.log" -f $VmName)
$XpraErrLog    = Join-Path $Paths.DataDir ("xpra-{0}.err.log" -f $VmName)

function Get-RunningXpraClientPid {
    param(
        [string]$Ip,
        [string]$DisplayNum
    )
    # 1. Fast check via saved PID file
    if (Test-Path -LiteralPath $XpraPidFile) {
        $rawPid = (Get-Content -LiteralPath $XpraPidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($rawPid -and ($rawPid.Trim() -match '^\d+$')) {
            $proc = Get-Process -Id ([int]$rawPid.Trim()) -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'Xpra*') {
                return [int]$proc.Id
            }
        }
        Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
    }

    # 2. Fallback: scan running Xpra client processes matching this VM session
    try {
        $needle = "ssh://dev@${Ip}/${DisplayNum}"
        $procs = Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue
        foreach ($p in @($procs)) {
            if ($p.CommandLine -and $p.CommandLine.Contains($needle)) {
                return [int]$p.ProcessId
            }
        }
    } catch {
        # Best effort only
    }
    return 0
}

function Format-WinArgString {
    param([Parameter(Mandatory)][string[]]$ArgList)
    $parts = foreach ($a in $ArgList) {
        if ($a -match '[\s"]') {
            '"' + ($a -replace '"', '\"') + '"'
        } else {
            $a
        }
    }
    return ($parts -join ' ')
}

function Connect-XpraTransport {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [switch]$ForceForeground
    )

    $displayNum  = ($Config["XPRA_DISPLAY"] -replace '^:', '')
    $titleSuffix = $Config["XPRA_WINDOW_TITLE_SUFFIX"]
    $encoding    = if ([string]::IsNullOrWhiteSpace($Config["XPRA_ENCODING"])) { "auto" } else { $Config["XPRA_ENCODING"] }
    $clipFlag    = if ($Clipboard -or $Config["XPRA_CLIPBOARD_DEFAULT"] -eq "1") { "--clipboard=yes" } else { "--clipboard=no" }
    $speakerFlag = if ($Audio -or ($Config.ContainsKey("XPRA_SPEAKER_DEFAULT") -and $Config["XPRA_SPEAKER_DEFAULT"] -eq "1")) { "--speaker=on" } else { "--speaker=off" }
    $desiredSig  = "${clipFlag}|${speakerFlag}"

    if (-not $ForceForeground) {
        $existingPid = Get-RunningXpraClientPid -Ip $Ip -DisplayNum $displayNum
        if ($existingPid -gt 0) {
            $activeSig = ""
            if (Test-Path -LiteralPath $XpraFlagsFile) {
                $activeSig = [string](Get-Content -LiteralPath $XpraFlagsFile -ErrorAction SilentlyContinue | Select-Object -First 1)
            }
            if ($activeSig -eq $desiredSig) {
                Write-Ok "Xpra session is already active (PID $existingPid, $clipFlag, $speakerFlag); window will appear on your desktop automatically."
                return 0
            }
            Write-Info "Requested Xpra flags ($clipFlag, $speakerFlag) differ from active viewer (PID $existingPid); re-attaching viewer..."
            Stop-Process -Id $existingPid -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 400
        }
    }

    $xpraExe = Find-XpraClient -Config $Config
    if ([string]::IsNullOrWhiteSpace($xpraExe)) {
        throw "Windows Xpra 6.x client not found. Install Xpra 6.x (https://xpra.org/trac/wiki/Download) or set XPRA_CLIENT_PATH in devvm.env."
    }

    # P1-2 / ST-4: Force native Windows OpenSSH using generated SSH config (zero nested quotes)
    $sshCfgSafe = Ensure-DevSshConfig -Paths $Paths
    $sshCmd     = "ssh -F $sshCfgSafe"

    $xpraArgs = @(
        "attach",
        "ssh://dev@${Ip}/${displayNum}",
        "--ssh=$sshCmd",
        "--title=@title@ $titleSuffix",
        "--encoding=$encoding",
        "--opengl=no",
        $clipFlag,
        "--file-transfer=no",
        "--open-files=no",
        "--open-url=no",
        "--printing=no",
        "--webcam=no",
        "--microphone=off",
        $speakerFlag,
        "--av-sync=no",
        "--notifications=no",
        "--tray=yes"
    )

    $prevPyEnc = $env:PYTHONIOENCODING
    $env:PYTHONIOENCODING = "utf-8:replace"
    try {
        if ($ForceForeground) {
            Write-Info "Attaching hardened Xpra 6.x window transport in foreground ($clipFlag, $speakerFlag, title badge '$titleSuffix')..."
            & $xpraExe @xpraArgs
            return [int]$LASTEXITCODE
        }

        Write-Info "Starting background hardened Xpra 6.x session ($clipFlag, $speakerFlag, title badge '$titleSuffix')..."
        Ensure-Directory $Paths.DataDir
        $argStr = Format-WinArgString -ArgList $xpraArgs
        $proc = Start-Process -FilePath $xpraExe `
            -ArgumentList $argStr `
            -WindowStyle Hidden `
            -RedirectStandardOutput $XpraOutLog `
            -RedirectStandardError $XpraErrLog `
            -PassThru
        Set-Content -LiteralPath $XpraPidFile -Value ([string]$proc.Id) -Encoding ASCII
        Set-Content -LiteralPath $XpraFlagsFile -Value $desiredSig -Encoding ASCII
        Start-Sleep -Milliseconds 1200
        if ($proc.HasExited) {
            Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
            Write-WarnMsg "Background Xpra client exited immediately (exit=$($proc.ExitCode)). Check $XpraErrLog or retry with -Foreground."
            return [int]$proc.ExitCode
        }
        Write-Ok "Background Xpra client running (PID $($proc.Id), tray icon active). You can launch more apps from this terminal."
        return 0
    } finally {
        $env:PYTHONIOENCODING = $prevPyEnc
    }
}

if ($Action -eq "detach") {
    $displayNum = ($Config["XPRA_DISPLAY"] -replace '^:', '')
    $stoppedAny = $false
    if (Test-Path -LiteralPath $XpraPidFile) {
        $rawPid = (Get-Content -LiteralPath $XpraPidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($rawPid -and ($rawPid.Trim() -match '^\d+$')) {
            $proc = Get-Process -Id ([int]$rawPid.Trim()) -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'Xpra*') {
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                $stoppedAny = $true
            }
        }
        Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
    if (-not $stoppedAny) {
        try {
            $procs = Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue
            foreach ($p in @($procs)) {
                if ($p.CommandLine -and $p.CommandLine.Contains("ssh://dev@") -and $p.CommandLine.Contains("/${displayNum}")) {
                    Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue
                    $stoppedAny = $true
                }
            }
        } catch {
            # Ignore WMI errors
        }
    }
    if ($stoppedAny) {
        Write-Ok "Detached local Windows Xpra viewer. VM apps keep running in background; run '.\app-ctl.ps1 attach' to bring windows back."
    } else {
        Write-Info "No active local Xpra viewer found for VM '$VmName'."
    }
    exit 0
}

Assert-HyperVAccess
Start-DevVm -VmName $VmName
$ip = Get-DevVmIp -VmName $VmName -TimeoutSec 90

switch ($Action) {
    "apps" {
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "/usr/local/bin/app-ctl apps"
        exit $rc
    }
    "list" {
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "/usr/local/bin/app-ctl list"
        exit $rc
    }
    "status" {
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "/usr/local/bin/app-ctl status"
        exit $rc
    }
    "attach" {
        $rc = Connect-XpraTransport -Ip $ip -ForceForeground:$Foreground
        exit $rc
    }
    "stop-all" {
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "/usr/local/bin/app-ctl stop-all"
        exit $rc
    }
    "stop" {
        if ([string]::IsNullOrWhiteSpace($TargetApp) -or $TargetApp -notmatch '^[A-Za-z0-9._/@+-]{1,128}$' -or $TargetApp.Contains("..")) {
            throw "Specify valid app to stop: .\app-ctl.ps1 stop <app> [-Profile <name>]"
        }
        $cmd = "/usr/local/bin/app-ctl stop '$TargetApp' --profile '$Profile'"
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $cmd
        exit $rc
    }
    { $_ -in @("waterfox", "terminal", "run") } {
        $launchApp = if ($Action -eq "run") { $TargetApp } else { $Action }
        if ([string]::IsNullOrWhiteSpace($launchApp) -or $launchApp -notmatch '^[A-Za-z0-9._/@+-]{1,128}$' -or $launchApp.Contains("..")) {
            throw "Specify a valid Linux app binary or preset name: .\app-ctl.ps1 run <app> (e.g. telegram-desktop, code, xterm)"
        }

        $launchCmd = "/usr/local/bin/app-ctl launch '$launchApp' --profile '$Profile'"
        if ($launchApp -eq "waterfox" -and -not [string]::IsNullOrWhiteSpace($Url)) {
            $safeUrl = $Url.Replace("'", "'\''")
            $launchCmd += " --url '$safeUrl'"
        }
        if ($AppArgs.Count -gt 0) {
            $quotedExtra = @($AppArgs | ForEach-Object { "'" + ([string]$_).Replace("'", "'\''") + "'" }) -join " "
            $launchCmd += " -- $quotedExtra"
        }

        Write-Info "Launching '$launchApp' (profile='$Profile') inside VM '$VmName' as unprivileged 'dev'..."
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $launchCmd
        if ($rc -ne 0) {
            throw "Guest app-ctl failed (exit=$rc)."
        }

        if ($NoAttach) {
            Write-Ok "App launched in background (-NoAttach)."
            exit 0
        }

        $xpraRc = Connect-XpraTransport -Ip $ip -ForceForeground:$Foreground
        exit $xpraRc
    }
}
