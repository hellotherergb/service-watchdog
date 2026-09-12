# Service Watchdog - keep chosen Windows services stopped (never deleted).
# Run as Administrator so most services can be stopped.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $arg = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList $arg
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch {}
try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch {}

Add-Type -AssemblyName System.ServiceProcess

if (-not ('Watchdog.Native' -as [type])) {
    Add-Type -Name Native -Namespace Watchdog -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern System.IntPtr GetConsoleWindow();
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern bool FreeConsole();
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
'@
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Show-StartupError {
    param([string]$Message)
    $dir = Join-Path $env:APPDATA 'ServiceWatchdog'
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path (Join-Path $dir 'error.log') -Value $line -Encoding UTF8
    [System.Windows.Forms.MessageBox]::Show(
        $Message,
        'Service Watchdog',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Hide-ConsoleWindow {
    try { [void][Watchdog.Native]::FreeConsole() } catch {}
    try {
        $console = [Watchdog.Native]::GetConsoleWindow()
        if ($console -ne [IntPtr]::Zero) {
            [void][Watchdog.Native]::ShowWindow($console, 0)
        }
    }
    catch {}
}

if (-not (Test-IsAdministrator)) {
    try {
        $silent = Get-ScheduledTask -TaskName 'ServiceWatchdogRun' -ErrorAction SilentlyContinue
        if ($silent) {
            Start-ScheduledTask -TaskName 'ServiceWatchdogRun'
            exit
        }
    }
    catch {}
    $arg = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $arg | Out-Null
        exit
    }
    catch {
        Show-StartupError "Administrator permission is required so services can be stopped.`r`n`r`nIf a Windows prompt appeared, click Yes.`r`n`r`n$($_.Exception.Message)"
        exit
    }
}

[System.Windows.Forms.Application]::SetUnhandledExceptionMode(
    [System.Windows.Forms.UnhandledExceptionMode]::CatchException
)
[System.Windows.Forms.Application]::add_ThreadException({
        param($sender, $e)
        try { Write-AppLog $e.Exception.Message } catch {}
    })

$script:AppName = 'Service Watchdog'
$script:TaskName = 'ServiceWatchdog'
$script:TaskNameRun = 'ServiceWatchdogRun'
$script:ConfigDir = Join-Path $env:APPDATA 'ServiceWatchdog'
$script:ConfigPath = Join-Path $script:ConfigDir 'config.json'
$script:Watched = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$script:WatchedApps = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$script:Services = @()
$script:Apps = @()
$script:Watching = $true
$script:NotifyOnStop = $true
$script:PollMs = 2000
$script:SuppressChecks = $false
$script:SuppressAppChecks = $false
$script:LastNotify = @{}
$script:IconBitmaps = New-Object System.Collections.Generic.List[System.Drawing.Bitmap]

$CriticalNames = @(
    'RpcSs', 'DcomLaunch', 'RpcEptMapper', 'LSM', 'SamSs', 'PlugPlay',
    'Power', 'EventLog', 'CryptSvc', 'Winmgmt', 'Schedule', 'ProfSvc',
    'UserManager', 'BrokerInfrastructure', 'SystemEventsBroker'
)

$CriticalAppNames = @(
    'explorer', 'dwm', 'winlogon', 'csrss', 'lsass', 'services', 'smss',
    'svchost', 'System', 'Idle', 'csrss', 'RuntimeBroker', 'SearchHost',
    'ShellExperienceHost', 'StartMenuExperienceHost', 'sihost', 'taskhostw',
    'dllhost', 'conhost', 'ctfmon', 'ApplicationFrameHost', 'SecurityHealthSystray'
)

function Get-DefaultConfig {
    [pscustomobject]@{
        watchedServices     = @()
        watchedApps         = @()
        pollIntervalSeconds = 2
        watching            = $true
        notifyOnStop        = $true
        startWithWindows    = $false
    }
}

function Load-Config {
    if (-not (Test-Path $script:ConfigPath)) {
        return (Get-DefaultConfig)
    }
    try {
        $info = Get-Item -LiteralPath $script:ConfigPath -ErrorAction Stop
        if ($info.Length -lt 2) { return (Get-DefaultConfig) }
        $raw = [IO.File]::ReadAllText($info.FullName)
        if ([string]::IsNullOrWhiteSpace($raw)) { return (Get-DefaultConfig) }
        $json = $raw | ConvertFrom-Json
        $cfg = Get-DefaultConfig
        if ($null -ne $json.watchedServices) { $cfg.watchedServices = @($json.watchedServices) }
        if ($null -ne $json.watchedApps) { $cfg.watchedApps = @($json.watchedApps) }
        if ($null -ne $json.pollIntervalSeconds) { $cfg.pollIntervalSeconds = [int]$json.pollIntervalSeconds }
        if ($null -ne $json.watching) { $cfg.watching = [bool]$json.watching }
        if ($null -ne $json.notifyOnStop) { $cfg.notifyOnStop = [bool]$json.notifyOnStop }
        if ($null -ne $json.startWithWindows) { $cfg.startWithWindows = [bool]$json.startWithWindows }
        return $cfg
    }
    catch {
        return (Get-DefaultConfig)
    }
}

function Save-Config {
    if (-not (Test-Path $script:ConfigDir)) {
        New-Item -ItemType Directory -Path $script:ConfigDir -Force | Out-Null
    }
    $cfg = [pscustomobject]@{
        watchedServices     = @($script:Watched)
        watchedApps         = @($script:WatchedApps)
        pollIntervalSeconds = [Math]::Max(1, [int]($script:PollMs / 1000))
        watching            = $script:Watching
        notifyOnStop        = $script:NotifyOnStop
        startWithWindows    = (Test-StartupEnabled)
    }
    try {
        $cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch {}
}

function Test-StartupEnabled {
    try {
        $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction Stop
        return ($task.Settings.Enabled -eq $true)
    }
    catch {
        return $false
    }
}

function Register-SilentLaunchTask {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) { return }
    if (-not (Test-IsAdministrator)) { return }
    try {
        $file = $PSCommandPath
        $arg = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$file`""
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
        $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -RunLevel Highest -LogonType Interactive
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Unregister-ScheduledTask -TaskName $script:TaskNameRun -Confirm:$false -ErrorAction SilentlyContinue
        Register-ScheduledTask -TaskName $script:TaskNameRun -Action $action -Principal $principal -Settings $settings -Description 'Opens Service Watchdog already elevated so later launches skip the Administrator prompt.' | Out-Null
    }
    catch {}
}

function Set-StartupEnabled([bool]$enabled) {
    Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
    if (-not $enabled) { return }

    $file = $PSCommandPath
    $arg = "-STA -NoProfile -ExecutionPolicy Bypass -File `"$file`""
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -RunLevel Highest -LogonType Interactive
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Keeps selected Windows services stopped.' | Out-Null
}

function New-AppIcon([System.Drawing.Color]$fill) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $brush = New-Object System.Drawing.SolidBrush $fill
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 2
    $white = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
    $g.FillEllipse($brush, 2, 2, 28, 28)
    $g.DrawEllipse($pen, 2, 2, 28, 28)
    $g.FillRectangle($white, 10, 10, 12, 12)
    $g.Dispose()
    $brush.Dispose()
    $pen.Dispose()
    $white.Dispose()
    $script:IconBitmaps.Add($bmp) | Out-Null
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Write-AppLog([string]$message) {
    if ($null -eq $script:LogBox) { return }
    $line = '{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $message
    if ($script:Form.InvokeRequired) {
        $script:Form.BeginInvoke([Action[string]] {
                param($text)
                $script:LogBox.AppendText($text + [Environment]::NewLine)
            }, $line) | Out-Null
    }
    else {
        $script:LogBox.AppendText($line + [Environment]::NewLine)
    }
}

function Update-StatusText {
    $svcCount = $script:Watched.Count
    $appCount = $script:WatchedApps.Count
    $state = if ($script:Watching) { 'Watching' } else { 'Paused' }
    $script:StatusLabel.Text = '{0}  ·  {1} service(s), {2} app(s) blocked  ·  check every {3}s' -f $state, $svcCount, $appCount, [int]($script:PollMs / 1000)
    $script:Tray.Text = '{0} ({1})' -f $script:AppName, $state
    $script:Tray.Icon = if ($script:Watching) { $script:IconOn } else { $script:IconOff }
    $script:PauseButton.Text = if ($script:Watching) { 'Pause watcher' } else { 'Resume watcher' }
}

function Get-ServiceSnapshot {
    $list = [System.ServiceProcess.ServiceController]::GetServices()
    $rows = foreach ($svc in $list) {
        $start = ''
        try { $start = [string]$svc.StartType } catch { $start = '' }
        [pscustomobject]@{
            Name        = $svc.ServiceName
            DisplayName = $svc.DisplayName
            State       = [string]$svc.Status
            StartMode   = $start
        }
    }
    @($rows | Sort-Object DisplayName)
}

function Refresh-ServiceList {
    $script:StatusLabel.Text = 'Loading services...'
    $script:Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        $script:Services = @(Get-ServiceSnapshot)
        Fill-ServiceView
        Write-AppLog ("Loaded {0} services." -f $script:Services.Count)
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show(
            "Could not list Windows services.`r`n$($_.Exception.Message)",
            $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
    }
    finally {
        $script:Form.Cursor = [System.Windows.Forms.Cursors]::Default
        Update-StatusText
    }
}

function Fill-ServiceView {
    $query = $script:SearchBox.Text.Trim()
    $onlyWatched = $script:WatchedOnly.Checked
    $script:SuppressChecks = $true
    $script:List.BeginUpdate()
    try {
        $script:List.Items.Clear()
        foreach ($svc in @($script:Services)) {
            $watched = $script:Watched.Contains($svc.Name)
            if ($onlyWatched -and -not $watched) { continue }
            if ($query) {
                $hay = '{0} {1}' -f $svc.Name, $svc.DisplayName
                if ($hay.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            }
            $item = New-Object System.Windows.Forms.ListViewItem($svc.Name)
            [void]$item.SubItems.Add([string]$svc.DisplayName)
            [void]$item.SubItems.Add([string]$svc.State)
            [void]$item.SubItems.Add([string]$svc.StartMode)
            $item.Checked = $watched
            $item.Tag = $svc.Name
            if ($svc.State -eq 'Running') {
                $item.ForeColor = [System.Drawing.Color]::FromArgb(20, 90, 50)
            }
            [void]$script:List.Items.Add($item)
        }
    }
    finally {
        $script:List.EndUpdate()
        $script:SuppressChecks = $false
    }
}

function Stop-WatchedService([string]$name) {
    try {
        $svc = New-Object System.ServiceProcess.ServiceController($name)
        $svc.Refresh()
        if ($svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
            return
        }
        $display = $svc.DisplayName
        $svc.Stop()
        Write-AppLog ("Stopped {0} ({1}). Service still exists." -f $display, $name)
        Show-StopTip $name $display
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match 'not found|does not exist') {
            Write-AppLog "Service '$name' was not found (it was not deleted by this app)."
        }
        else {
            Write-AppLog ("Could not stop {0}: {1}" -f $name, $msg)
        }
    }
}

function Show-StopTip([string]$name, [string]$display) {
    if (-not $script:NotifyOnStop) { return }
    $now = Get-Date
    if ($script:LastNotify.ContainsKey($name)) {
        $last = $script:LastNotify[$name]
        if (($now - $last).TotalSeconds -lt 30) { return }
    }
    $script:LastNotify[$name] = $now
    $script:Tray.BalloonTipTitle = $script:AppName
    $script:Tray.BalloonTipText = "Stopped $display"
    $script:Tray.ShowBalloonTip(2500)
}

function Invoke-WatchPass {
    if (-not $script:Watching) { return }
    foreach ($name in @($script:Watched)) {
        Stop-WatchedService $name
    }
    foreach ($name in @($script:WatchedApps)) {
        Stop-WatchedApp $name
    }
}

function Confirm-WatchService([string]$name, [string]$display) {
    $warn = ''
    if ($CriticalNames -contains $name) {
        $warn = "`r`n`r`nThis looks like a core Windows service. Stopping it can make the PC unstable. The service will not be deleted."
    }
    $text = "Keep '{0}' ({1}) stopped whenever it is running?`r`n`r`nThe service will be stopped, not deleted.{2}" -f $display, $name, $warn
    $icon = if ($warn) { [System.Windows.Forms.MessageBoxIcon]::Warning } else { [System.Windows.Forms.MessageBoxIcon]::Question }
    $result = [System.Windows.Forms.MessageBox]::Show(
        $text,
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        $icon
    )
    return ($result -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Get-AppCatalog {
    @(
        [pscustomobject]@{ Name = 'chrome'; DisplayName = 'Google Chrome'; Group = 'Google' }
        [pscustomobject]@{ Name = 'GoogleDriveFS'; DisplayName = 'Google Drive'; Group = 'Google' }
        [pscustomobject]@{ Name = 'googledrivesync'; DisplayName = 'Google Drive (Backup and Sync)'; Group = 'Google' }
        [pscustomobject]@{ Name = 'GoogleEarthPro'; DisplayName = 'Google Earth Pro'; Group = 'Google' }
        [pscustomobject]@{ Name = 'YouTube'; DisplayName = 'YouTube'; Group = 'Google' }
        [pscustomobject]@{ Name = 'msedge'; DisplayName = 'Microsoft Edge'; Group = 'Browser' }
        [pscustomobject]@{ Name = 'firefox'; DisplayName = 'Mozilla Firefox'; Group = 'Browser' }
        [pscustomobject]@{ Name = 'brave'; DisplayName = 'Brave'; Group = 'Browser' }
        [pscustomobject]@{ Name = 'Discord'; DisplayName = 'Discord'; Group = 'App' }
        [pscustomobject]@{ Name = 'Spotify'; DisplayName = 'Spotify'; Group = 'App' }
        [pscustomobject]@{ Name = 'steam'; DisplayName = 'Steam'; Group = 'App' }
        [pscustomobject]@{ Name = 'steamwebhelper'; DisplayName = 'Steam (helper)'; Group = 'App' }
    )
}

function Get-AppSnapshot {
    $running = @{}
    try {
        foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
            if ($proc.ProcessName) { $running[$proc.ProcessName] = $true }
        }
    }
    catch {}

    $map = @{}
    foreach ($app in (Get-AppCatalog)) {
        $state = if ($running.ContainsKey($app.Name)) { 'Running' } else { 'Not running' }
        $map[$app.Name] = [pscustomobject]@{
            Name        = $app.Name
            DisplayName = $app.DisplayName
            Group       = $app.Group
            State       = $state
        }
    }

    try {
        foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
            if ($proc.MainWindowHandle -eq [IntPtr]::Zero) { continue }
            $name = $proc.ProcessName
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            if ($CriticalAppNames -contains $name) { continue }
            if ($map.ContainsKey($name)) { continue }
            $title = $proc.MainWindowTitle
            if ([string]::IsNullOrWhiteSpace($title)) { $title = $name }
            $map[$name] = [pscustomobject]@{
                Name        = $name
                DisplayName = $title
                Group       = 'Open app'
                State       = 'Running'
            }
        }
    }
    catch {}

    @($map.Values | Sort-Object @{ Expression = { if ($_.Group -eq 'Google') { '0' } else { '1' } } }, DisplayName)
}

function Refresh-AppList {
    try {
        $script:Apps = @(Get-AppSnapshot)
        Fill-AppView
        Write-AppLog ("Loaded {0} apps for screen time." -f $script:Apps.Count)
    }
    catch {
        Write-AppLog ("Could not list apps: {0}" -f $_.Exception.Message)
    }
}

function Fill-AppView {
    $query = $script:SearchBox.Text.Trim()
    $onlyWatched = $script:WatchedOnly.Checked
    $script:SuppressAppChecks = $true
    $script:AppList.BeginUpdate()
    try {
        $script:AppList.Items.Clear()
        foreach ($app in @($script:Apps)) {
            $watched = $script:WatchedApps.Contains($app.Name)
            if ($onlyWatched -and -not $watched) { continue }
            if ($query) {
                $hay = '{0} {1} {2}' -f $app.Name, $app.DisplayName, $app.Group
                if ($hay.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            }
            $item = New-Object System.Windows.Forms.ListViewItem($app.DisplayName)
            [void]$item.SubItems.Add([string]$app.Name)
            [void]$item.SubItems.Add([string]$app.Group)
            [void]$item.SubItems.Add([string]$app.State)
            $item.Checked = $watched
            $item.Tag = $app.Name
            if ($app.State -eq 'Running') {
                $item.ForeColor = [System.Drawing.Color]::FromArgb(20, 90, 50)
            }
            if ($app.Group -eq 'Google') {
                $item.BackColor = [System.Drawing.Color]::FromArgb(255, 248, 230)
            }
            [void]$script:AppList.Items.Add($item)
        }
    }
    finally {
        $script:AppList.EndUpdate()
        $script:SuppressAppChecks = $false
    }
}

function Stop-WatchedApp([string]$name) {
    try {
        $procs = [System.Diagnostics.Process]::GetProcessesByName($name)
        if ($null -eq $procs -or $procs.Count -eq 0) { return }
        foreach ($proc in $procs) {
            try { $proc.Kill() } catch {}
        }
        Write-AppLog ("Closed {0} (screen time). The app was not uninstalled." -f $name)
        Show-StopTip $name $name
    }
    catch {
        Write-AppLog ("Could not close {0}: {1}" -f $name, $_.Exception.Message)
    }
}

function Confirm-WatchApp([string]$name, [string]$display) {
    if ($CriticalAppNames -contains $name) {
        [System.Windows.Forms.MessageBox]::Show(
            ("'{0}' is a system app and cannot be blocked." -f $name),
            $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
        return $false
    }
    $extra = ''
    if ($name -eq 'chrome') {
        $extra = "`r`n`r`nExample: this is Google Chrome screen time. Chrome will close if it is opened. It will not be uninstalled."
    }
    $text = "Keep '{0}' ({1}) closed whenever it is opened?`r`n`r`nThis is screen time blocking. The app is not deleted.{2}" -f $display, $name, $extra
    $result = [System.Windows.Forms.MessageBox]::Show(
        $text,
        $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    return ($result -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Enable-GoogleChromeExample {
    $name = 'chrome'
    [void]$script:WatchedApps.Add($name)
    Save-Config
    Update-StatusText
    Write-AppLog 'Screen time example enabled: Google Chrome will be closed if it opens.'
    Stop-WatchedApp $name
    Fill-AppView
}

# --- UI ---
$script:IconOn = New-AppIcon ([System.Drawing.Color]::FromArgb(180, 40, 40))
$script:IconOff = New-AppIcon ([System.Drawing.Color]::FromArgb(110, 110, 110))

$script:Form = New-Object System.Windows.Forms.Form
$script:Form.Text = $script:AppName
$script:Form.Size = New-Object System.Drawing.Size(980, 680)
$script:Form.StartPosition = 'CenterScreen'
$script:Form.MinimumSize = New-Object System.Drawing.Size(760, 480)
$script:Form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$script:Form.Icon = $script:IconOn

$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = 86
$header.BackColor = [System.Drawing.Color]::FromArgb(32, 36, 44)

$title = New-Object System.Windows.Forms.Label
$title.Text = 'Service Watchdog'
$title.ForeColor = [System.Drawing.Color]::White
$title.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 16)
$title.Location = New-Object System.Drawing.Point(16, 10)
$title.AutoSize = $true
$header.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = 'Screen time: pick an app (Google Chrome is the example). If it opens, it is closed. Nothing is uninstalled.'
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(190, 198, 210)
$subtitle.Location = New-Object System.Drawing.Point(18, 44)
$subtitle.AutoSize = $true
$header.Controls.Add($subtitle)

$startupBox = New-Object System.Windows.Forms.CheckBox
$startupBox.Text = 'Start with Windows'
$startupBox.ForeColor = [System.Drawing.Color]::White
$startupBox.AutoSize = $true
$startupBox.Anchor = 'Top,Right'
$startupBox.Location = New-Object System.Drawing.Point(780, 16)
$header.Controls.Add($startupBox)
$header.add_Resize({
        try {
            $startupBox.Left = [Math]::Max(520, $header.ClientSize.Width - $startupBox.PreferredSize.Width - 20)
            $startupBox.Top = 18
        }
        catch {}
    })

$toolbar = New-Object System.Windows.Forms.Panel
$toolbar.Dock = 'Top'
$toolbar.Height = 44
$toolbar.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 4)

$searchLabel = New-Object System.Windows.Forms.Label
$searchLabel.Text = 'Search'
$searchLabel.Location = New-Object System.Drawing.Point(12, 12)
$searchLabel.AutoSize = $true
$toolbar.Controls.Add($searchLabel)

$script:SearchBox = New-Object System.Windows.Forms.TextBox
$script:SearchBox.Location = New-Object System.Drawing.Point(64, 8)
$script:SearchBox.Width = 280
$script:SearchBox.Anchor = 'Top,Left'
$toolbar.Controls.Add($script:SearchBox)

$script:WatchedOnly = New-Object System.Windows.Forms.CheckBox
$script:WatchedOnly.Text = 'Show watched only'
$script:WatchedOnly.Location = New-Object System.Drawing.Point(360, 10)
$script:WatchedOnly.AutoSize = $true
$toolbar.Controls.Add($script:WatchedOnly)

$refreshButton = New-Object System.Windows.Forms.Button
$refreshButton.Text = 'Refresh'
$refreshButton.Width = 90
$refreshButton.Location = New-Object System.Drawing.Point(520, 6)
$toolbar.Controls.Add($refreshButton)

$script:PauseButton = New-Object System.Windows.Forms.Button
$script:PauseButton.Text = 'Pause watcher'
$script:PauseButton.Width = 120
$script:PauseButton.Location = New-Object System.Drawing.Point(618, 6)
$toolbar.Controls.Add($script:PauseButton)

$script:GoogleButton = New-Object System.Windows.Forms.Button
$script:GoogleButton.Text = 'Block Google Chrome'
$script:GoogleButton.Width = 150
$script:GoogleButton.Location = New-Object System.Drawing.Point(748, 6)
$toolbar.Controls.Add($script:GoogleButton)

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.Dock = 'Bottom'
$script:StatusLabel.Height = 26
$script:StatusLabel.TextAlign = 'MiddleLeft'
$script:StatusLabel.Padding = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
$script:StatusLabel.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 248)

$logPanel = New-Object System.Windows.Forms.Panel
$logPanel.Dock = 'Bottom'
$logPanel.Height = 150

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true
$script:LogBox.ReadOnly = $true
$script:LogBox.ScrollBars = 'Vertical'
$script:LogBox.Dock = 'Fill'
$script:LogBox.BackColor = [System.Drawing.Color]::White
$logPanel.Controls.Add($script:LogBox)

$logCaption = New-Object System.Windows.Forms.Label
$logCaption.Text = 'Activity'
$logCaption.Dock = 'Top'
$logCaption.Height = 22
$logCaption.Padding = New-Object System.Windows.Forms.Padding(8, 4, 0, 0)
$logPanel.Controls.Add($logCaption)

$script:List = New-Object System.Windows.Forms.ListView
$script:List.Dock = 'Fill'
$script:List.View = 'Details'
$script:List.FullRowSelect = $true
$script:List.CheckBoxes = $true
$script:List.HideSelection = $false
$script:List.Columns.Add('Service name', 220) | Out-Null
$script:List.Columns.Add('Display name', 380) | Out-Null
$script:List.Columns.Add('Status', 110) | Out-Null
$script:List.Columns.Add('Start type', 120) | Out-Null

$script:AppList = New-Object System.Windows.Forms.ListView
$script:AppList.Dock = 'Fill'
$script:AppList.View = 'Details'
$script:AppList.FullRowSelect = $true
$script:AppList.CheckBoxes = $true
$script:AppList.HideSelection = $false
$script:AppList.Columns.Add('App', 280) | Out-Null
$script:AppList.Columns.Add('Process', 160) | Out-Null
$script:AppList.Columns.Add('Kind', 110) | Out-Null
$script:AppList.Columns.Add('Status', 110) | Out-Null

$script:Tabs = New-Object System.Windows.Forms.TabControl
$script:Tabs.Dock = 'Fill'
$tabApps = New-Object System.Windows.Forms.TabPage
$tabApps.Text = 'Screen time (apps)'
$tabApps.Controls.Add($script:AppList)
$tabSvcs = New-Object System.Windows.Forms.TabPage
$tabSvcs.Text = 'Windows services'
$tabSvcs.Controls.Add($script:List)
[void]$script:Tabs.TabPages.Add($tabApps)
[void]$script:Tabs.TabPages.Add($tabSvcs)

# Later-docked controls sit closer to the form edge.
$script:Form.Controls.Add($script:Tabs)
$script:Form.Controls.Add($toolbar)
$script:Form.Controls.Add($header)
$script:Form.Controls.Add($logPanel)
$script:Form.Controls.Add($script:StatusLabel)

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = $script:IconOn
$script:Tray.Visible = $true
$script:Tray.Text = $script:AppName

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $trayMenu.Items.Add('Open')
$pauseItem = $trayMenu.Items.Add('Pause watcher')
$notifyItem = $trayMenu.Items.Add('Show a notification when a service is stopped')
$notifyItem.CheckOnClick = $true
[void]$trayMenu.Items.Add('-')
$exitItem = $trayMenu.Items.Add('Exit')
$script:Tray.ContextMenuStrip = $trayMenu

function Show-MainWindow {
    $script:Form.Show()
    $script:Form.WindowState = 'Normal'
    $script:Form.Activate()
}

$openItem.add_Click({ Show-MainWindow })
$script:Tray.add_DoubleClick({ Show-MainWindow })

$pauseItem.add_Click({
        $script:Watching = -not $script:Watching
        $pauseItem.Text = if ($script:Watching) { 'Pause watcher' } else { 'Resume watcher' }
        Save-Config
        Update-StatusText
        if ($script:Watching) { Write-AppLog 'Watcher resumed.' } else { Write-AppLog 'Watcher paused.' }
    })

$notifyItem.add_Click({
        $script:NotifyOnStop = $notifyItem.Checked
        Save-Config
    })

$exitItem.add_Click({
        Save-Config
        $script:Tray.Visible = $false
        [System.Windows.Forms.Application]::Exit()
    })

$script:Form.add_FormClosing({
        param($sender, $e)
        if ($e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
            $e.Cancel = $true
            $script:Form.Hide()
            $script:Tray.BalloonTipTitle = $script:AppName
            $script:Tray.BalloonTipText = 'Still running in the tray. Blocked services and apps stay closed.'
            $script:Tray.ShowBalloonTip(2500)
        }
    })

$script:SearchBox.add_TextChanged({
        try {
            if ($script:Tabs.SelectedIndex -eq 0) { Fill-AppView } else { Fill-ServiceView }
        }
        catch {}
    })
$script:WatchedOnly.add_CheckedChanged({
        try {
            if ($script:Tabs.SelectedIndex -eq 0) { Fill-AppView } else { Fill-ServiceView }
        }
        catch {}
    })
$refreshButton.add_Click({
        try {
            if ($script:Tabs.SelectedIndex -eq 0) { Refresh-AppList } else { Refresh-ServiceList }
        }
        catch {}
    })
$script:GoogleButton.add_Click({
        try { Enable-GoogleChromeExample } catch { Write-AppLog $_.Exception.Message }
    })
$script:Tabs.add_SelectedIndexChanged({
        try {
            if ($script:Tabs.SelectedIndex -eq 0) { Fill-AppView } else { Fill-ServiceView }
        }
        catch {}
    })

$script:PauseButton.add_Click({
        $script:Watching = -not $script:Watching
        $pauseItem.Text = if ($script:Watching) { 'Pause watcher' } else { 'Resume watcher' }
        Save-Config
        Update-StatusText
        if ($script:Watching) { Write-AppLog 'Watcher resumed.' } else { Write-AppLog 'Watcher paused.' }
    })

$startupBox.add_CheckedChanged({
        if ($startupBox.Tag -eq 'loading') { return }
        try {
            Set-StartupEnabled $startupBox.Checked
            Save-Config
            if ($startupBox.Checked) { Write-AppLog 'Will start with Windows (elevated).' } else { Write-AppLog 'Removed from Windows startup.' }
        }
        catch {
            $startupBox.Tag = 'loading'
            $startupBox.Checked = -not $startupBox.Checked
            $startupBox.Tag = $null
            [System.Windows.Forms.MessageBox]::Show(
                "Could not change startup.`r`n$($_.Exception.Message)",
                $script:AppName,
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
        }
    })

$script:List.add_ItemChecked({
        param($sender, $e)
        try {
        if ($script:SuppressChecks) { return }
        $name = [string]$e.Item.Tag
        $display = $e.Item.SubItems[1].Text
        if ($e.Item.Checked) {
            if (-not (Confirm-WatchService $name $display)) {
                $script:SuppressChecks = $true
                $e.Item.Checked = $false
                $script:SuppressChecks = $false
                return
            }
            [void]$script:Watched.Add($name)
            Write-AppLog ("Watching {0} ({1})." -f $display, $name)
            Stop-WatchedService $name
        }
        else {
            [void]$script:Watched.Remove($name)
            Write-AppLog ("No longer watching {0}." -f $name)
        }
        Save-Config
        Update-StatusText
        }
        catch {}
    })

$script:AppList.add_ItemChecked({
        param($sender, $e)
        try {
            if ($script:SuppressAppChecks) { return }
            $name = [string]$e.Item.Tag
            $display = $e.Item.Text
            if ($e.Item.Checked) {
                if (-not (Confirm-WatchApp $name $display)) {
                    $script:SuppressAppChecks = $true
                    $e.Item.Checked = $false
                    $script:SuppressAppChecks = $false
                    return
                }
                [void]$script:WatchedApps.Add($name)
                Write-AppLog ("Screen time on {0} ({1})." -f $display, $name)
                Stop-WatchedApp $name
            }
            else {
                [void]$script:WatchedApps.Remove($name)
                Write-AppLog ("Screen time off for {0}." -f $name)
            }
            Save-Config
            Update-StatusText
        }
        catch {}
    })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $script:PollMs
$timer.add_Tick({
        try { Invoke-WatchPass } catch { Write-AppLog $_.Exception.Message }
    })

# Load config and start
$cfg = Load-Config
foreach ($name in @($cfg.watchedServices)) {
    if ($name) { [void]$script:Watched.Add([string]$name) }
}
foreach ($name in @($cfg.watchedApps)) {
    if ($name) { [void]$script:WatchedApps.Add([string]$name) }
}
$script:Watching = [bool]$cfg.watching
$script:NotifyOnStop = [bool]$cfg.notifyOnStop
$seconds = [Math]::Max(1, [int]$cfg.pollIntervalSeconds)
$script:PollMs = $seconds * 1000
$timer.Interval = $script:PollMs
$notifyItem.Checked = $script:NotifyOnStop
$pauseItem.Text = if ($script:Watching) { 'Pause watcher' } else { 'Resume watcher' }

$startupBox.Tag = 'loading'
$startupBox.Checked = Test-StartupEnabled
$startupBox.Tag = $null

Register-SilentLaunchTask
Write-AppLog 'Running as Administrator. Services and apps are stopped/closed only - never deleted.'
$script:LoadedOnce = $false
$timer.Start()
$script:Form.ShowInTaskbar = $true
$script:Form.WindowState = 'Normal'
$script:Form.TopMost = $true
$script:Form.add_Shown({
        Hide-ConsoleWindow
        $script:Form.Activate()
        $script:Form.BringToFront()
        $script:Form.TopMost = $false
        if ($script:LoadedOnce) { return }
        $script:LoadedOnce = $true
        $script:StatusLabel.Text = 'Loading screen time apps...'
        $script:LoadTimer = New-Object System.Windows.Forms.Timer
        $script:LoadTimer.Interval = 100
        $script:LoadTimer.add_Tick({
                $script:LoadTimer.Stop()
                try { Refresh-AppList } catch {}
                try { Refresh-ServiceList } catch {}
            })
        $script:LoadTimer.Start()
    })
[System.Windows.Forms.Application]::Run($script:Form)

$timer.Stop()
$script:Tray.Visible = $false
$script:Tray.Dispose()
foreach ($bmp in $script:IconBitmaps) { $bmp.Dispose() }
