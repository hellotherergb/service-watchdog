# Paste this whole script into PowerShell.
# First time: Windows may ask once so the silent launcher can be created.
# After that: the app opens with no Administrator popup.

$ErrorActionPreference = 'Continue'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}
catch {}

$taskName = 'ServiceWatchdogRun'
$existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($existing) {
    Start-ScheduledTask -TaskName $taskName
}
else {
    $url = 'https://raw.githubusercontent.com/hellotherergb/service-watchdog/main/ServiceWatchdog.ps1'
    $dir = Join-Path $env:TEMP 'ServiceWatchdog'
    $file = Join-Path $dir 'ServiceWatchdog.ps1'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file

    if (-not (Test-Path -LiteralPath $file) -or ((Get-Item -LiteralPath $file).Length -lt 200)) {
        throw 'Could not download Service Watchdog.'
    }

    $arg = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$file`""
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arg
}
