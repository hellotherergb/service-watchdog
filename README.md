# Service Watchdog

Windows tray app that keeps selected services **stopped**. It does not delete them.

## Run with no install

Paste this in PowerShell. The first time, click **Yes** once so Windows can remember it. After that, the same paste opens the app with no popup:

```powershell
$t = 'ServiceWatchdogRun'
if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
  Start-ScheduledTask $t
} else {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $f = Join-Path $env:TEMP 'ServiceWatchdog.ps1'
  irm 'https://raw.githubusercontent.com/hellotherergb/service-watchdog/main/ServiceWatchdog.ps1' -OutFile $f
  Start-Process powershell -Verb RunAs -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$f`""
}
```

That downloads the app to a temp folder and opens it. It does not install a program. Windows requires that first Administrator click; the app cannot hide it.

## Run it from the folder

1. Right-click `Start-ServiceWatchdog.vbs` (or `Run.bat`) and start it.
2. Approve the Administrator prompt.
3. Check any service you want kept stopped.
4. Closing the window hides it to the tray. Right-click the tray icon to exit.

Optional: turn on **Start with Windows**.

## Files

- `ServiceWatchdog.ps1` — main app
- `Start-ServiceWatchdog.vbs` — launcher (no extra console)
- `Run.bat` — same launcher from a double-click
