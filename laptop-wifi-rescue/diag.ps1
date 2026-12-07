<#
  Laptop Wi-Fi diagnostics (Windows 10/11, Windows PowerShell 5.1).

  Default:  collects a read-only report, saves it on the laptop, and sends it
            to the PC server if one is configured and reachable.
  -Agent:   after the report, waits for commands typed on the PC server, runs
            them here in PowerShell and sends the output back. Close the
            window (or press Ctrl+C) to stop. Nothing is installed, nothing
            starts again after you close it.
  -Repair:  offers a few safe Wi-Fi tweaks, asking Y/N before each one.

  Run as administrator for the full report (the WLAN report needs it).
#>
param(
    [string]$Server = '',
    [string]$Token = '',
    [switch]$Agent,
    [switch]$Repair,
    [string]$OutDir = ''
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# Filled in automatically when the script is downloaded from the PC server.
$DefaultServer = '__SERVER_URL__'
$DefaultToken = '__TOKEN__'
if (-not $Server -and $DefaultServer -notlike '__*') { $Server = $DefaultServer }
if (-not $Token -and $DefaultToken -notlike '__*') { $Token = $DefaultToken }
$Server = $Server.TrimEnd('/')

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

if (-not $OutDir) {
    $base = $PSScriptRoot
    if (-not $base -or $base -like "$env:TEMP*") { $base = [Environment]::GetFolderPath('Desktop') }
    $OutDir = Join-Path $base "WifiDiag-$env:COMPUTERNAME-$Stamp"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

function Write-Step($msg) { Write-Host $msg -ForegroundColor Cyan }

function Get-WifiAdapter {
    Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.PhysicalMediaType -match '802\.11' -or $_.InterfaceDescription -match 'Wireless|Wi-?Fi|802\.11|Atheros|WLAN'
    } | Select-Object -First 1
}

function Get-VisibleNetworks {
    # Parses 'netsh wlan show networks mode=bssid' (English Windows).
    $nets = @()
    $ssid = ''; $auth = ''; $cur = $null
    foreach ($l in (netsh wlan show networks mode=bssid)) {
        if ($l -match '^SSID \d+ : ?(.*)$') { $ssid = $Matches[1].Trim(); if (-not $ssid) { $ssid = '(hidden)' }; $auth = ''; continue }
        if ($l -match '^\s+Authentication\s+: (.*)$') { $auth = $Matches[1].Trim(); continue }
        if ($l -match '^\s+BSSID \d+\s+: (.*)$') {
            $cur = [pscustomobject]@{ SSID = $ssid; Signal = ''; Auth = $auth; Radio = ''; Band = ''; Channel = ''; BSSID = $Matches[1].Trim() }
            $nets += $cur; continue
        }
        if ($cur) {
            if ($l -match '^\s+Signal\s+: (\d+)%') { $cur.Signal = [int]$Matches[1] }
            elseif ($l -match '^\s+Radio type\s+: (.*)$') { $cur.Radio = $Matches[1].Trim() }
            elseif ($l -match '^\s+Band\s+: (.*)$') { $cur.Band = $Matches[1].Trim() }
            elseif ($l -match '^\s+Channel\s+: (\d+)') { $cur.Channel = [int]$Matches[1] }
        }
    }
    $nets
}

function Get-ConnectedSsid {
    $line = netsh wlan show interfaces | Where-Object { $_ -match '^\s+SSID\s+: ' } | Select-Object -First 1
    if ($line -match ':\s(.*)$') { return $Matches[1].Trim() }
    return ''
}

function Send-File($path, $name) {
    if (-not $Server) { return $false }
    $u = "$Server/upload?token=$([uri]::EscapeDataString($Token))&host=$([uri]::EscapeDataString($env:COMPUTERNAME))&name=$([uri]::EscapeDataString($name))"
    try {
        Invoke-WebRequest -Uri $u -Method Post -InFile $path -ContentType 'application/octet-stream' -UseBasicParsing -TimeoutSec 60 | Out-Null
        return $true
    } catch {
        Write-Host "  Could not send $name to $Server : $($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

# ------------------------------------------------------------------ report
function New-Report {
    $sb = New-Object System.Text.StringBuilder
    $add = {
        param($title, [scriptblock]$block)
        Write-Host "  - $title"
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('=' * 78)
        [void]$sb.AppendLine("== $title")
        [void]$sb.AppendLine('=' * 78)
        try { $out = & $block 2>&1 | Out-String -Width 220 } catch { $out = "ERROR: $($_.Exception.Message)" }
        [void]$sb.AppendLine($out.TrimEnd())
    }

    Write-Step 'Collecting Wi-Fi diagnostics (about a minute)...'
    [void]$sb.AppendLine("Wi-Fi diagnostic report  -  $env:COMPUTERNAME  -  $(Get-Date)")
    [void]$sb.AppendLine("Running as administrator: $IsAdmin")

    $wifi = Get-WifiAdapter
    $nets = @(Get-VisibleNetworks)
    $connected = Get-ConnectedSsid

    # ---- quick summary first, so it is the first thing anyone reads
    $notes = New-Object System.Collections.ArrayList
    if (-not $wifi) { [void]$notes.Add('No Wi-Fi adapter found by Get-NetAdapter (disabled, missing driver, or hardware switch off).') }
    elseif ($wifi.Status -ne 'Up') { [void]$notes.Add("Wi-Fi adapter status is '$($wifi.Status)'.") }
    if ($connected) { [void]$notes.Add("Currently connected to '$connected' - so the adapter and driver DO work.") }
    else { [void]$notes.Add('Not connected to any Wi-Fi network right now.') }
    if ($nets.Count -eq 0) { [void]$notes.Add('No networks visible in the cached scan. Open the Wi-Fi list in the taskbar once to force a scan, then run again.') }
    foreach ($n in ($nets | Sort-Object SSID -Unique)) {
        $best = ($nets | Where-Object { $_.SSID -eq $n.SSID } | Sort-Object Signal -Descending | Select-Object -First 1)
        if ($best.Auth -match 'WPA3') { [void]$notes.Add("'$($best.SSID)' uses $($best.Auth). This old adapter may not support WPA3: set the router to 'WPA2-Personal (AES)' or 'WPA2/WPA3 mixed'.") }
        if ($best.Auth -match 'Open') { [void]$notes.Add("'$($best.SSID)' is an open network (may need a browser sign-in page).") }
        if ($best.Signal -ne '' -and $best.Signal -lt 45 -and $best.SSID -ne $connected) {
            [void]$notes.Add("'$($best.SSID)' is weak ($($best.Signal)%). The laptop can hear it but is probably too far away to answer back - this matches 'Can't connect to this network'.")
        }
    }
    [void]$notes.Add('This adapter (Atheros AR956x) is 2.4 GHz only: 5 GHz networks and 5 GHz phone hotspots are invisible to it.')

    $sb2 = New-Object System.Text.StringBuilder
    [void]$sb2.AppendLine(''); [void]$sb2.AppendLine('=' * 78); [void]$sb2.AppendLine('== QUICK SUMMARY'); [void]$sb2.AppendLine('=' * 78)
    foreach ($n in $notes) { [void]$sb2.AppendLine(" * $n") }
    [void]$sb2.AppendLine('')
    [void]$sb2.AppendLine(' Visible networks (strongest access point per network):')
    $table = $nets | Group-Object SSID | ForEach-Object { $_.Group | Sort-Object Signal -Descending | Select-Object -First 1 } |
        Sort-Object Signal -Descending | Format-Table SSID, Signal, Auth, Radio, Band, Channel -AutoSize | Out-String -Width 200
    [void]$sb2.AppendLine($table.TrimEnd())
    [void]$sb.Append($sb2.ToString())
    Write-Host $sb2.ToString() -ForegroundColor Green

    & $add 'Computer' {
        Get-CimInstance Win32_ComputerSystem | Format-List Manufacturer, Model, SystemType, TotalPhysicalMemory
        Get-CimInstance Win32_BIOS | Format-List SMBIOSBIOSVersion, ReleaseDate
        Get-CimInstance Win32_OperatingSystem | Format-List Caption, Version, BuildNumber, LastBootUpTime
        Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Format-List EstimatedChargeRemaining, BatteryStatus
    }
    & $add 'Current Wi-Fi connection (netsh wlan show interfaces)' { netsh wlan show interfaces }
    & $add 'All visible access points (netsh wlan show networks mode=bssid)' { netsh wlan show networks mode=bssid }
    & $add 'Wi-Fi driver (netsh wlan show drivers)' { netsh wlan show drivers }
    & $add 'Network drivers installed' {
        Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceClass -eq 'NET' } |
            Format-Table DeviceName, DriverVersion, DriverDate, DriverProviderName, InfName -AutoSize
    }
    & $add 'Network adapters' {
        Get-NetAdapter -IncludeHidden | Format-Table Name, InterfaceDescription, Status, MacAddress, LinkSpeed, MediaConnectionState -AutoSize
        Get-PnpDevice -Class Net | Format-Table Status, Problem, FriendlyName -AutoSize
    }
    if ($wifi) {
        & $add "Wi-Fi adapter advanced settings ($($wifi.Name))" {
            Get-NetAdapterAdvancedProperty -Name $wifi.Name | Format-Table DisplayName, DisplayValue -AutoSize
            Get-NetAdapterPowerManagement -Name $wifi.Name | Format-List *
        }
    }
    & $add 'Power plan: Wireless Adapter Settings (0 = Max performance ... 3 = Max power saving)' {
        powercfg /query SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a
    }
    & $add 'Saved Wi-Fi profiles (passwords NOT included)' {
        netsh wlan show profiles
        $names = netsh wlan show profiles | Where-Object { $_ -match 'All User Profile\s+: (.*)$' } | ForEach-Object { ($_ -split ':\s', 2)[1].Trim() }
        foreach ($p in ($names | Select-Object -First 10)) { "----- profile: $p"; netsh wlan show profile name="$p" }
    }
    & $add 'WLAN service settings' { netsh wlan show settings; netsh wlan show autoconfig }
    & $add 'IP configuration' { ipconfig /all; route print -4 }
    & $add 'Connectivity tests' {
        $gw = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1).IPv4DefaultGateway.NextHop
        if ($gw) { "Gateway $gw :"; ping -n 2 $gw } else { 'No default gateway.' }
        ping -n 2 8.8.8.8
        try { Resolve-DnsName www.msftconnecttest.com -ErrorAction Stop | Select-Object -First 2 | Out-String } catch { "DNS failed: $($_.Exception.Message)" }
        if ($Server) {
            try { "PC server $Server : " + (Invoke-WebRequest "$Server/ping" -UseBasicParsing -TimeoutSec 8).Content } catch { "PC server $Server NOT reachable: $($_.Exception.Message)" }
        }
    }
    & $add 'Services' { Get-Service WlanSvc, Dhcp, Dnscache, NlaSvc, netprofm -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType -AutoSize }
    & $add 'WLAN connection failures, last 7 days (newest first)' {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-WLAN-AutoConfig/Operational'; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 2000 -ErrorAction Stop
        $fail = $ev | Where-Object { $_.Level -le 3 -or $_.Id -in 8002, 8003, 11004, 11005, 11006, 12013 } | Select-Object -First 30
        if (-not $fail) { 'No failures logged.' }
        foreach ($e in $fail) { "[$($e.TimeCreated)] Id $($e.Id)"; ($e.Message -split "`r?`n" | Where-Object { $_.Trim() }) -join "`n"; '' }
    }
    & $add 'WLAN events, last 40 (newest first)' {
        Get-WinEvent -LogName 'Microsoft-Windows-WLAN-AutoConfig/Operational' -MaxEvents 40 -ErrorAction Stop |
            ForEach-Object { '{0:yyyy-MM-dd HH:mm:ss}  {1,5}  {2}' -f $_.TimeCreated, $_.Id, (($_.Message -split "`r?`n")[0]) }
    }
    & $add 'System log: network-related warnings/errors, last 3 days' {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-3) } -MaxEvents 500 -ErrorAction Stop |
            Where-Object { $_.ProviderName -match 'athw|Atheros|WLAN|Wlan|NDIS|Netwtw|Tcpip|Dhcp|Kernel-PnP|Netwlan|vwifi' } |
            Select-Object -First 40 | ForEach-Object { "[$($_.TimeCreated)] $($_.ProviderName) $($_.Id): $(($_.Message -split "`r?`n")[0])" }
    }
    & $add 'Recent updates (a driver update can break Wi-Fi overnight)' {
        Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 8 | Format-Table HotFixID, Description, InstalledOn -AutoSize
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; StartTime = (Get-Date).AddDays(-14) } -MaxEvents 40 -ErrorAction SilentlyContinue |
            ForEach-Object { "[$($_.TimeCreated)] $(($_.Message -split "`r?`n")[0])" }
    }

    $report = Join-Path $OutDir 'report.txt'
    [IO.File]::WriteAllText($report, $sb.ToString(), [Text.Encoding]::UTF8)

    $wlanHtml = $null
    if ($IsAdmin) {
        Write-Step 'Generating the Windows WLAN report (netsh wlan show wlanreport)...'
        netsh wlan show wlanreport | Out-Null
        $src = Join-Path $env:ProgramData 'Microsoft\Windows\WlanReport\wlan-report-latest.html'
        if (Test-Path $src) { $wlanHtml = Join-Path $OutDir 'wlan-report.html'; Copy-Item $src $wlanHtml -Force }
    } else {
        Write-Host '  (Not admin: skipped the WLAN report. Run as administrator for the full picture.)' -ForegroundColor Yellow
    }

    Write-Host ''
    Write-Host "Report saved on this laptop: $report" -ForegroundColor Green
    if ($Server) {
        Write-Step "Sending report to the PC ($Server)..."
        $ok = Send-File $report 'report.txt'
        if ($wlanHtml) { [void](Send-File $wlanHtml 'wlan-report.html') }
        if ($ok) { Write-Host 'Report delivered to the PC.' -ForegroundColor Green }
        else { Write-Host 'The PC is not reachable from this network. Copy the folder above to a USB stick, or paste report.txt into the Claude chat.' -ForegroundColor Yellow }
    } else {
        Write-Host 'No PC server configured: open report.txt and paste it into the Claude chat (or copy the folder to a USB stick).' -ForegroundColor Yellow
    }
}

# ------------------------------------------------------------------ repair (asks first)
function Invoke-Repair {
    if (-not $IsAdmin) { Write-Host 'Repair needs administrator rights.' -ForegroundColor Red; return }
    $wifi = Get-WifiAdapter
    function Ask($q) { (Read-Host "$q [y/N]") -match '^(y|yes)$' }
    if (Ask 'Set the Wi-Fi adapter power plan to Maximum Performance (helps weak signals)?') {
        powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0
        powercfg /setdcvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0
        powercfg /setactive SCHEME_CURRENT
        Write-Host '  Done.'
    }
    if ($wifi -and (Ask "Stop Windows turning off '$($wifi.Name)' to save power?")) {
        try { Set-NetAdapterPowerManagement -Name $wifi.Name -AllowComputerToTurnOffDevice Disabled -ErrorAction Stop; Write-Host '  Done.' }
        catch { Write-Host "  Not supported by this driver: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    $ssid = Read-Host 'Name of a saved Wi-Fi network to forget (Enter to skip)'
    if ($ssid) { netsh wlan delete profile name="$ssid" }
    if (Ask 'Flush the DNS cache?') { ipconfig /flushdns }
}

# ------------------------------------------------------------------ agent
function Invoke-Agent {
    if (-not $Server) { Write-Host 'Agent mode needs the PC server address (-Server http://PC-IP:8000).' -ForegroundColor Red; return }
    $q = "token=$([uri]::EscapeDataString($Token))&host=$([uri]::EscapeDataString($env:COMPUTERNAME))"
    Write-Host ''
    Write-Host "AGENT MODE: running commands sent from the PC at $Server" -ForegroundColor Magenta
    Write-Host 'Every command is shown here before it runs. Close this window or press Ctrl+C to stop.' -ForegroundColor Magenta
    $warned = $false
    while ($true) {
        try {
            $task = Invoke-RestMethod -Uri "$Server/task?$q" -UseBasicParsing -TimeoutSec 20
            $warned = $false
        } catch {
            if (-not $warned) { Write-Host "PC not reachable ($($_.Exception.Message)); retrying every 5s..." -ForegroundColor Yellow; $warned = $true }
            Start-Sleep -Seconds 5; continue
        }
        if (-not $task -or -not $task.command) { Start-Sleep -Seconds 2; continue }
        Write-Host ''
        Write-Host ">>> $($task.command)" -ForegroundColor Yellow
        $job = Start-Job -ScriptBlock { param($c) Invoke-Expression $c 2>&1 | Out-String -Width 220 } -ArgumentList $task.command
        if (Wait-Job $job -Timeout 300) { $out = (Receive-Job $job 2>&1 | Out-String) }
        else { Stop-Job $job; $out = 'TIMEOUT: command still running after 300 seconds; it was stopped.' }
        Remove-Job $job -Force
        if (-not $out.Trim()) { $out = '(no output)' }
        Write-Host $out
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes("PS $env:COMPUTERNAME> $($task.command)`r`n$out")
            Invoke-WebRequest -Uri "$Server/result?$q&id=$([uri]::EscapeDataString($task.id))" -Method Post -Body $bytes `
                -ContentType 'text/plain; charset=utf-8' -UseBasicParsing -TimeoutSec 60 | Out-Null
        } catch { Write-Host "Could not send the output back: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

# ------------------------------------------------------------------ main
New-Report
if ($Repair) { Invoke-Repair }
if ($Agent) { Invoke-Agent }
