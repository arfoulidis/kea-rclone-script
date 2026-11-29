Option Explicit

Dim fso, shell, scriptDir, watcherPath, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
watcherPath = fso.BuildPath(scriptDir, "sync-watcher.ps1")

cmd = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & watcherPath & """"
shell.Run cmd, 0, False
