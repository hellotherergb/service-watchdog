Set sh = CreateObject("Wscript.Shell")
code = sh.Run("schtasks /Run /TN ServiceWatchdogRun", 0, True)
If code = 0 Then
    WScript.Quit 0
End If

Set fso = CreateObject("Scripting.FileSystemObject")
folder = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = folder & "\ServiceWatchdog.ps1"
args = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """"
Set app = CreateObject("Shell.Application")
app.ShellExecute "powershell.exe", args, folder, "runas", 0
