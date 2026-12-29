# ==============================================================================
# developer-infra v3.0 - Windows 11 Pro Hyper-V Host Driver (vm/host/lib-hyperv.ps1)
# ==============================================================================
# Pure 7-bit ASCII (ST-7). Enforces [ST] fixes:
#   - P0-2 (D22): Gen2 UEFI + SecureBootTemplate MicrosoftUEFICertificateAuthority
#   - P1-1 (D24): Dynamic Memory (2048/1024/6144 MB, 25% buffer), offline
#                 clean checkpoints by default, chronyc makestep + VPN restart on rollback
#   - P2-1/ST-6:  One-time Admin preflight adds user to Hyper-V Administrators
#                 resolved via locale-independent SID S-1-5-32-578
# ==============================================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Invoke-HyperVPreflight {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths
    )
    Write-Info "=== developer-infra v3.0 Host Preflight (Windows 11 Pro / Hyper-V) ==="
    $failures = 0

    # 1. Hypervisor presence
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.HypervisorPresent) {
        Write-Ok "Hardware virtualization / HypervisorPresent = True"
    } else {
        Write-WarnMsg "HypervisorPresent = False. Enable VT-x/AMD-V in BIOS and Hyper-V Windows feature."
        $failures++
    }

    # 2. Hyper-V PowerShell module & vmms service
    if (Get-Command New-VM -ErrorAction SilentlyContinue) {
        Write-Ok "Hyper-V PowerShell module available"
    } else {
        Write-WarnMsg "Hyper-V PowerShell module missing. Run as Admin: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All"
        $failures++
    }

    $vmms = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if ($vmms -and $vmms.Status -eq "Running") {
        Write-Ok "Hyper-V Virtual Machine Management service (vmms) is Running"
    } else {
        Write-WarnMsg "Hyper-V service 'vmms' is not running."
        $failures++
    }

    # 3. Default Switch
    $swName = $Config["VM_SWITCH_NAME"]
    $sw = Get-VMSwitch -Name $swName -ErrorAction SilentlyContinue
    if ($sw) {
        Write-Ok "Hyper-V vSwitch found: '$swName'"
    } else {
        Write-WarnMsg "Hyper-V vSwitch '$swName' not found."
        $failures++
    }

    # 4. Non-Admin daily UX: Hyper-V Administrators (SID S-1-5-32-578)
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $hvSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-578")
    $hvGroupName = $hvSid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]

    $isMember = $false
    try {
        $members = Get-LocalGroupMember -Name $hvGroupName -ErrorAction Stop
        foreach ($m in $members) {
            if ($m.Name -ieq $currentUser) { $isMember = $true; break }
        }
    } catch {
        $isMember = Test-InHyperVAdminsGroup
    }

    if ($isMember) {
        Write-Ok "User '$currentUser' is in local group '$hvGroupName' (S-1-5-32-578) - non-Admin daily CLI enabled"
    } elseif (Test-IsWindowsAdmin) {
        Write-Info "Adding '$currentUser' to local group '$hvGroupName' (S-1-5-32-578)..."
        try {
            Add-LocalGroupMember -Name $hvGroupName -Member $currentUser -ErrorAction Stop
        } catch {
            & net.exe localgroup $hvGroupName $currentUser /add | Out-Null
            if ($LASTEXITCODE -ne 0) { throw }
        }
        Write-Ok "Added '$currentUser' to '$hvGroupName'. Sign out and back in ONCE for non-Admin PowerShell to pick up the new group token."
    } else {
        Write-WarnMsg "User '$currentUser' is NOT in '$hvGroupName' (S-1-5-32-578). Re-run '.\run-env.ps1 -Preflight' ONCE in an Administrator PowerShell."
        $failures++
    }

    # 5. OpenSSH Client
    if ((Get-Command ssh.exe -ErrorAction SilentlyContinue) -and (Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue)) {
        Write-Ok "Windows native OpenSSH Client (ssh.exe / ssh-keygen.exe) available"
    } else {
        Write-WarnMsg "OpenSSH Client missing. Install Windows Optional Feature 'OpenSSH Client'."
        $failures++
    }

    # 6. qemu-img (Windows or non-docker WSL2 distro)
    $qemuWin = Get-Command qemu-img.exe -ErrorAction SilentlyContinue
    $wslDistro = Get-WslLinuxDistro
    $qemuWsl = $false
    if (-not $qemuWin -and -not [string]::IsNullOrWhiteSpace($wslDistro)) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & wsl.exe -d $wslDistro -- which qemu-img 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { $qemuWsl = $true }
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
    if ($qemuWin) {
        Write-Ok "qemu-img.exe available: $($qemuWin.Source)"
    } elseif ($qemuWsl) {
        Write-Ok "qemu-img available via WSL2 distro '$wslDistro'"
    } else {
        $hintDistro = if (-not [string]::IsNullOrWhiteSpace($wslDistro)) { $wslDistro } else { "Ubuntu" }
        Write-WarnMsg "qemu-img not found (needed once for qcow2 -> vhdx). Install in WSL2: wsl -d $hintDistro -- sudo apt-get update; wsl -d $hintDistro -- sudo apt-get install -y qemu-utils"
        $failures++
    }

    # 7. Xpra 6.x Client (required for Stage 2 GUI windows)
    $xpraPath = Find-XpraClient -Config $Config
    if (-not [string]::IsNullOrWhiteSpace($xpraPath)) {
        Write-Ok "Windows Xpra client found: $xpraPath"
    } else {
        Write-WarnMsg "Windows Xpra 6.x client not found (needed for Stage 2 '.\app-ctl.ps1 waterfox'). Download Xpra 6.x from https://xpra.org/trac/wiki/Download"
    }

    if ($failures -gt 0) {
        throw "Preflight completed with $failures blocking issue(s). Resolve items above and re-run."
    }
    Write-Ok "Preflight PASSED. Ready for '.\run-env.ps1 init'."
}

function Assert-HyperVAccess {
    if (-not (Test-InHyperVAdminsGroup)) {
        throw "Current user is not in 'Hyper-V Administrators' (S-1-5-32-578). Run '.\run-env.ps1 -Preflight' once as Administrator, then sign out and back in."
    }
}

function New-DevHyperVGuest {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths
    )
    Assert-HyperVAccess

    $vmName      = $Config["VM_NAME"]
    $vcpu        = [int]$Config["VM_VCPU"]
    $ramStartup  = [uint64]$Config["VM_RAM_STARTUP_MB"] * 1MB
    $ramMin      = [uint64]$Config["VM_RAM_MIN_MB"] * 1MB
    $ramMax      = [uint64]$Config["VM_RAM_MAX_MB"] * 1MB
    $ramBuffer   = [int]$Config["VM_RAM_BUFFER_PCT"]
    $switchName  = $Config["VM_SWITCH_NAME"]
    $com1Pipe    = $Config["VM_COM1_PIPE"]

    $existing = Get-VM -Name $vmName -ErrorAction SilentlyContinue
    if ($existing) {
        throw "Hyper-V VM '$vmName' already exists. Use '.\run-env.ps1 up' or '.\run-env.ps1 destroy' first."
    }

    Write-Info "Creating Hyper-V Generation 2 VM '$vmName'..."
    New-VM -Name $vmName `
           -Generation 2 `
           -Path $Paths.VmDir `
           -VHDPath $Paths.VhdxPath `
           -SwitchName $switchName `
           -MemoryStartupBytes $ramStartup | Out-Null

    Set-VMProcessor -VMName $vmName -Count $vcpu

    # P1-1: Dynamic Memory anti-OOM profile
    Set-VMMemory -VMName $vmName `
                 -DynamicMemoryEnabled $true `
                 -StartupBytes $ramStartup `
                 -MinimumBytes $ramMin `
                 -MaximumBytes $ramMax `
                 -Buffer $ramBuffer

    # P0-2: Mandatory UEFI Secure Boot template for Ubuntu Linux Gen2 VM
    Set-VMFirmware -VMName $vmName `
                   -EnableSecureBoot On `
                   -SecureBootTemplate MicrosoftUEFICertificateAuthority

    # Attach NoCloud seed.iso via SCSI DVD
    Add-VMDvdDrive -VMName $vmName -Path $Paths.SeedIsoPath | Out-Null

    # Out-of-band serial console over COM1 named pipe
    if (-not [string]::IsNullOrWhiteSpace($com1Pipe)) {
        Set-VMComPort -VMName $vmName -Number 1 -Path $com1Pipe
    }

    # Disable automatic noisy checkpoints; graceful shutdown on host stop
    Set-VM -VMName $vmName `
           -AutomaticCheckpointsEnabled $false `
           -AutomaticStopAction ShutDown `
           -CheckpointType Production

    # Minimize host<->guest Hyper-V Integration surface (explicit SSH file-ctl.ps1 replaces Copy-VMFile)
    Disable-VMIntegrationService -VMName $vmName -Name "Guest Service Interface" -ErrorAction SilentlyContinue
    Write-Ok "Hyper-V Gen2 VM '$vmName' created (SecureBoot=MicrosoftUEFICertificateAuthority, DynamicRAM=$($Config['VM_RAM_MIN_MB'])-$($Config['VM_RAM_MAX_MB'])MB)."
}

function Eject-SeedIso {
    param([Parameter(Mandatory)][string]$VmName)
    $dvds = @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)
    foreach ($dvd in $dvds) {
        if ($dvd.Path -like "*seed.iso") {
            Set-VMDvdDrive -VMName $VmName -ControllerNumber $dvd.ControllerNumber -ControllerLocation $dvd.ControllerLocation -Path $null
            Write-Info "Ejected seed.iso from VM '$VmName' DVD drive."
        }
    }
}

function Start-DevVm {
    param([Parameter(Mandatory)][string]$VmName)
    Assert-HyperVAccess
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    if ($vm.State -ne "Running") {
        Write-Info "Starting VM '$VmName'..."
        Start-VM -Name $VmName
    }
}

function Stop-DevVm {
    param(
        [Parameter(Mandatory)][string]$VmName,
        [int]$TimeoutSec = 60
    )
    Assert-HyperVAccess
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    if ($vm.State -eq "Off") { return }

    Write-Info "Shutting down VM '$VmName' gracefully..."
    Stop-VM -Name $VmName -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $state = (Get-VM -Name $VmName).State
        if ($state -eq "Off") {
            Write-Ok "VM '$VmName' is Off."
            return
        }
        Start-Sleep -Seconds 2
    }
    Write-WarnMsg "Graceful shutdown timed out; forcing power off..."
    Stop-VM -Name $VmName -TurnOff -Force
}

function New-DevVmSnapshot {
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$SnapshotName,
        [switch]$Live
    )
    Assert-HyperVAccess
    $vm = Get-VM -Name $VmName -ErrorAction Stop
    $wasRunning = ($vm.State -eq "Running")

    # P1-1: Default to clean offline/quiesced checkpoint
    if (-not $Live -and $wasRunning) {
        Write-Info "Stopping VM '$VmName' for clean offline checkpoint '$SnapshotName'..."
        Stop-DevVm -VmName $VmName
    }

    Write-Info "Creating Hyper-V checkpoint '$SnapshotName'..."
    Checkpoint-VM -Name $VmName -SnapshotName $SnapshotName
    Write-Ok "Checkpoint '$SnapshotName' created."

    if (-not $Live -and $wasRunning) {
        Start-DevVm -VmName $VmName
    }
}

function Restore-DevVmSnapshot {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths,
        [Parameter(Mandatory)][string]$SnapshotName
    )
    Assert-HyperVAccess
    $vmName = $Config["VM_NAME"]
    $snap = Get-VMSnapshot -VMName $vmName -Name $SnapshotName -ErrorAction SilentlyContinue | Select-Object -Last 1
    if (-not $snap) {
        throw "Checkpoint '$SnapshotName' not found for VM '$vmName'."
    }

    $vm = Get-VM -Name $vmName
    if ($vm.State -ne "Off") {
        Stop-DevVm -VmName $vmName
    }

    Write-Info "Restoring checkpoint '$SnapshotName' on VM '$vmName'..."
    Restore-VMSnapshot -VMSnapshot $snap -Confirm:$false
    Start-DevVm -VmName $vmName

    $ip = Get-DevVmIp -VmName $vmName -TimeoutSec 120
    Wait-VmSshReady -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -TimeoutSec 120

    # P1-1: Resync guest clock and restart ubuntu-vpn cleanly after snapshot rollback
    Write-Info "Resyncing guest clock (chronyc makestep), LAN guard, and ubuntu-vpn..."
    $postCmd = "sudo chronyc -a makestep || true; sudo /usr/local/sbin/devinfra-lan-guard.sh apply || true; if systemctl list-unit-files devinfra-vpn.target >/dev/null 2>&1; then sudo systemctl restart devinfra-vpn.target || true; fi"
    [void](Invoke-VmSsh -Ip $ip -User "vmadmin" -KeyPath $Paths.AdminKeyPath -KnownHostsPath $Paths.KnownHostsPath -RemoteCommand $postCmd)
    Write-Ok "Rollback to '$SnapshotName' complete (VM IP: $ip)."
}

function Connect-DevVmCom1 {
    param([Parameter(Mandatory)][string]$PipePath)

    $pipeName = $PipePath -replace '^\\\\\.\\pipe\\', ''
    Write-Info "Connecting to COM1 serial pipe '\\.\pipe\$pipeName' (press Ctrl+] to detach)..."

    $client = New-Object System.IO.Pipes.NamedPipeClientStream(".", $pipeName, [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::Asynchronous)
    try {
        $client.Connect(5000)
    } catch {
        throw "Could not connect to COM1 pipe '\\.\pipe\$pipeName'. Ensure the VM is Running."
    }

    try {
        $readBuf = New-Object byte[] 1024
        $readTask = $client.ReadAsync($readBuf, 0, $readBuf.Length)
        while ($client.IsConnected) {
            if ($readTask.IsCompleted) {
                $n = $readTask.GetAwaiter().GetResult()
                if ($n -le 0) { break }
                $chunk = [System.Text.Encoding]::UTF8.GetString($readBuf, 0, $n)
                [Console]::Write($chunk)
                $readTask = $client.ReadAsync($readBuf, 0, $readBuf.Length)
            }
            if ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                # Ctrl+] (0x1D) detaches serial console
                if ($key.KeyChar -eq [char]0x1D) {
                    Write-Host "`n[devinfra] Detached from COM1." -ForegroundColor Yellow
                    break
                }
                $outByte = [System.Text.Encoding]::UTF8.GetBytes([string]$key.KeyChar)
                if ($outByte.Length -gt 0) {
                    $client.Write($outByte, 0, $outByte.Length)
                    $client.Flush()
                }
            }
            Start-Sleep -Milliseconds 15
        }
    } finally {
        $client.Dispose()
    }
}

function Remove-DevVm {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Paths
    )
    Assert-HyperVAccess
    $vmName = $Config["VM_NAME"]
    $vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue
    if ($vm) {
        if ($vm.State -ne "Off") {
            Stop-VM -Name $vmName -TurnOff -Force -ErrorAction SilentlyContinue
        }
        Remove-VM -Name $vmName -Force
        Write-Info "Removed Hyper-V VM '$vmName'."
    }
    if (Test-Path -LiteralPath $Paths.VmDir) {
        Remove-Item -LiteralPath $Paths.VmDir -Recurse -Force
        Write-Info "Removed VM disk directory: $($Paths.VmDir)"
    }
    Write-Ok "VM '$vmName' destroyed (cached cloud image and SSH keys preserved under $($Paths.DataDir))."
}
