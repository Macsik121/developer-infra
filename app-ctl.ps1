# ==============================================================================
# developer-infra v3.0 - Seamless GUI Launcher via Xpra 6.x + OpenSSH (app-ctl.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7). Enforces [ST] P0-3, P1-2, ST-4, ST-8:
#   - Forces native Windows OpenSSH via ACL-protected ssh config (`--ssh=ssh -F ...`)
#     with ZERO nested double quotes (safe on PS 5.1, PS 7+, and Cyrillic paths).
#   - Disables clipboard, file-transfer, open-files, open-url, printing, webcam,
#     microphone, speaker, and notifications by default.
#   - Appends visual `[VM]` badge to every forwarded window title.
#   - Runs strictly as unprivileged `dev` user (except `policy` which uses `vmadmin`).
#   - Multi-window UX: launches Xpra client in background by default, verifies live
#     guest attachment + IP/flag parity, and cleanly terminates process trees on
#     re-attach/detach so child ssh.exe never locks log files.
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "waterfox", "terminal", "run", "restart", "logs", "apps", "list", "attach", "detach", "fix-clipboard", "policy", "stop", "stop-all", "status", "help")]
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
  .\app-ctl.ps1 restart <app> [-Profile <name>] [-Clipboard] [-Audio] [-Foreground]
  .\app-ctl.ps1 logs <app> [-Profile <name>]  Show recent stdout/stderr log for an app
  .\app-ctl.ps1 apps                Show all built-in and installed GUI apps in VM
  .\app-ctl.ps1 list                Show currently running GUI apps in VM
  .\app-ctl.ps1 attach [-Clipboard] [-Audio] [-Foreground]  Re-attach Xpra to running VM windows
  .\app-ctl.ps1 detach              Close local Windows Xpra viewer (keeps apps running in VM)
  .\app-ctl.ps1 fix-clipboard       Reset stuck Win32/Xpra clipboard sync without closing VM apps
  .\app-ctl.ps1 policy <show|clipboard-on|clipboard-off|audio-on|audio-off>
                                    Safely manage root-owned /etc/devinfra/xpra.env (via vmadmin)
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

$XpraPidFile       = Join-Path $Paths.DataDir ("xpra-{0}.pid" -f $VmName)
$XpraTunnelPidFile = Join-Path $Paths.DataDir ("xpra-{0}.tunnel.pid" -f $VmName)
$XpraFlagsFile     = Join-Path $Paths.DataDir ("xpra-{0}.flags" -f $VmName)
$XpraOutLog        = Join-Path $Paths.DataDir ("xpra-{0}.out.log" -f $VmName)
$XpraErrLog        = Join-Path $Paths.DataDir ("xpra-{0}.err.log" -f $VmName)

function Stop-XpraProcessTree {
    param([Parameter(Mandatory)][int]$ProcessId)
    if ($ProcessId -le 0) { return }
    # Terminate Xpra and its child ssh.exe together so redirected log files & Xpra.log are released immediately.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $tk = Get-Command taskkill.exe -ErrorAction SilentlyContinue
        if ($tk) {
            & $tk.Source /PID $ProcessId /T /F 2>$null | Out-Null
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
            break
        }
        Start-Sleep -Milliseconds 150
    }
}

function Stop-XpraTunnelProcess {
    param([string]$DisplayNum = "")
    if (Test-Path -LiteralPath $XpraTunnelPidFile) {
        $rawTid = (Get-Content -LiteralPath $XpraTunnelPidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($rawTid -and ($rawTid.Trim() -match '^\d+$')) {
            $tidInt = [int]$rawTid.Trim()
            $tproc = Get-Process -Id $tidInt -ErrorAction SilentlyContinue
            if ($tproc -and $tproc.ProcessName -like 'ssh*') {
                Stop-XpraProcessTree -ProcessId $tidInt
            }
        }
        Remove-Item -LiteralPath $XpraTunnelPidFile -Force -ErrorAction SilentlyContinue
    }
    try {
        $sshProcs = Get-CimInstance Win32_Process -Filter "Name = 'ssh.exe'" -ErrorAction SilentlyContinue
        foreach ($p in @($sshProcs)) {
            if (-not $p.CommandLine) { continue }
            $cl = [string]$p.CommandLine
            if ($cl.Contains("127.0.0.1:") -and $cl.Contains("/xpra/") -and $cl.Contains("dev@")) {
                if ([string]::IsNullOrWhiteSpace($DisplayNum) -or $cl.Contains($DisplayNum)) {
                    Stop-XpraProcessTree -ProcessId ([int]$p.ProcessId)
                }
            }
        }
    } catch {
        # Best effort only
    }
}

function Test-LocalTcpPortListening {
    param([Parameter(Mandatory)][int]$Port)
    try {
        $eps = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        foreach ($ep in $eps) {
            if ($ep.Port -eq $Port -and $ep.Address.Equals([System.Net.IPAddress]::Loopback)) {
                return $true
            }
        }
    } catch {
        return $false
    }
    return $false
}

function Get-GuestXpraSocketPath {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$DisplayNum
    )
    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) { return "" }
    $probeCmd = "rdir=/run/user/`$(id -u); for s in `$rdir/xpra/devinfra-${DisplayNum}.sock `$rdir/xpra/${DisplayNum}/socket `$rdir/xpra/*-${DisplayNum}; do [ -S `$s ] && printf '%s\n' `$s && exit 0; done; exit 1"
    $sshArgs = @(Get-SshBaseArgs -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath)
    $sshArgs += "dev@${Ip}"
    $sshArgs += $probeCmd
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $ssh.Source @sshArgs 2>$null)
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($rc -ne 0 -or -not $out) { return "" }
    $sockPath = ([string]($out | Select-Object -First 1)).Trim()
    if ($sockPath -match '^/[A-Za-z0-9._/-]+$') {
        return $sockPath
    }
    return ""
}

function Start-XpraSshTunnel {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$DisplayNum,
        [Parameter(Mandatory)][string]$SshConfigPath
    )
    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) { return $null }

    $remoteSock = Get-GuestXpraSocketPath -Ip $Ip -DisplayNum $DisplayNum
    if ([string]::IsNullOrWhiteSpace($remoteSock)) {
        return $null
    }

    $localPort = Get-FreeLocalTcpPort
    $tunArgs = @(
        "-F", $SshConfigPath,
        "-N", "-T",
        "-o", "ExitOnForwardFailure=yes",
        "-o", "Compression=no",
        "-L", "127.0.0.1:${localPort}:${remoteSock}",
        "dev@${Ip}"
    )
    $tunArgStr = ConvertTo-Win32ArgString -ArgList $tunArgs
    try {
        $tunProc = Start-Process -FilePath $ssh.Source -ArgumentList $tunArgStr -WindowStyle Hidden -PassThru
    } catch {
        return $null
    }

    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        if ($tunProc.HasExited) {
            break
        }
        if (Test-LocalTcpPortListening -Port $localPort) {
            $ready = $true
            break
        }
        Start-Sleep -Milliseconds 100
    }

    if ($ready -and (-not $tunProc.HasExited)) {
        Ensure-Directory $Paths.DataDir
        Set-Content -LiteralPath $XpraTunnelPidFile -Value ([string]$tunProc.Id) -Encoding ASCII
        return @{
            Pid          = [int]$tunProc.Id
            Port         = $localPort
            RemoteSocket = $remoteSock
        }
    }

    Stop-XpraProcessTree -ProcessId ([int]$tunProc.Id)
    Remove-Item -LiteralPath $XpraTunnelPidFile -Force -ErrorAction SilentlyContinue
    return $null
}

function Test-ActiveXpraTunnelHealthy {
    if (-not (Test-Path -LiteralPath $XpraTunnelPidFile)) {
        return $false
    }
    $rawTid = (Get-Content -LiteralPath $XpraTunnelPidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($rawTid -and ($rawTid.Trim() -match '^\d+$')) {
        $tproc = Get-Process -Id ([int]$rawTid.Trim()) -ErrorAction SilentlyContinue
        if ($tproc -and $tproc.ProcessName -like 'ssh*') {
            return $true
        }
    }
    return $false
}

function Get-RunningXpraClientPid {
    param(
        [string]$Ip,
        [string]$DisplayNum
    )
    $sshNeedle = "ssh://dev@${Ip}/${DisplayNum}"
    # 1. Fast check via saved PID file, verifying it still targets the current VM IP & display
    if (Test-Path -LiteralPath $XpraPidFile) {
        $rawPid = (Get-Content -LiteralPath $XpraPidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($rawPid -and ($rawPid.Trim() -match '^\d+$')) {
            $pidInt = [int]$rawPid.Trim()
            $proc = Get-Process -Id $pidInt -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -like 'Xpra*') {
                $cimProc = Get-CimInstance Win32_Process -Filter "ProcessId = $pidInt" -ErrorAction SilentlyContinue
                if ($cimProc -and $cimProc.CommandLine) {
                    $cl = [string]$cimProc.CommandLine
                    if ($cl.Contains($sshNeedle)) {
                        return $pidInt
                    }
                    if ($cl.Contains("tcp://127.0.0.1:")) {
                        $flagOk = $false
                        if (Test-Path -LiteralPath $XpraFlagsFile) {
                            $fRaw = ([string](Get-Content -LiteralPath $XpraFlagsFile -ErrorAction SilentlyContinue | Select-Object -First 1)).Trim()
                            $fParts = $fRaw.Split([char[]]@('|'))
                            if ($fParts.Count -ge 2 -and $fParts[0] -eq $Ip -and $fParts[1] -eq $DisplayNum) {
                                $flagOk = $true
                            }
                        }
                        if ($flagOk -and (Test-ActiveXpraTunnelHealthy)) {
                            return $pidInt
                        }
                    }
                    # Stale Xpra client attached to an old VM IP or dead tunnel: clean it up
                    Stop-XpraProcessTree -ProcessId $pidInt
                    Stop-XpraTunnelProcess -DisplayNum $DisplayNum
                } else {
                    return $pidInt
                }
            }
        }
        Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
        Stop-XpraTunnelProcess -DisplayNum $DisplayNum
    }

    # 2. Fallback: scan running Xpra client processes matching this VM session
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue
        foreach ($p in @($procs)) {
            if ($p.CommandLine -and $p.CommandLine.Contains($sshNeedle)) {
                return [int]$p.ProcessId
            }
        }
    } catch {
        # Best effort only
    }
    return 0
}

function Get-GuestXpraClientCount {
    param([Parameter(Mandatory)][string]$Ip)
    $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $ssh) { return -1 }
    $sshArgs = @(Get-SshBaseArgs -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath)
    $sshArgs += "dev@${Ip}"
    $sshArgs += "/usr/local/bin/app-ctl clients"
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $ssh.Source @sshArgs 2>$null)
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($rc -ne 0 -or -not $out) { return -1 }
    $first = ([string]($out | Select-Object -First 1)).Trim()
    if ($first -match '^\d+$') {
        return [int]$first
    }
    return -1
}

function Format-WinArgString {
    param([Parameter(Mandatory)][string[]]$ArgList)
    return (ConvertTo-Win32ArgString -ArgList $ArgList)
}

function Stop-AllSessionXpraClients {
    param([Parameter(Mandatory)][string]$DisplayNum)
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue
        foreach ($p in @($procs)) {
            if (-not $p.CommandLine) { continue }
            $cl = [string]$p.CommandLine
            $isSshSession = ($cl.Contains("ssh://dev@") -and $cl.Contains("/${DisplayNum}"))
            $isTunSession = ($cl.Contains("tcp://127.0.0.1:") -and $cl.Contains("--title=@title@"))
            if ($isSshSession -or $isTunSession) {
                Stop-XpraProcessTree -ProcessId ([int]$p.ProcessId)
            }
        }
    } catch {
        # Best effort only
    }
    Stop-XpraTunnelProcess -DisplayNum $DisplayNum
}

function Connect-XpraTransport {
    param(
        [Parameter(Mandatory)][string]$Ip,
        [switch]$ForceForeground,
        [switch]$AllowFlagDowngrade,
        [switch]$ForceReconnect,
        [switch]$ForceClipboard
    )

    $displayNum  = ($Config["XPRA_DISPLAY"] -replace '^:', '')
    $titleSuffix = $Config["XPRA_WINDOW_TITLE_SUFFIX"]
    $encoding    = if ([string]::IsNullOrWhiteSpace($Config["XPRA_ENCODING"])) { "auto" } else { $Config["XPRA_ENCODING"] }
    $openglMode  = if ($Config.ContainsKey("XPRA_OPENGL") -and -not [string]::IsNullOrWhiteSpace($Config["XPRA_OPENGL"])) { $Config["XPRA_OPENGL"].Trim().ToLowerInvariant() } else { "noprobe" }
    # Xpra 6.5.x glprobe.py crashes on Cyrillic Windows profiles (Fontconfig CP1251 stderr -> Python 3.14 UTF-8 UnicodeDecodeError)
    if ($openglMode -eq "probe" -and ($env:USERPROFILE -match '[^\x00-\x7F]')) {
        $openglMode = "noprobe"
    }

    $perf = Resolve-XpraPerfProfile -Config $Config

    $prevClipOn = $false
    $prevSpkOn  = $false
    if (Test-Path -LiteralPath $XpraFlagsFile) {
        $prevSigRaw = ([string](Get-Content -LiteralPath $XpraFlagsFile -ErrorAction SilentlyContinue | Select-Object -First 1)).Trim()
        $prevParts  = $prevSigRaw.Split([char[]]@('|'))
        if ($prevParts.Count -ge 4 -and $prevParts[0] -eq $Ip -and $prevParts[1] -eq $displayNum) {
            if ($prevParts[2] -eq "--clipboard=yes") { $prevClipOn = $true }
            if ($prevParts[3] -eq "--speaker=on")    { $prevSpkOn  = $true }
        }
    }

    $useClip     = $ForceClipboard -or $Clipboard -or ($Config["XPRA_CLIPBOARD_DEFAULT"] -eq "1") -or ((-not $AllowFlagDowngrade) -and $prevClipOn)
    $useSpk      = $Audio -or ($Config.ContainsKey("XPRA_SPEAKER_DEFAULT") -and $Config["XPRA_SPEAKER_DEFAULT"] -eq "1") -or ((-not $AllowFlagDowngrade) -and $prevSpkOn)
    $clipFlag    = if ($useClip) { "--clipboard=yes" } else { "--clipboard=no" }
    $speakerFlag = if ($useSpk)  { "--speaker=on" } else { "--speaker=off" }
    $desiredSig  = "${Ip}|${displayNum}|${clipFlag}|${speakerFlag}|$($perf.SignatureToken)"

    if (-not $ForceForeground) {
        $existingPid = Get-RunningXpraClientPid -Ip $Ip -DisplayNum $displayNum
        if ($existingPid -gt 0) {
            if ($ForceReconnect) {
                Write-Info "Re-attaching Xpra viewer (PID $existingPid) with profile=$($perf.ProfileName), $clipFlag, $speakerFlag..."
                Stop-XpraProcessTree -ProcessId $existingPid
                Stop-AllSessionXpraClients -DisplayNum $displayNum
                Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 300
                $existingPid = 0
            }
        }
        if ($existingPid -gt 0) {
            $activeSig = ""
            if (Test-Path -LiteralPath $XpraFlagsFile) {
                $activeSig = ([string](Get-Content -LiteralPath $XpraFlagsFile -ErrorAction SilentlyContinue | Select-Object -First 1)).Trim()
            }
            $activeParts = $activeSig.Split([char[]]@('|'))
            $sameTarget  = ($activeParts.Count -ge 4 -and $activeParts[0] -eq $Ip -and $activeParts[1] -eq $displayNum)
            $activeClip  = if ($sameTarget) { $activeParts[2] } else { "" }
            $activeSpk   = if ($sameTarget) { $activeParts[3] } else { "" }
            $activePerf  = if ($activeParts.Count -ge 5) { $activeParts[4] } else { "" }
            $samePerf    = ($activePerf -eq $perf.SignatureToken)
            $needUpgrade = ($Clipboard -and $activeClip -ne "--clipboard=yes") -or ($Audio -and $activeSpk -ne "--speaker=on")
            $canReuse    = ($activeSig -eq $desiredSig) -or ($sameTarget -and $samePerf -and (-not $AllowFlagDowngrade) -and (-not $needUpgrade))

            if ($canReuse) {
                $guestClients = Get-GuestXpraClientCount -Ip $Ip
                if ($guestClients -ne 0) {
                    Write-Ok "Xpra session is already active (PID $existingPid, profile=$($perf.ProfileName)); window will appear on your desktop automatically."
                    return 0
                }
                Write-WarnMsg "Local Xpra client (PID $existingPid) is detached on guest :$displayNum (clients=0); re-attaching viewer..."
            } else {
                Write-Info "Requested Xpra profile/flags (profile=$($perf.ProfileName), $clipFlag, $speakerFlag) differ from active viewer (PID $existingPid); re-attaching viewer..."
            }
            Stop-XpraProcessTree -ProcessId $existingPid
            Stop-AllSessionXpraClients -DisplayNum $displayNum
            Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 300
        }
    } else {
        Stop-AllSessionXpraClients -DisplayNum $displayNum
    }

    $xpraExe = Find-XpraClient -Config $Config
    if ([string]::IsNullOrWhiteSpace($xpraExe)) {
        throw "Windows Xpra client not found. Install Xpra (https://xpra.org/trac/wiki/Download) or set XPRA_CLIENT_PATH in devvm.env."
    }

    # P1-2 / ST-4: Force native Windows OpenSSH using generated SSH config (zero nested quotes)
    $sshCfgSafe = Ensure-DevSshConfig -Paths $Paths
    $sshCmd     = "ssh -F $sshCfgSafe"

    $activeTransport = "ssh"
    $tunnelInfo = $null
    if ($perf.TransportMode -eq "tunnel") {
        $tunnelInfo = Start-XpraSshTunnel -Ip $Ip -DisplayNum $displayNum -SshConfigPath $sshCfgSafe
        if ($null -ne $tunnelInfo) {
            $activeTransport = "tunnel"
        } else {
            Write-WarnMsg "Direct SSH StreamLocal tunnel unavailable (run '.\run-env.ps1 sync-guest' to enable); falling back to classic ssh:// transport."
        }
    }

    $buildXpraArgs = {
        param([string]$GlMode)
        if ($activeTransport -eq "tunnel" -and $null -ne $tunnelInfo) {
            $argsList = @(
                "attach",
                ("tcp://127.0.0.1:{0}" -f $tunnelInfo.Port)
            )
        } else {
            $argsList = @(
                "attach",
                "ssh://dev@${Ip}/${displayNum}",
                "--ssh=$sshCmd"
            )
        }
        $argsList += @(
            "--title=@title@ $titleSuffix",
            "--encoding=$encoding",
            "--opengl=$GlMode",
            "--desktop-scaling=$($perf.DesktopScaling)",
            "--compress=$($perf.Compress)",
            "--min-speed=$($perf.MinSpeed)",
            "--quality=$($perf.Quality)",
            "--min-quality=$($perf.MinQuality)",
            "--auto-refresh-delay=$($perf.AutoRefreshDelay)",
            "--bandwidth-limit=0",
            $clipFlag
        )
        if ($clipFlag -eq "--clipboard=yes") {
            # Pin X11 CLIPBOARD only (never PRIMARY text highlight) to prevent Win32 clipboard deadlocks in Waterfox
            $argsList += @(
                "--clipboard-direction=both",
                "--local-clipboard=CLIPBOARD",
                "--remote-clipboard=CLIPBOARD"
            )
        }
        $argsList += @(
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
        return $argsList
    }

    # Prevent Win32 Xpra do_init() from locking %LOCALAPPDATA%\Xpra\Xpra.log and Fontconfig from writing non-UTF8 Cyrillic errors
    $xpraLogDir   = Join-Path $Paths.DataDir "xpra-logs"
    $xpraCacheDir = Join-Path $Paths.DataDir "xpra-cache"
    Ensure-Directory $xpraLogDir
    Ensure-Directory (Join-Path $xpraCacheDir "fontconfig")
    $xpraLogDirSafe   = Get-ShortOrNormalPath -Path $xpraLogDir
    $xpraCacheDirSafe = Get-ShortOrNormalPath -Path $xpraCacheDir
    $xpraLogName      = "xpra-{0}-{1}.log" -f $VmName, ([DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss-fff"))

    $prevPyEnc      = $env:PYTHONIOENCODING
    $prevRedirOut   = $env:XPRA_REDIRECT_OUTPUT
    $prevXpraLogDir = $env:XPRA_LOG_DIR
    $prevXpraLogFn  = $env:XPRA_LOG_FILENAME
    $prevXdgCache   = $env:XDG_CACHE_HOME
    $env:PYTHONIOENCODING     = "utf-8:replace"
    $env:XPRA_REDIRECT_OUTPUT = "0"
    $env:XPRA_LOG_DIR         = $xpraLogDirSafe
    $env:XPRA_LOG_FILENAME    = $xpraLogName
    $env:XDG_CACHE_HOME       = $xpraCacheDirSafe
    try {
        $xpraArgs = & $buildXpraArgs $openglMode
        if ($ForceForeground) {
            Write-Info "Attaching hardened Xpra transport in foreground (profile=$($perf.ProfileName), scaling=$($perf.DesktopScaling), transport=$activeTransport, $clipFlag, $speakerFlag, opengl=$openglMode, title badge '$titleSuffix')..."
            try {
                $fgArgStr = ConvertTo-Win32ArgString -ArgList $xpraArgs
                $fgProc = Start-Process -FilePath $xpraExe -ArgumentList $fgArgStr -NoNewWindow -Wait -PassThru
                return [int]$fgProc.ExitCode
            } finally {
                if ($activeTransport -eq "tunnel") {
                    Stop-XpraTunnelProcess -DisplayNum $displayNum
                }
            }
        }

        $modesToTry = @($openglMode)
        if ($openglMode -ne "no") {
            $modesToTry += "no"
        }

        Ensure-Directory $Paths.DataDir
        $lastExit = 1
        $lastErrLog = $XpraErrLog

        foreach ($tryGl in $modesToTry) {
            if ($tryGl -ne $openglMode) {
                Write-WarnMsg "Background Xpra client exited early with --opengl=$openglMode; retrying safely with --opengl=no..."
                $env:XPRA_LOG_FILENAME = "xpra-{0}-{1}-nogl.log" -f $VmName, ([DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss-fff"))
            } else {
                Write-Info "Starting background hardened Xpra session (profile=$($perf.ProfileName), scaling=$($perf.DesktopScaling), transport=$activeTransport, $clipFlag, $speakerFlag, opengl=$tryGl, title badge '$titleSuffix')..."
            }

            $argStr = Format-WinArgString -ArgList (& $buildXpraArgs $tryGl)
            $outLog = $XpraOutLog
            $errLog = $XpraErrLog
            try {
                $proc = Start-Process -FilePath $xpraExe `
                    -ArgumentList $argStr `
                    -WindowStyle Hidden `
                    -RedirectStandardOutput $outLog `
                    -RedirectStandardError $errLog `
                    -PassThru
            } catch {
                $stamp  = [DateTime]::UtcNow.ToString("HHmmss")
                $outLog = Join-Path $Paths.DataDir ("xpra-{0}-{1}.out.log" -f $VmName, $stamp)
                $errLog = Join-Path $Paths.DataDir ("xpra-{0}-{1}.err.log" -f $VmName, $stamp)
                $proc = Start-Process -FilePath $xpraExe `
                    -ArgumentList $argStr `
                    -WindowStyle Hidden `
                    -RedirectStandardOutput $outLog `
                    -RedirectStandardError $errLog `
                    -PassThru
            }
            $lastErrLog = $errLog
            Set-Content -LiteralPath $XpraPidFile -Value ([string]$proc.Id) -Encoding ASCII
            Set-Content -LiteralPath $XpraFlagsFile -Value $desiredSig -Encoding ASCII

            # Wait up to 3.5s (Xpra startup/gl init takes ~2-3s) so early crashes are caught immediately
            $exitedEarly = $false
            for ($tick = 0; $tick -lt 14; $tick++) {
                Start-Sleep -Milliseconds 250
                if ($proc.HasExited) {
                    $exitedEarly = $true
                    break
                }
            }

            if (-not $exitedEarly) {
                Write-Ok "Background Xpra client running (PID $($proc.Id), profile=$($perf.ProfileName), transport=$activeTransport, opengl=$tryGl, tray icon active). You can launch more apps from this terminal."
                return 0
            }

            $lastExit = [int]$proc.ExitCode
            Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
        }

        if ($activeTransport -eq "tunnel") {
            Stop-XpraTunnelProcess -DisplayNum $displayNum
        }

        Write-WarnMsg "Background Xpra client exited immediately (exit=$lastExit). Recent stderr ($lastErrLog):"
        if (Test-Path -LiteralPath $lastErrLog) {
            Get-Content -LiteralPath $lastErrLog -Tail 15 -ErrorAction SilentlyContinue | Out-Host
        }
        Write-WarnMsg "Retry with '.\app-ctl.ps1 attach -Foreground' for interactive diagnostics."
        return $lastExit
    } finally {
        $env:PYTHONIOENCODING     = $prevPyEnc
        $env:XPRA_REDIRECT_OUTPUT = $prevRedirOut
        $env:XPRA_LOG_DIR         = $prevXpraLogDir
        $env:XPRA_LOG_FILENAME    = $prevXpraLogFn
        $env:XDG_CACHE_HOME       = $prevXdgCache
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
                Stop-XpraProcessTree -ProcessId $proc.Id
                $stoppedAny = $true
            }
        }
        Remove-Item -LiteralPath $XpraPidFile -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $XpraFlagsFile -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $XpraTunnelPidFile) {
        Stop-XpraTunnelProcess -DisplayNum $displayNum
        $stoppedAny = $true
    }
    if (-not $stoppedAny) {
        try {
            $procs = Get-CimInstance Win32_Process -Filter "Name LIKE 'Xpra%.exe'" -ErrorAction SilentlyContinue
            foreach ($p in @($procs)) {
                if (-not $p.CommandLine) { continue }
                $cl = [string]$p.CommandLine
                if (($cl.Contains("ssh://dev@") -and $cl.Contains("/${displayNum}")) -or ($cl.Contains("tcp://127.0.0.1:") -and $cl.Contains("--title=@title@"))) {
                    Stop-XpraProcessTree -ProcessId ([int]$p.ProcessId)
                    $stoppedAny = $true
                }
            }
        } catch {
            # Ignore WMI errors
        }
        Stop-XpraTunnelProcess -DisplayNum $displayNum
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
    "fix-clipboard" {
        $displayNum = ($Config["XPRA_DISPLAY"] -replace '^:', '')
        Write-Info "Resetting Windows <-> VM clipboard sync on :$displayNum (keeps all VM windows open)..."
        try { Set-Clipboard -Value "" -ErrorAction SilentlyContinue } catch {}
        [void](Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath `
            -RemoteCommand "if grep -qx 'XPRA_CLIPBOARD_FLAG=--clipboard=no' /etc/devinfra/xpra.env 2>/dev/null; then echo 'WARN: Server /etc/devinfra/xpra.env has --clipboard=no. Run: .\app-ctl.ps1 policy clipboard-on'; fi; xpra control :${displayNum} clipboard-direction disabled >/dev/null 2>&1 || true; sleep 0.2; xpra control :${displayNum} clipboard-direction both >/dev/null 2>&1 || true")
        $rc = Connect-XpraTransport -Ip $ip -ForceForeground:$Foreground -ForceReconnect -ForceClipboard
        exit $rc
    }
    "policy" {
        $mode = if ([string]::IsNullOrWhiteSpace($TargetApp)) { "show" } else { $TargetApp.ToLowerInvariant() }
        if ($mode -notin @("show", "clipboard-on", "clipboard-off", "audio-on", "audio-off")) {
            throw "Invalid policy action '$TargetApp'. Allowed: show, clipboard-on, clipboard-off, audio-on, audio-off."
        }
        if ($mode -eq "show") {
            $rc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand "sudo cat /etc/devinfra/xpra.env 2>/dev/null || echo '(not created yet - run sync-guest)'"
            exit $rc
        }
        $pyPolicy = @'
import os, pathlib, subprocess, sys

mode = sys.argv[2]
env_path = pathlib.Path("/etc/devinfra/xpra.env")
clip = "--clipboard=no"
spk  = "--speaker=off"
if env_path.is_file():
    for raw in env_path.read_text(errors="ignore").splitlines():
        s = raw.strip()
        if s in ("XPRA_CLIPBOARD_FLAG=--clipboard=yes", "XPRA_CLIPBOARD_FLAG=--clipboard=no"):
            clip = s.split("=", 1)[1]
        elif s in ("XPRA_SPEAKER_FLAG=--speaker=on", "XPRA_SPEAKER_FLAG=--speaker=off"):
            spk = s.split("=", 1)[1]

if mode == "clipboard-on":
    clip = "--clipboard=yes"
elif mode == "clipboard-off":
    clip = "--clipboard=no"
elif mode == "audio-on":
    spk = "--speaker=on"
    need = any(subprocess.run(["which", b], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0
               for b in ("pulseaudio", "pactl", "gst-inspect-1.0"))
    if need:
        env = dict(os.environ, DEBIAN_FRONTEND="noninteractive")
        subprocess.run(["apt-get", "update", "-y"], env=env, check=False)
        subprocess.run(
            ["apt-get", "install", "-y", "--no-install-recommends",
             "pulseaudio", "pulseaudio-utils", "gstreamer1.0-pulseaudio",
             "gstreamer1.0-plugins-base", "gstreamer1.0-plugins-good", "python3-gst-1.0"],
            env=env, check=True,
        )
        subprocess.run(
            ["apt-get", "install", "-y", "--no-install-recommends", "xpra-audio"],
            env=env, check=False,
        )
elif mode == "audio-off":
    spk = "--speaker=off"

env_path.parent.mkdir(parents=True, exist_ok=True)
content = (
    "# Managed by vmadmin (root:root 0644) - unprivileged dev cannot modify server flags.\n"
    f"XPRA_CLIPBOARD_FLAG={clip}\n"
    f"XPRA_SPEAKER_FLAG={spk}\n"
)
env_path.write_text(content)
os.chown(env_path, 0, 0)
os.chmod(env_path, 0o644)
print(content, end="")
'@
        $pyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pyPolicy.Replace("`r`n", "`n")))
        Write-Info "Updating root-owned /etc/devinfra/xpra.env via vmadmin ($mode)..."
        $rc = Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath `
            -RemoteCommand "sudo python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv[1]))' '$pyB64' '$mode'"
        if ($rc -ne 0) {
            throw "Failed to update /etc/devinfra/xpra.env (exit=$rc)."
        }
        Write-Ok "Policy updated ($mode). Restart VM ('.\run-env.ps1 down' then 'up') or restart xpra@100.service for server flags to take effect."
        exit 0
    }
    "logs" {
        if ([string]::IsNullOrWhiteSpace($TargetApp) -or $TargetApp -notmatch '^[A-Za-z0-9._/@+-]{1,128}$' -or $TargetApp.Contains("..")) {
            throw "Specify valid app name: .\app-ctl.ps1 logs <app> [-Profile <name>]"
        }
        $cmd = "/usr/local/bin/app-ctl logs '$TargetApp' --profile '$Profile'"
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $cmd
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
    { $_ -in @("waterfox", "terminal", "run", "restart") } {
        $isRestart = ($Action -eq "restart")
        $launchApp = if ($Action -in @("run", "restart")) { $TargetApp } else { $Action }
        if ([string]::IsNullOrWhiteSpace($launchApp) -or $launchApp -notmatch '^[A-Za-z0-9._/@+-]{1,128}$' -or $launchApp.Contains("..")) {
            throw "Specify a valid Linux app binary or preset name: .\app-ctl.ps1 $Action <app> (e.g. telegram-desktop, code, xterm)"
        }

        $guestSub = if ($isRestart) { "restart" } else { "launch" }
        $launchCmd = "/usr/local/bin/app-ctl $guestSub '$launchApp' --profile '$Profile'"
        if ($launchApp -eq "waterfox" -and -not [string]::IsNullOrWhiteSpace($Url)) {
            $safeUrl = $Url.Replace("'", "'\''")
            $launchCmd += " --url '$safeUrl'"
        }
        if ($AppArgs.Count -gt 0) {
            $quotedExtra = @($AppArgs | ForEach-Object { "'" + ([string]$_).Replace("'", "'\''") + "'" }) -join " "
            $launchCmd += " -- $quotedExtra"
        }

        $verb = if ($isRestart) { "Restarting" } else { "Launching" }
        Write-Info "$verb '$launchApp' (profile='$Profile') inside VM '$VmName' as unprivileged 'dev'..."
        $rc = Invoke-VmSsh -Ip $ip -User "dev" -KeyPath $Paths.DevKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $launchCmd
        if ($rc -ne 0) {
            throw "Guest app-ctl failed (exit=$rc). Run '.\app-ctl.ps1 logs $launchApp' for full stderr output."
        }

        if ($NoAttach) {
            Write-Ok "App launched in background (-NoAttach)."
            exit 0
        }

        $xpraRc = Connect-XpraTransport -Ip $ip -ForceForeground:$Foreground
        exit $xpraRc
    }
}
