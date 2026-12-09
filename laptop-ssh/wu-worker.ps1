# Started by the 'wu' command as a SYSTEM scheduled task. (Windows Update refuses to
# install from a remote session, so the work runs here and is logged to a file the
# SSH session follows.) Lists or installs Windows updates, including drivers.
param(
    [ValidateSet('List', 'Install')][string]$Mode = 'List',
    [string]$LogPath = (Join-Path $env:ProgramData 'LaptopSSH\logs\windows-update.log'),
    [switch]$DriversOnly,
    [switch]$SoftwareOnly
)

function L([string]$m) {
    $line = ('{0:HH:mm:ss}  {1}' -f (Get-Date), $m) + "`r`n"
    for ($i = 0; $i -lt 10; $i++) {
        try { [IO.File]::AppendAllText($LogPath, $line); return } catch { Start-Sleep -Milliseconds 200 }
    }
}
$codes = @{ 0 = 'not started'; 1 = 'in progress'; 2 = 'succeeded'; 3 = 'succeeded with errors'; 4 = 'FAILED'; 5 = 'aborted' }

try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'LaptopSSH'
    $crit = 'IsInstalled=0 and IsHidden=0'
    if ($DriversOnly) { $crit += " and Type='Driver'" } elseif ($SoftwareOnly) { $crit += " and Type='Software'" }
    L "Searching for updates ($crit). This can take several minutes on an old laptop..."
    $result = $session.CreateUpdateSearcher().Search($crit)
    $todo = New-Object -ComObject Microsoft.Update.UpdateColl
    L "$($result.Updates.Count) update(s) found:"
    foreach ($u in $result.Updates) {
        $kind = 'update'
        if ($u.Type -eq 2) { $kind = 'driver' }
        $mb = [math]::Round($u.MaxDownloadSize / 1MB, 1)
        $note = ''
        if ($u.InstallationBehavior.CanRequestUserInput) { $note = '   (needs someone at the laptop - skipped)' }
        L ('  - [{0}] {1} ({2} MB){3}' -f $kind, $u.Title, $mb, $note)
        if (-not $note) {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            [void]$todo.Add($u)
        }
    }
    if ($Mode -eq 'Install') {
        if ($todo.Count -eq 0) { L 'Nothing to install.' }
        else {
            L "Downloading $($todo.Count) update(s)..."
            $dl = $session.CreateUpdateDownloader()
            $dl.Updates = $todo
            $r = $dl.Download()
            L "Download: $($codes[[int]$r.ResultCode])"
            L 'Installing - do not switch the laptop off...'
            $inst = $session.CreateUpdateInstaller()
            $inst.Updates = $todo
            $r = $inst.Install()
            for ($i = 0; $i -lt $todo.Count; $i++) {
                L ('  {0}: {1}' -f $todo.Item($i).Title, $codes[[int]$r.GetUpdateResult($i).ResultCode])
            }
            L "Overall: $($codes[[int]$r.ResultCode])"
            if ($r.RebootRequired) { L 'A RESTART IS NEEDED: run  Restart-Laptop  and reconnect after about 2 minutes.' }
        }
    } elseif ($todo.Count -gt 0) {
        L 'To install:  wu -Install      (drivers only:  wu -DriversOnly -Install)'
    }
} catch {
    L "ERROR: $($_.Exception.Message)"
}
L 'DONE'
