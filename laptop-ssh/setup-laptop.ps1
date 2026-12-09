<#
  ONE-TIME SETUP - run on the LAPTOP, as administrator.
  Makes the laptop manageable over SSH from your PC:

    1. Installs and starts the Windows OpenSSH Server (starts with Windows).
    2. Makes PowerShell the SSH shell.
    3. Opens port 22 ONLY to the local network (Private networks; it offers to
       mark the current network Private) - never on Public networks.
    4. Keeps the laptop awake while it is plugged in (so SSH stays reachable).
    5. Installs helper commands for SSH sessions: status, wu (Windows Update),
       drivers, winget, Restart-Laptop, Set-SshKeyOnly, laptop-help.
    7. Optional (-Tailscale): Tailscale, only if the PC must reach the laptop
       from a different network. Default is local network only (fastest).

  Options:
    -Tailscale                    also install Tailscale (off by default)
    -PublicKey 'ssh-ed25519 ...'  authorise a PC key now (otherwise setup-pc.ps1
                                  installs it later, using your password once)
    -KeepSleep                    don't change sleep / lid settings
#>
param(
    [switch]$Tailscale,
    [switch]$NoTailscale,
    [string]$PublicKey = '',
    [switch]$KeepSleep
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$RawBase = 'https://raw.githubusercontent.com/meyrabyte/bolt.diy/ccr-8036b152-lnkmhx/laptop-ssh'
$ToolsDir = Join-Path $env:ProgramData 'LaptopSSH'
$SshData = Join-Path $env:ProgramData 'ssh'
$TsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'

function Step($n, $msg) { Write-Host ''; Write-Host "[$n/8] $msg" -ForegroundColor Cyan }
function Ok($msg) { Write-Host "      OK  $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "      !!  $msg" -ForegroundColor Yellow }

function Get-WingetPath {
    $c = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    try {
        $p = Resolve-Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction Stop |
            Sort-Object { [version](($_.Path -split '_')[1]) } | Select-Object -Last 1
        if ($p) { return $p.Path }
    } catch { }
    return $null
}

function Test-Port22 {
    $c = New-Object Net.Sockets.TcpClient
    try { $iar = $c.BeginConnect('127.0.0.1', 22, $null, $null); return ($iar.AsyncWaitHandle.WaitOne(3000) -and $c.Connected) }
    catch { return $false } finally { $c.Close() }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'Please run this as administrator: right-click Start > Terminal (Admin), or double-click setup-laptop.cmd.' -ForegroundColor Red
    exit 1
}

Write-Host '=====================================================================' -ForegroundColor Cyan
Write-Host ' Laptop SSH setup' -ForegroundColor Cyan
Write-Host '=====================================================================' -ForegroundColor Cyan

# ---------------------------------------------------------------- 1. OpenSSH Server
Step 1 'OpenSSH Server'
$svc = Get-Service sshd -ErrorAction SilentlyContinue
if ($svc) { Ok 'already installed' }
else {
    Write-Host '      Installing from Windows Update. This can take 5-15 minutes on an old laptop - please wait...'
    try {
        $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
        if ($cap -and $cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
    } catch { Warn "Windows Update install failed: $($_.Exception.Message)" }
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        $wg = Get-WingetPath
        if ($wg) {
            Write-Host '      Trying winget instead (Microsoft.OpenSSH.Preview)...'
            & $wg install --id Microsoft.OpenSSH.Preview -e --silent --accept-package-agreements --accept-source-agreements
            $svc = Get-Service sshd -ErrorAction SilentlyContinue
        }
    }
    if (-not $svc) {
        Write-Host 'Could not install OpenSSH Server. Install it by hand: Settings > System > Optional features >' -ForegroundColor Red
        Write-Host 'View features > "OpenSSH Server" > Install, then run this script again.' -ForegroundColor Red
        exit 1
    }
    Ok 'installed'
}

# ---------------------------------------------------------------- 2. service + shell
Step 2 'Start SSH automatically with Windows, use PowerShell as the shell'
Set-Service sshd -StartupType Automatic
Start-Service sshd
Start-Sleep -Seconds 2   # first start creates the host keys and sshd_config
if (-not (Test-Path 'HKLM:\SOFTWARE\OpenSSH')) { New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' | Out-Null }
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null
Ok 'sshd is running and set to Automatic; shell = Windows PowerShell'

# ---------------------------------------------------------------- 3. key file
Step 3 'Prepare the key file for administrator logins'
$akf = Join-Path $SshData 'administrators_authorized_keys'
if (-not (Test-Path $akf)) { New-Item -ItemType File -Path $akf -Force | Out-Null }
if ($PublicKey.Trim()) {
    $k = $PublicKey.Trim()
    if (-not (Select-String -Path $akf -SimpleMatch $k -Quiet)) { Add-Content -Path $akf -Value $k -Encoding Ascii }
    Ok 'public key from -PublicKey added'
}
icacls.exe $akf /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
$cfg = Join-Path $SshData 'sshd_config'
if ((Test-Path $cfg) -and -not (Select-String -Path $cfg -SimpleMatch 'administrators_authorized_keys' -Quiet)) {
    Add-Content -Path $cfg -Encoding Ascii -Value "`r`nMatch Group administrators`r`n       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys"
    Restart-Service sshd -Force
}
Ok "$akf (Administrators + SYSTEM only)"

# ---------------------------------------------------------------- 4. firewall
Step 4 'Firewall: SSH over the local network (Private networks) and Tailscale only'
Get-NetFirewallRule -Direction Inbound -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notlike 'LaptopSSH*' -and ($_.Name -like 'OpenSSH*' -or $_.DisplayName -like '*OpenSSH*' -or $_.DisplayName -like '*sshd*') } |
    Disable-NetFirewallRule
foreach ($n in 'LaptopSSH-LAN', 'LaptopSSH-Tailscale') { Remove-NetFirewallRule -Name $n -ErrorAction SilentlyContinue }
New-NetFirewallRule -Name 'LaptopSSH-LAN' -DisplayName 'SSH - home network (Private profile, local subnet)' -Direction Inbound `
    -Protocol TCP -LocalPort 22 -Action Allow -Profile Private -RemoteAddress LocalSubnet | Out-Null
New-NetFirewallRule -Name 'LaptopSSH-Tailscale' -DisplayName 'SSH - Tailscale' -Direction Inbound `
    -Protocol TCP -LocalPort 22 -Action Allow -Profile Any -RemoteAddress '100.64.0.0/10' | Out-Null
Ok 'port 22 is open to the local subnet on Private networks (and Tailscale); closed on Public networks'
foreach ($p in @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })) {
    Write-Host "      '$($p.Name)' ($($p.InterfaceAlias)) is marked PUBLIC, so the PC cannot SSH in over it." -ForegroundColor Yellow
    Write-Host '      Mark it Private only if you trust the other devices on that network.'
    if ((Read-Host "      Mark '$($p.Name)' as Private so the PC can connect over this local network? [Y/n]") -notmatch '^(n|no)$') {
        try { Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private -ErrorAction Stop; Ok "'$($p.Name)' is now Private" }
        catch { Warn "could not change it: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------- 5. power
Step 5 'Stay reachable: Wi-Fi reconnects after a restart, awake while plugged in'
$wlanLine = netsh wlan show interfaces | Where-Object { $_ -match '^\s+Profile\s+:\s' } | Select-Object -First 1
if ($wlanLine -and $wlanLine -match ':\s(.*)$') {
    $wlanName = $Matches[1].Trim()
    netsh wlan set profileparameter name="$wlanName" connectionmode=auto | Out-Null
    Ok "Wi-Fi '$wlanName' connects automatically, also after a restart (before anyone signs in)"
} else { Warn 'not on Wi-Fi right now - connect to the network and tick "Connect automatically"' }
if ($KeepSleep) { Ok 'skipped (-KeepSleep)' }
else {
    powercfg /change standby-timeout-ac 0 | Out-Null
    powercfg /change hibernate-timeout-ac 0 | Out-Null
    powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0 | Out-Null
    powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0 | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
    Ok 'on charger: never sleeps, closing the lid does nothing, Wi-Fi at full power (battery settings unchanged)'
}

# ---------------------------------------------------------------- 6. helper commands
Step 6 'Install helper commands for SSH sessions'
New-Item -ItemType Directory -Force -Path $ToolsDir, (Join-Path $ToolsDir 'logs') | Out-Null
foreach ($f in 'LaptopTools.ps1', 'wu-worker.ps1') {
    $dest = Join-Path $ToolsDir $f
    $local = if ($PSScriptRoot) { Join-Path $PSScriptRoot $f } else { '' }
    if ($local -and (Test-Path $local)) { Copy-Item $local $dest -Force }
    else { Invoke-WebRequest "$RawBase/$f" -UseBasicParsing -OutFile $dest }
    Unblock-File $dest -ErrorAction SilentlyContinue
}
try { Set-ExecutionPolicy RemoteSigned -Scope LocalMachine -Force -ErrorAction Stop }
catch { if ($_.FullyQualifiedErrorId -notlike '*ExecutionPolicyOverride*') { Warn "execution policy: $($_.Exception.Message)" } }
$profilePath = Join-Path $PSHOME 'Profile.ps1'
$loader = "if (Test-Path '$ToolsDir\LaptopTools.ps1') { . '$ToolsDir\LaptopTools.ps1' }"
if (-not (Test-Path $profilePath) -or -not (Select-String -Path $profilePath -SimpleMatch 'LaptopTools.ps1' -Quiet)) {
    Add-Content -Path $profilePath -Value $loader -Encoding UTF8
}
Ok "installed in $ToolsDir (type 'laptop-help' in an SSH session)"

# ---------------------------------------------------------------- 7. Tailscale
$ErrorActionPreference = 'Continue'   # from here on, native tools may write to stderr harmlessly
Step 7 'Tailscale (optional - only for reaching the laptop from another network)'
$wantTs = [bool]$Tailscale -or (Test-Path $TsExe)
if (-not $wantTs) { Ok 'skipped: local network only (fastest). Run again with -Tailscale if you ever need remote access.' }
$tsIp = ''
if ($wantTs) {
    if (-not (Test-Path $TsExe)) {
        $wg = Get-WingetPath
        if ($wg) { & $wg install --id Tailscale.Tailscale -e --silent --accept-package-agreements --accept-source-agreements }
        if (-not (Test-Path $TsExe)) {
            try {
                $msi = Join-Path $env:TEMP 'tailscale-setup.msi'
                Invoke-WebRequest 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi' -UseBasicParsing -OutFile $msi
                Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /quiet /norestart" -Wait
            } catch { Warn "download failed: $($_.Exception.Message)" }
        }
    }
    if (Test-Path $TsExe) {
        Write-Host '      Sign in to Tailscale in the browser window that opens (or open the link printed below).'
        Write-Host '      Remember which account you use - sign in with the SAME account on the PC.' -ForegroundColor Yellow
        for ($i = 0; $i -lt 3 -and -not $tsIp; $i++) {
            & $TsExe up --unattended
            Start-Sleep -Seconds 3
            $tsIp = (& $TsExe ip -4 2>$null | Select-Object -First 1)
        }
        if ($tsIp) { Ok "Tailscale address: $tsIp" } else { Warn 'Tailscale is installed but not signed in. Open Tailscale from the Start menu and sign in.' }
    } else {
        Warn 'Tailscale could not be installed automatically. Install it from https://tailscale.com/download/windows'
    }
}

# ---------------------------------------------------------------- 8. check + summary
Step 8 'Check'
if (Test-Port22) { Ok 'SSH server answers on port 22' } else { Warn 'SSH server is not answering on port 22 - try restarting the laptop' }

$acct = $null
try { $acct = Get-LocalUser -Name $env:USERNAME -ErrorAction Stop } catch { }
$ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -notlike '100.*' } |
    ForEach-Object { "$($_.IPAddress) ($($_.InterfaceAlias))" })
$privateIdx = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Private' } | ForEach-Object { $_.InterfaceIndex })
$lanIp = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $privateIdx -contains $_.InterfaceIndex -and $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -notlike '100.*' } |
    Select-Object -First 1 -ExpandProperty IPAddress
$target = if ($lanIp) { $lanIp } elseif ($tsIp) { $tsIp } else { (($ips | Select-Object -First 1) -split ' ')[0] }

$info = @"
=====================================================================
 LAPTOP SSH - READY
=====================================================================
 Computer name : $env:COMPUTERNAME
 SSH user name : $env:USERNAME
 Local IP      : $(if ($lanIp) { $lanIp } else { '(no Private network connected - see step 4)' })
 All IPs       : $($ips -join ', ')
 Tailscale IP  : $(if ($tsIp) { $tsIp } else { '(not used)' })
 Tip: reserve this local IP for the laptop in your router (DHCP reservation) so it never changes.

 Password for the first login: this account's Windows PASSWORD, not the PIN.
$(if ($acct -and $acct.PrincipalSource -eq 'MicrosoftAccount') { " This is a Microsoft account: use the Microsoft account password.`r`n If the login is refused, try the user name as your Microsoft e-mail address." })

 NEXT, ON THE PC (PowerShell):
   powershell -NoProfile -ExecutionPolicy Bypass -Command "iwr $RawBase/setup-pc.ps1 -UseBasicParsing -OutFile `$env:TEMP\setup-pc.ps1; & `$env:TEMP\setup-pc.ps1 -Laptop $target -User $env:USERNAME"

 Keep the laptop plugged in and switched on. You don't need to stay signed in.
=====================================================================
"@
Write-Host $info -ForegroundColor Green
$infoFile = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Laptop-SSH-info.txt'
Set-Content -Path $infoFile -Value $info -Encoding UTF8
Write-Host "Saved to $infoFile (take a photo of it, or send it to your PC)."
