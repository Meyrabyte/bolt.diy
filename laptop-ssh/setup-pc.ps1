<#
  Run on your PC (Windows 10/11 PowerShell) after setup-laptop.ps1 has run on the laptop.

    .\setup-pc.ps1 -Laptop <laptop's local IP, e.g. 192.168.1.50> -User <laptop user name>

  1. Creates an SSH key for this PC (if it has none).
  2. Installs the key on the laptop - asks for the laptop's Windows password ONCE.
  3. Adds a shortcut so that  ssh laptop  just works (also scp, VS Code Remote-SSH).
  4. Offers to switch the laptop to key-only logins (recommended).
#>
param(
    [Parameter(Mandatory = $true)][string]$Laptop,
    [Parameter(Mandatory = $true)][string]$User,
    [string]$Alias = 'laptop'
)
$ErrorActionPreference = 'Continue'   # Stop + native stderr breaks ssh in PowerShell 5.1

function Ok($m) { Write-Host "  OK  $m" -ForegroundColor Green }
function Fail($m) { Write-Host "  !!  $m" -ForegroundColor Red; exit 1 }

if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
    Fail 'The OpenSSH client is missing. In Terminal (Admin) run:  Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
}

# ---- reachability
if ($Laptop -like '100.*' -and -not (Test-Path (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'))) {
    Write-Host '  That is a Tailscale address, but Tailscale is not installed on this PC.' -ForegroundColor Yellow
    Write-Host '  Install it (winget install Tailscale.Tailscale, or tailscale.com/download), sign in with the SAME account as the laptop, then run this again.' -ForegroundColor Yellow
    exit 1
}
Write-Host "Checking that $Laptop answers on port 22..."
$reach = $false
$tcp = New-Object Net.Sockets.TcpClient
try { $iar = $tcp.BeginConnect($Laptop, 22, $null, $null); $reach = $iar.AsyncWaitHandle.WaitOne(6000) -and $tcp.Connected } catch { } finally { $tcp.Close() }
if (-not $reach) {
    Write-Host '  The laptop does not answer on port 22. Check:' -ForegroundColor Red
    Write-Host '   - the laptop is on and plugged in, and setup-laptop.ps1 finished without errors;'
    Write-Host '   - the PC and laptop are on the SAME network, and the laptop marks it as PRIVATE'
    Write-Host '     (laptop: Settings > Network & internet > Wi-Fi > <network> > Private network);'
    Write-Host '   - the laptop IP has not changed (on the laptop run: ipconfig);'
    Write-Host '   - shared/guest Wi-Fi often blocks devices from reaching each other ("client isolation");'
    Write-Host '   - Tailscale address (100.x.x.x): Tailscale is signed in on BOTH machines with the same account.'
    exit 1
}
Ok 'laptop reachable'

# ---- key
$sshDir = Join-Path $HOME '.ssh'
New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
$key = Join-Path $sshDir 'id_ed25519'
if (-not (Test-Path $key)) {
    Write-Host 'Creating an SSH key for this PC. Press Enter twice for no passphrase (or type one to protect the key).'
    ssh-keygen.exe -t ed25519 -f $key -C "$env:USERNAME@$env:COMPUTERNAME"
    if (-not (Test-Path "$key.pub")) { Fail 'Key creation failed.' }
}
$pub = (Get-Content "$key.pub" -Raw).Trim()
Ok "key: $key.pub"

# ---- install the key on the laptop (password asked once)
$remote = @'
$k = '__KEY__'
$admin = [bool]((whoami /groups) -match 'S-1-5-32-544')
if ($admin) { $f = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys' }
else { New-Item -ItemType Directory -Force -Path (Join-Path $HOME '.ssh') | Out-Null; $f = Join-Path $HOME '.ssh\authorized_keys' }
if (-not (Test-Path $f) -or -not (Select-String -Path $f -SimpleMatch $k -Quiet)) { Add-Content -Path $f -Value $k -Encoding Ascii }
if ($admin) { icacls.exe $f /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null }
'KEY-INSTALLED ' + $f
'@.Replace('__KEY__', $pub.Replace("'", "''"))
$b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remote))
Write-Host ''
Write-Host "Installing the key on the laptop. Enter the laptop's Windows PASSWORD for '$User' when asked (not the PIN)." -ForegroundColor Cyan
Write-Host 'If asked whether to trust the host key, answer yes.' -ForegroundColor DarkGray
$out = & ssh.exe -o StrictHostKeyChecking=accept-new -l $User $Laptop "powershell -NoProfile -NonInteractive -EncodedCommand $b64" | Out-String
if ($out -notmatch 'KEY-INSTALLED') {
    Write-Host $out
    Fail "Could not install the key. If the password was refused and you sign in with a Microsoft account, run again with -User <your Microsoft e-mail>."
}
Ok 'key installed on the laptop'

# ---- ~/.ssh/config shortcut (replaces an older block with the same name)
$cfg = Join-Path $sshDir 'config'
$lines = @()
if (Test-Path $cfg) { $lines = @(Get-Content $cfg) }
$keep = New-Object System.Collections.Generic.List[string]
$skip = $false
foreach ($l in $lines) {
    if ($l -match '^\s*(Host|Match)\s+(.*)$') { $skip = ($Matches[1] -eq 'Host' -and $Matches[2].Trim() -eq $Alias) }
    if (-not $skip) { $keep.Add($l) }
}
$userField = $User
if ($User -match '\s') { $userField = '"' + $User + '"' }
$keep.Add('')
$keep.Add("Host $Alias")
$keep.Add("    HostName $Laptop")
$keep.Add("    User $userField")
$keep.Add('    IdentityFile ~/.ssh/id_ed25519')
$keep.Add('    # Fast on a local network: no compression, AES-GCM first (hardware-accelerated on most CPUs)')
$keep.Add('    Compression no')
$keep.Add('    Ciphers aes128-gcm@openssh.com,chacha20-poly1305@openssh.com,aes128-ctr')
$keep.Add('    ConnectTimeout 5')
$keep.Add('    ServerAliveInterval 30')
$keep.Add('    ServerAliveCountMax 4')
[IO.File]::WriteAllText($cfg, (($keep -join "`n").Trim() + "`n"), (New-Object Text.UTF8Encoding $false))
Ok "shortcut '$Alias' written to $cfg"

# ---- test key login
$test = & ssh.exe -o BatchMode=yes $Alias 'hostname' | Out-String
if ($LASTEXITCODE -ne 0) { Write-Host $test; Fail 'Key login test failed (see above).' }
Ok "key login works: $($test.Trim())"

# ---- key-only
$ans = Read-Host "`nTurn OFF password logins on the laptop, so only this PC's key works? (recommended) [Y/n]"
if ($ans -notmatch '^(n|no)$') {
    & ssh.exe $Alias 'Set-SshKeyOnly' | Out-Host
    Start-Sleep -Seconds 3
    & ssh.exe -o BatchMode=yes $Alias 'hostname' 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Ok 'laptop now accepts keys only' } else { Write-Host '  The laptop is restarting its SSH service; try  ssh laptop  in a minute.' -ForegroundColor Yellow }
}

Write-Host @"

=====================================================================
 READY.  Connect with:   ssh $Alias
 Then type  laptop-help  on the laptop for the commands:
   status | wu | wu -Install | drivers | winget upgrade --all | Restart-Laptop
 Copy files:  scp .\file.zip ${Alias}:C:/Users/Public/
=====================================================================
"@ -ForegroundColor Green
