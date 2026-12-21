# DTS Go kit - one-line installer. Run in PowerShell:  irm https://go.diligenttech.net/get.ps1 | iex
# Downloads DTS-GoKit.zip from https://go.diligenttech.net, checks its SHA-256, unpacks it to
# C:\ProgramData\DTS\GoKit\DTS-GoKit and opens the Go menu (Go.cmd asks for administrator rights).
# Built 2026-12-21. Windows PowerShell 5.1 or later. Holds no secrets.
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$want = 'e7e1043869f5ff244afdec10bcb30d58d8eb9b362968451563166942319a4125'
$dir = Join-Path $env:ProgramData 'DTS\GoKit'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$zip = Join-Path $dir 'DTS-GoKit.zip'
Write-Host 'Downloading the DTS Go kit...'
$ProgressPreference = 'SilentlyContinue'
$ok = $false
for ($i = 1; $i -le 3 -and -not $ok; $i++) {
    try {
        Invoke-WebRequest -Uri 'https://go.diligenttech.net/DTS-GoKit.zip' -OutFile $zip -UseBasicParsing -TimeoutSec 60
        $have = (Get-FileHash -Path $zip -Algorithm SHA256).Hash.ToLower()
        if ($have -eq $want) { $ok = $true } else { Write-Host ('  try ' + $i + ': SHA-256 did not match (partial download) - trying again') }
    } catch { Write-Host ('  try ' + $i + ': ' + $_.Exception.Message) }
    if (-not $ok -and $i -lt 3) { Start-Sleep -Seconds (3 * $i) }
}
if (-not $ok) { Remove-Item $zip -Force -ErrorAction SilentlyContinue; throw 'The kit did not download with a matching SHA-256 after 3 tries - nothing was run. Check the connection and paste the line again.' }
$kit = Join-Path $dir 'DTS-GoKit'
if (Test-Path $kit) { Get-ChildItem -Path $kit -File | Remove-Item -Force }
Expand-Archive -Path $zip -DestinationPath $dir -Force
Write-Host ('DTS Go kit ready in ' + $kit + ' (SHA-256 checked). Opening the menu...')
Start-Process -FilePath (Join-Path $kit 'Go.cmd')
