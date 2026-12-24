#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'Apps\ShutdownTimer')
)

$ErrorActionPreference = 'Stop'

$sourceDir = $PSScriptRoot
$sourceScript = Join-Path $sourceDir 'ShutdownTimer.ps1'
$sourceIcon = Join-Path $sourceDir 'icon-green.ico'
if (-not (Test-Path -LiteralPath $sourceScript)) {
    throw 'Не найден ShutdownTimer.ps1 рядом с Install.ps1.'
}
if (-not (Test-Path -LiteralPath $sourceIcon)) {
    throw 'Не найден icon-green.ico рядом с Install.ps1.'
}

if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
}
$InstallDir = (Resolve-Path -LiteralPath $InstallDir).Path
$destScript = Join-Path $InstallDir 'ShutdownTimer.ps1'
$destIcon = Join-Path $InstallDir 'icon-green.ico'

if ([IO.Path]::GetFullPath($sourceScript) -ne [IO.Path]::GetFullPath($destScript)) {
    Copy-Item -LiteralPath $sourceScript -Destination $destScript -Force
}
if ([IO.Path]::GetFullPath($sourceIcon) -ne [IO.Path]::GetFullPath($destIcon)) {
    Copy-Item -LiteralPath $sourceIcon -Destination $destIcon -Force
}

$ws = New-Object -ComObject WScript.Shell
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $ps)) {
    $ps = 'powershell.exe'
}
$arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $destScript + '"'
$iconPath = $destIcon

$shortcutFolders = @()
$desktop = [Environment]::GetFolderPath('Desktop')
if ([string]::IsNullOrWhiteSpace($desktop) -or -not (Test-Path -LiteralPath $desktop)) {
    $desktop = Join-Path $env:USERPROFILE 'Desktop'
}
if (Test-Path -LiteralPath $desktop) {
    $shortcutFolders += $desktop
}

$programs = [Environment]::GetFolderPath('Programs')
if ([string]::IsNullOrWhiteSpace($programs) -or -not (Test-Path -LiteralPath $programs)) {
    $programs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
}
if (Test-Path -LiteralPath $programs) {
    $shortcutFolders += $programs
}

foreach ($folder in $shortcutFolders) {
    $lnk = Join-Path $folder 'Таймер выключения.lnk'
    $shortcut = $ws.CreateShortcut($lnk)
    $shortcut.TargetPath = $ps
    $shortcut.Arguments = $arguments
    $shortcut.WorkingDirectory = $InstallDir
    $shortcut.IconLocation = $iconPath + ',0'
    $shortcut.Description = 'Таймер выключения'
    $shortcut.Save()
    Write-Output ('Ярлык: ' + $lnk)
}

Write-Output ''
Write-Output ('Установлено в: ' + $InstallDir)
Write-Output 'Запустите ярлык «Таймер выключения» на рабочем столе или в меню «Пуск».'
