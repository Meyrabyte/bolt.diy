# Short installer. In Terminal (Admin) on the laptop:
#   irm https://raw.githubusercontent.com/meyrabyte/bolt.diy/ccr-8036b152-lnkmhx/laptop-ssh/install.ps1 | iex
# Downloads setup-laptop.ps1 and runs it as a file (so its options and exit codes work normally).
$f = Join-Path $env:TEMP 'setup-laptop.ps1'
Invoke-WebRequest 'https://raw.githubusercontent.com/meyrabyte/bolt.diy/ccr-8036b152-lnkmhx/laptop-ssh/setup-laptop.ps1' -UseBasicParsing -OutFile $f
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $f
