# Helper commands for managing this laptop over SSH.
# Installed by setup-laptop.ps1 and loaded by the all-users PowerShell profile.
# Type  laptop-help  for the list. Loading this file does no work by itself.

$LaptopSshDir = Join-Path $env:ProgramData 'LaptopSSH'

function laptop-help {
    @'
Laptop commands (run them in an SSH session):

  status                       computer, Wi-Fi, IPs, battery, disk, pending restart
  wu                           list available Windows updates (incl. drivers)
  wu -Install                  install them (runs in the background; safe if SSH drops)
  wu -DriversOnly [-Install]   driver updates only
  wu -Log                      watch the last update run again
  drivers                      devices with problems + network drivers + oldest drivers
  Install-DriverFolder C:\Drivers\x   install every .inf in a folder (copy it with scp first)
  winget upgrade --all         update installed apps (agreements accepted for you)
  winget install <name>        install an app, e.g.  winget install Mozilla.Firefox
  Restart-Laptop               restart now; reconnect after about 2 minutes
  Set-SshKeyOnly [-Undo]       turn password logins off (keys only) / back on

From the PC:  scp file.zip laptop:C:/Users/Public/   copies a file to the laptop
'@
}

function Get-WingetPath {
    $c = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    try {
        $p = Resolve-Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction Stop |
            Sort-Object { [version](($_.Path -split '_')[1]) } | Select-Object -Last 1
        if ($p) { return $p.Path }
    } catch { }
    return $null
}

function winget {
    # Wraps winget.exe: finds it even when the app alias is missing in SSH sessions,
    # and accepts the source/package agreements so it never waits for a keypress.
    $wg = Get-WingetPath
    if (-not $wg) { Write-Warning 'winget not found. At the laptop, update "App Installer" from the Microsoft Store.'; return }
    $extra = @()
    if ($args.Count -gt 0) {
        switch -Regex ([string]$args[0]) {
            '^(install|add|upgrade|update)$' { $extra = @('--accept-source-agreements', '--accept-package-agreements') }
            '^(list|ls|search|find|show|view|uninstall|remove|rm)$' { $extra = @('--accept-source-agreements') }
        }
    }
    & $wg @args @extra
}

function Test-RebootPending {
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

function Get-LaptopStatus {
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
    $wlan = netsh wlan show interfaces
    $ssid = ''; $signal = ''
    foreach ($l in $wlan) {
        if (-not $ssid -and $l -match '^\s+SSID\s+:\s(.*)$') { $ssid = $Matches[1].Trim() }
        if (-not $signal -and $l -match '^\s+Sign\w*\s+:\s(.*)$') { $signal = $Matches[1].Trim() }
    }
    $ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    $tsIp = 'not installed'
    if (Test-Path $ts) { $tsIp = (& $ts ip -4 2>$null | Select-Object -First 1); if (-not $tsIp) { $tsIp = 'not signed in' } }
    $battery = 'n/a'
    if ($bat) { $battery = "$($bat.EstimatedChargeRemaining)%" + $(if ($bat.BatteryStatus -eq 2) { ' (charging/plugged in)' } else { ' (ON BATTERY)' }) }
    $up = (Get-Date) - $os.LastBootUpTime
    [pscustomobject]@{
        Computer       = "$env:COMPUTERNAME - $($cs.Manufacturer) $($cs.Model)"
        Windows        = "$($os.Caption) (build $($os.BuildNumber))"
        Uptime         = '{0}d {1}h {2}m' -f $up.Days, $up.Hours, $up.Minutes
        Battery        = $battery
        WiFi           = $(if ($ssid) { "$ssid ($signal)" } else { 'not connected' })
        IPv4           = (@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '127.*' } | ForEach-Object { "$($_.IPAddress) [$($_.InterfaceAlias)]" }) -join ', ')
        Tailscale      = $tsIp
        DiskFreeGB     = [math]::Round($disk.FreeSpace / 1GB, 1)
        ProblemDevices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded' }).Count
        RestartPending = Test-RebootPending
    } | Format-List
}

function Start-SystemJob([string]$Name, [string]$Script, [string]$Arguments) {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Script`" $Arguments"
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 4)
    # SID instead of 'NT AUTHORITY\SYSTEM': that name is translated on some Windows languages
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $Name -Action $action -Settings $settings -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName $Name
}

function Watch-Log([string]$Path) {
    Write-Host "Following $Path"
    Write-Host '(Ctrl+C stops watching only - the job keeps running. Use  wu -Log  to watch again.)' -ForegroundColor DarkGray
    $shown = 0; $waited = 0
    while ($true) {
        if (Test-Path $Path) {
            $lines = @(Get-Content $Path -ErrorAction SilentlyContinue)
            if ($lines.Count -gt $shown) { $lines[$shown..($lines.Count - 1)] | ForEach-Object { Write-Host $_ }; $shown = $lines.Count }
            if ($lines.Count -gt 0 -and $lines[-1] -match 'DONE\s*$') { break }
        } elseif ($waited -ge 90) {
            Write-Warning 'The job did not start. Check:  Get-ScheduledTask LaptopSSH-* | Get-ScheduledTaskInfo'
            break
        }
        Start-Sleep -Seconds 2; $waited += 2
    }
}

function Update-Windows {
    param([switch]$Install, [switch]$DriversOnly, [switch]$SoftwareOnly, [switch]$Log)
    $logPath = Join-Path $LaptopSshDir 'logs\windows-update.log'
    if (-not $Log) {
        $mode = 'List'
        if ($Install) { $mode = 'Install' }
        $a = "-Mode $mode -LogPath `"$logPath`""
        if ($DriversOnly) { $a += ' -DriversOnly' }
        if ($SoftwareOnly) { $a += ' -SoftwareOnly' }
        Remove-Item $logPath -ErrorAction SilentlyContinue
        Start-SystemJob -Name 'LaptopSSH-WindowsUpdate' -Script (Join-Path $LaptopSshDir 'wu-worker.ps1') -Arguments $a
    }
    Watch-Log $logPath
}

function Get-DriverStatus {
    Write-Host "`nDevices with problems:" -ForegroundColor Cyan
    $bad = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded' })
    if ($bad.Count) { $bad | Format-Table Status, Class, FriendlyName, Problem, InstanceId -AutoSize | Out-String -Width 220 | Write-Host }
    else { Write-Host '  none' }
    Write-Host 'Network drivers:' -ForegroundColor Cyan
    Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceClass -eq 'NET' -and $_.DeviceName } |
        Format-Table DeviceName, DriverVersion, @{ n = 'Date'; e = { $_.DriverDate.ToString('yyyy-MM-dd') } }, DriverProviderName -AutoSize | Out-String -Width 220 | Write-Host
    Write-Host 'Oldest 15 drivers:' -ForegroundColor Cyan
    Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceName -and $_.DriverDate } | Sort-Object DriverDate | Select-Object -First 15 |
        Format-Table DeviceName, DriverVersion, @{ n = 'Date'; e = { $_.DriverDate.ToString('yyyy-MM-dd') } } -AutoSize | Out-String -Width 220 | Write-Host
    Write-Host 'Driver updates from Windows Update:  wu -DriversOnly' -ForegroundColor DarkGray
}

function Install-DriverFolder {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path $Path)) { Write-Warning "$Path not found"; return }
    Write-Warning 'Installing a NETWORK/Wi-Fi driver can drop this SSH connection. If it does, wait 2 minutes and reconnect.'
    pnputil.exe /add-driver (Join-Path $Path '*.inf') /subdirs /install
}

function Restart-Laptop {
    shutdown.exe /r /t 10 /c 'Restart requested over SSH'
    Write-Host 'Restarting in 10 seconds. Reconnect after about 2 minutes (cancel with: shutdown /a).'
}

function Set-SshKeyOnly {
    param([switch]$Undo)
    $cfg = Join-Path $env:ProgramData 'ssh\sshd_config'
    $akf = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    if (-not $Undo -and -not ((Test-Path $akf) -and (Select-String -Path $akf -Pattern '^(ssh-|ecdsa-)' -Quiet))) {
        Write-Warning 'No SSH key is installed yet - refusing, because you would lock yourself out. Run setup-pc.ps1 first.'
        return
    }
    $value = 'no'
    if ($Undo) { $value = 'yes' }
    $lines = @(Get-Content $cfg | Where-Object { $_ -notmatch '^\s*#?\s*PasswordAuthentication\s' })
    $setting = "PasswordAuthentication $value"
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*Match\s') { $idx = $i; break } }
    if ($idx -lt 0) { $new = $lines + $setting }                 # global settings must come before any Match block
    elseif ($idx -eq 0) { $new = @($setting) + $lines }
    else { $new = @($lines[0..($idx - 1)]) + $setting + @($lines[$idx..($lines.Count - 1)]) }
    Copy-Item $cfg "$cfg.bak" -Force
    Set-Content -Path $cfg -Value $new -Encoding Ascii
    $exe = ((Get-CimInstance Win32_Service -Filter "Name='sshd'").PathName).Trim('"')
    & $exe -t 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Copy-Item "$cfg.bak" $cfg -Force
        Write-Warning 'The new sshd_config failed its check - restored the previous one. Nothing changed.'
        return
    }
    Write-Host "Password logins: $(if ($Undo) { 'ON' } else { 'OFF (keys only)' }). Restarting the SSH service - this session may close; reconnect."
    Restart-Service sshd -Force
}

Set-Alias -Name status -Value Get-LaptopStatus
Set-Alias -Name wu -Value Update-Windows
Set-Alias -Name drivers -Value Get-DriverStatus
