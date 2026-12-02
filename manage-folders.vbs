Option Explicit

Dim fso, shell, scriptDir, managerPath, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
managerPath = fso.BuildPath(scriptDir, "manage-folders.ps1")

cmd = "powershell.exe -STA -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & managerPath & """"
shell.Run cmd, 0, False
