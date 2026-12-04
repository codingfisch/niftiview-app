# usage: irm https://github.com/codingfisch/niftiview-app/releases/latest/download/install.ps1 | iex
# a release asset (release.yml): the latest viewer (or $env:NIFTIVIEW_VERSION = 'v0.1.0'), checked
# against SHA256SUMS, runs `niftiview-gui.exe --install` (src/native/install.zig). A file
# PowerShell downloads has no "from the internet" mark: SmartScreen does not stop the unsigned exe
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue' # PowerShell 5.1 downloads much slower with a progress bar
$repo = 'codingfisch/niftiview-app'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 # 5.1: older TLS
$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'aarch64' } else { 'x86_64' }
$base = if ($env:NIFTIVIEW_VERSION) { "https://github.com/$repo/releases/download/$env:NIFTIVIEW_VERSION" }
        else { "https://github.com/$repo/releases/latest/download" }
$name = "niftiview-gui-windows-$arch.exe"
$tmp = Join-Path $env:TEMP 'niftiview-gui-setup.exe'
$sums = Join-Path $env:TEMP 'niftiview-SHA256SUMS'
Write-Host "downloading NiftiView ($name)"
Invoke-WebRequest "$base/$name" -OutFile $tmp -UseBasicParsing
Invoke-WebRequest "$base/SHA256SUMS" -OutFile $sums -UseBasicParsing
$line = Get-Content $sums | Where-Object { $_.EndsWith("  $name") } | Select-Object -First 1
$want = $line -split ' ' | Select-Object -First 1
Remove-Item $sums
if (-not $want -or (Get-FileHash $tmp -Algorithm SHA256).Hash -ne $want) {
    Remove-Item $tmp
    throw "checksum of $name does not match SHA256SUMS"
}
& $tmp --install
if ($LASTEXITCODE -ne 0) { throw "niftiview-gui --install failed ($LASTEXITCODE)" }
Remove-Item $tmp
