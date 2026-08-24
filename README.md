# Service Watchdog

Windows tray app that keeps selected services **stopped**. It does not delete them.

## Run it

1. Right-click `Start-ServiceWatchdog.vbs` (or `Run.bat`) and start it.
2. Approve the Administrator prompt.
3. Check any service you want kept stopped.
4. Closing the window hides it to the tray. Right-click the tray icon to exit.

Optional: turn on **Start with Windows**.

## Files

- `ServiceWatchdog.ps1` — main app
- `Start-ServiceWatchdog.vbs` — launcher (no extra console)
- `Run.bat` — same launcher from a double-click
