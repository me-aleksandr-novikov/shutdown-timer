#requires -Version 5.1
param(
    [string]$DataDir,
    [switch]$SelfTest,
    [switch]$DryRun,
    [ValidateSet('Soft', 'Force')][string]$TaskAction
)

$ErrorActionPreference = 'Stop'

$script:AppTitle = 'Таймер выключения'
$script:MaxMinutes = 10080
$script:AppDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:AppDir)) {
    $script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$script:ScriptPath = $PSCommandPath
if ([string]::IsNullOrWhiteSpace($script:ScriptPath)) {
    $script:ScriptPath = Join-Path $script:AppDir 'ShutdownTimer.ps1'
}
$script:ShutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
$script:IconPath = Join-Path $script:AppDir 'icon-green.ico'
$script:DefaultGraceSeconds = 120
$script:SkipTaskRegistration = $false

if ([string]::IsNullOrWhiteSpace($DataDir)) {
    $DataDir = Join-Path $env:LOCALAPPDATA 'DSH\ShutdownTimer'
}
$script:DataDir = [System.IO.Path]::GetFullPath($DataDir)
$defaultDataDir = [System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'DSH\ShutdownTimer'))
$script:TaskNameSoft = 'DSH ShutdownTimer Soft'
$script:TaskNameForce = 'DSH ShutdownTimer Force'
if ($script:DataDir -ne $defaultDataDir) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hashBytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($script:DataDir.ToLowerInvariant()))
    $suffix = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 8).ToLowerInvariant()
    $script:TaskNameSoft = 'DSH ShutdownTimer Soft-' + $suffix
    $script:TaskNameForce = 'DSH ShutdownTimer Force-' + $suffix
}
$script:StatePath = Join-Path $script:DataDir 'state.json'
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogPath = Join-Path $script:DataDir 'app.log'
$script:DryRun = [bool]$DryRun
$script:CurrentBootUtc = $null
$script:TargetUtc = $null
$script:CountdownTimer = $null
$script:CurrentForce = $true
$script:CurrentGraceSeconds = $script:DefaultGraceSeconds

function Ensure-AppDataDir {
    if (-not (Test-Path -LiteralPath $script:DataDir)) {
        New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
    }
}

function Write-AppLog {
    param([string]$Message)
    try {
        Ensure-AppDataDir
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($script:LogPath, $line + [Environment]::NewLine, $utf8)
    } catch {
    }
}

function ConvertFrom-IsoUtc {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    try {
        $dt = [DateTime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        return $dt.ToUniversalTime()
    } catch {
        return $null
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Clear-AppState {
    try {
        if (Test-Path -LiteralPath $script:StatePath) {
            Remove-Item -LiteralPath $script:StatePath -Force -ErrorAction SilentlyContinue
        }
    } catch {
    }
}

function Get-ActiveState {
    $data = Read-JsonFile $script:StatePath
    if (-not $data) {
        return $null
    }

    $target = ConvertFrom-IsoUtc ([string]$data.targetUtc)
    if (-not $target) {
        Clear-AppState
        return $null
    }

    $grace = 0
    if ($null -ne $data.graceSeconds) {
        [void][int]::TryParse([string]$data.graceSeconds, [ref]$grace)
    }
    $expireAt = $target.AddSeconds([Math]::Max(0, $grace) + 120)
    if ([DateTime]::UtcNow -gt $expireAt) {
        Clear-AppState
        return $null
    }

    if ($script:CurrentBootUtc -and $data.bootTimeUtc) {
        $savedBoot = ConvertFrom-IsoUtc ([string]$data.bootTimeUtc)
        if ($savedBoot -and [Math]::Abs(($savedBoot - $script:CurrentBootUtc).TotalSeconds) -gt 180) {
            Clear-AppState
            return $null
        }
    }

    return $data
}

function Save-AppState {
    param(
        [DateTime]$TargetUtc,
        [int]$Minutes,
        [bool]$ForceClose,
        [int]$GraceSeconds
    )

    Ensure-AppDataDir
    $boot = $null
    if ($script:CurrentBootUtc) {
        $boot = $script:CurrentBootUtc.ToString('o')
    }
    $obj = [ordered]@{
        version        = 2
        targetUtc      = $TargetUtc.ToUniversalTime().ToString('o')
        bootTimeUtc    = $boot
        minutes        = $Minutes
        force          = $ForceClose
        graceSeconds   = $GraceSeconds
        scheduledAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $json = $obj | ConvertTo-Json -Depth 3
    $tmp = $script:StatePath + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmp, $json, $utf8)
    Move-Item -LiteralPath $tmp -Destination $script:StatePath -Force
}

function Get-LastMinutes {
    $result = 60
    $data = Read-JsonFile $script:SettingsPath
    if ($data -and $null -ne $data.lastMinutes) {
        $parsed = 0
        if ([int]::TryParse([string]$data.lastMinutes, [ref]$parsed)) {
            if ($parsed -ge 1 -and $parsed -le $script:MaxMinutes) {
                $result = $parsed
            }
        }
    }
    return $result
}

function Save-LastMinutes {
    param([int]$Minutes)
    try {
        Ensure-AppDataDir
        $data = Read-JsonFile $script:SettingsPath
        $lastForce = $true
        if ($data -and $null -ne $data.lastForce) {
            $lastForce = [bool]$data.lastForce
        }
        $obj = [ordered]@{ lastMinutes = $Minutes; lastForce = $lastForce }
        $json = $obj | ConvertTo-Json -Depth 2
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($script:SettingsPath, $json, $utf8)
    } catch {
    }
}

function Get-LastForce {
    $result = $true
    $data = Read-JsonFile $script:SettingsPath
    if ($data -and $null -ne $data.lastForce) {
        $result = [bool]$data.lastForce
    }
    return $result
}

function Save-LastForce {
    param([bool]$ForceClose)
    try {
        Ensure-AppDataDir
        $data = Read-JsonFile $script:SettingsPath
        $lastMinutes = 60
        if ($data -and $null -ne $data.lastMinutes) {
            $parsed = 0
            if ([int]::TryParse([string]$data.lastMinutes, [ref]$parsed)) {
                $lastMinutes = $parsed
            }
        }
        $obj = [ordered]@{ lastMinutes = $lastMinutes; lastForce = $ForceClose }
        $json = $obj | ConvertTo-Json -Depth 2
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($script:SettingsPath, $json, $utf8)
    } catch {
    }
}

function Invoke-ShutdownCommand {
    param([string[]]$Arguments)

    if ($script:DryRun) {
        Write-AppLog ('DRYRUN ' + $script:ShutdownExe + ' ' + ($Arguments -join ' '))
        return [pscustomobject]@{ ExitCode = 0; Output = '' }
    }

    try {
        $out = & $script:ShutdownExe @Arguments 2>&1
        $code = $LASTEXITCODE
        $text = ($out | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        Write-AppLog ('SHUTDOWN ' + ($Arguments -join ' ') + ' -> ' + $code + ' ' + $text)
        return [pscustomobject]@{ ExitCode = $code; Output = $text.Trim() }
    } catch {
        Write-AppLog ('SHUTDOWN EXCEPTION ' + $_.Exception.Message)
        return [pscustomobject]@{ ExitCode = -1; Output = $_.Exception.Message }
    }
}

function Import-TaskModule {
    try {
        Import-Module ScheduledTasks -ErrorAction Stop
    } catch {
        throw ('Не удалось загрузить модуль планировщика заданий: ' + $_.Exception.Message)
    }
}

function Remove-TimerTasks {
    if ($script:SkipTaskRegistration) {
        return $true
    }
    try {
        Import-TaskModule
    } catch {
        Write-AppLog ('TASK IMPORT FAILED: ' + $_.Exception.Message)
        return $false
    }

    $ok = $true
    foreach ($name in @($script:TaskNameSoft, $script:TaskNameForce)) {
        try {
            $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($task) {
                Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
            }
        } catch {
            $ok = $false
            Write-AppLog ('TASK REMOVE FAILED ' + $name + ': ' + $_.Exception.Message)
        }
    }
    return $ok
}

function Test-TimerTasks {
    param([bool]$ForceClose)
    if ($script:SkipTaskRegistration) {
        return $true
    }
    try {
        Import-TaskModule
        if (-not (Get-ScheduledTask -TaskName $script:TaskNameSoft -ErrorAction SilentlyContinue)) {
            return $false
        }
        if ($ForceClose) {
            if (-not (Get-ScheduledTask -TaskName $script:TaskNameForce -ErrorAction SilentlyContinue)) {
                return $false
            }
        }
        return $true
    } catch {
        return $false
    }
}

function Register-TimerTask {
    param(
        [string]$Name,
        [DateTime]$AtUtc,
        [string]$Mode
    )

    Import-TaskModule
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $script:ScriptPath + '" -TaskAction ' + $Mode + ' -DataDir "' + $script:DataDir + '"'
    if ($script:DryRun) {
        $arguments += ' -DryRun'
    }

    $action = New-ScheduledTaskAction -Execute $ps -Argument $arguments -WorkingDirectory $script:AppDir
    $trigger = New-ScheduledTaskTrigger -Once -At $AtUtc.ToLocalTime()
    $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Set-ShutdownTimer {
    param(
        [int]$Minutes,
        [bool]$ForceClose = $true
    )

    $grace = $script:DefaultGraceSeconds
    $targetUtc = [DateTime]::UtcNow.AddSeconds([int]($Minutes * 60))

    if (-not $script:SkipTaskRegistration) {
        if (-not (Remove-TimerTasks)) {
            return [pscustomobject]@{
                Ok      = $false
                Message = 'Не удалось убрать старые задачи планировщика.'
            }
        }
        try {
            Register-TimerTask -Name $script:TaskNameSoft -AtUtc $targetUtc -Mode 'Soft'
            if ($ForceClose) {
                Register-TimerTask -Name $script:TaskNameForce -AtUtc $targetUtc.AddSeconds($grace) -Mode 'Force'
            }
            if (-not (Test-TimerTasks -ForceClose $ForceClose)) {
                throw 'Задача планировщика не появилась после регистрации.'
            }
        } catch {
            [void](Remove-TimerTasks)
            Write-AppLog ('SCHEDULE FAILED: ' + $_.Exception.Message)
            return [pscustomobject]@{
                Ok      = $false
                Message = 'Не удалось поставить задачи планировщика. ' + $_.Exception.Message
            }
        }
    }

    try {
        Save-AppState -TargetUtc $targetUtc -Minutes $Minutes -ForceClose $ForceClose -GraceSeconds $grace
        Save-LastMinutes -Minutes $Minutes
        Save-LastForce -ForceClose $ForceClose
    } catch {
        if (-not $script:SkipTaskRegistration) {
            [void](Remove-TimerTasks)
        }
        Write-AppLog ('STATE SAVE FAILED: ' + $_.Exception.Message)
        return [pscustomobject]@{
            Ok      = $false
            Message = 'Не удалось сохранить состояние таймера. ' + $_.Exception.Message
        }
    }

    return [pscustomobject]@{ Ok = $true; TargetUtc = $targetUtc; ForceClose = $ForceClose; GraceSeconds = $grace; Message = '' }
}

function Remove-ShutdownTimer {
    $state = Read-JsonFile $script:StatePath
    $target = $null
    if ($state) {
        $target = ConvertFrom-IsoUtc ([string]$state.targetUtc)
    }

    if (-not (Remove-TimerTasks)) {
        return [pscustomobject]@{
            Ok        = $false
            WasActive = $true
            Message   = 'Не удалось удалить задачи планировщика. Закройте приложение и попробуйте ещё раз.'
        }
    }

    $wasActive = $false
    if ($state -and $target -and $target -le [DateTime]::UtcNow.AddSeconds(60)) {
        $abort = Invoke-ShutdownCommand @('/a')
        if ($abort.ExitCode -eq 0) {
            $wasActive = $true
        } elseif ($abort.ExitCode -eq 1116) {
        } else {
            return [pscustomobject]@{
                Ok        = $false
                WasActive = $true
                Message   = 'Не удалось отменить выключение. Код ' + $abort.ExitCode + '. ' + $abort.Output
            }
        }
    }

    Clear-AppState
    return [pscustomobject]@{ Ok = $true; WasActive = $wasActive; Message = '' }
}

function Get-StateForTask {
    $data = Read-JsonFile $script:StatePath
    if (-not $data) {
        return $null
    }
    if (-not $data.version -or [int]$data.version -lt 2) {
        return $null
    }
    $target = ConvertFrom-IsoUtc ([string]$data.targetUtc)
    if (-not $target) {
        return $null
    }
    if (-not $script:CurrentBootUtc) {
        return $null
    }
    $savedBoot = ConvertFrom-IsoUtc ([string]$data.bootTimeUtc)
    if (-not $savedBoot) {
        return $null
    }
    if ([Math]::Abs(($savedBoot - $script:CurrentBootUtc).TotalSeconds) -gt 180) {
        return $null
    }
    return [pscustomobject]@{ Data = $data; Target = $target }
}

function Invoke-TaskAction {
    param([string]$Mode)

    $state = Get-StateForTask
    if (-not $state) {
        Write-AppLog ('TASK ' + $Mode + ' skipped: no valid state for this boot')
        return
    }

    $now = [DateTime]::UtcNow
    if ($Mode -eq 'Soft') {
        $delta = ($now - $state.Target).TotalSeconds
        if ($delta -lt -60 -or $delta -gt 900) {
            Write-AppLog ('TASK Soft skipped: outside time window (' + [int]$delta + 's)')
            return
        }
        $result = Invoke-ShutdownCommand @('/s', '/t', '0')
        Write-AppLog ('TASK Soft /s /t 0 -> ' + $result.ExitCode)
        return
    }

    if (-not [bool]$state.Data.force) {
        Write-AppLog 'TASK Force skipped: force fallback is disabled'
        return
    }
    $grace = $script:DefaultGraceSeconds
    if ($null -ne $state.Data.graceSeconds) {
        [void][int]::TryParse([string]$state.Data.graceSeconds, [ref]$grace)
    }
    $due = $state.Target.AddSeconds([Math]::Max(1, $grace))
    $delta = ($now - $due).TotalSeconds
    if ($delta -lt -60 -or $delta -gt 900) {
        Write-AppLog ('TASK Force skipped: outside time window (' + [int]$delta + 's)')
        return
    }

    $result = Invoke-ShutdownCommand @('/s', '/f', '/t', '0')
    Write-AppLog ('TASK Force /s /f /t 0 -> ' + $result.ExitCode)
    if ($result.ExitCode -eq 0) {
        Clear-AppState
        [void](Remove-TimerTasks)
    }
}

function Format-Countdown {
    param([TimeSpan]$Remaining)
    $total = $Remaining.TotalSeconds
    if ($total -le 0) {
        return '00:00:00'
    }
    $seconds = [Math]::Ceiling([double]$total)
    $ts = [TimeSpan]::FromSeconds([double]$seconds)
    if ($ts.TotalDays -ge 1) {
        $days = [int][Math]::Floor($ts.TotalDays)
        return ('{0} д {1:00}:{2:00}:{3:00}' -f $days, $ts.Hours, $ts.Minutes, $ts.Seconds)
    }
    return ('{0:00}:{1:00}:{2:00}' -f $ts.Hours, $ts.Minutes, $ts.Seconds)
}

function Get-TargetText {
    param([DateTime]$TargetUtc)
    $local = $TargetUtc.ToLocalTime()
    $today = (Get-Date).Date
    $dayText = ''
    if ($local.Date -eq $today) {
        $dayText = 'сегодня'
    } elseif ($local.Date -eq $today.AddDays(1)) {
        $dayText = 'завтра'
    } else {
        $dayText = $local.ToString('d.MM')
    }
    return 'Выключение ' + $dayText + ' в ' + $local.ToString('HH:mm')
}

function Get-CurrentBootUtc {
    try {
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
        return $boot.ToUniversalTime()
    } catch {
        return $null
    }
}

if ($TaskAction) {
    $script:CurrentBootUtc = Get-CurrentBootUtc
    Invoke-TaskAction -Mode $TaskAction
    exit 0
}

if ($SelfTest) {
    $testDir = Join-Path ([System.IO.Path]::GetTempPath()) ('DSH-ShutdownTimer-' + [Guid]::NewGuid().ToString('N'))
    $script:DataDir = $testDir
    $script:StatePath = Join-Path $testDir 'state.json'
    $script:SettingsPath = Join-Path $testDir 'settings.json'
    $script:LogPath = Join-Path $testDir 'app.log'
    $script:DryRun = $true
    $script:SkipTaskRegistration = $true
    $script:CurrentBootUtc = Get-CurrentBootUtc

    if ((Format-Countdown ([TimeSpan]::FromSeconds(3661))) -ne '01:01:01') { throw 'countdown format failed (1h)' }
    if ((Format-Countdown ([TimeSpan]::FromSeconds(90061))) -ne '1 д 01:01:01') { throw 'countdown format failed (day)' }
    if ((Format-Countdown ([TimeSpan]::FromSeconds(0.2))) -ne '00:00:01') { throw 'countdown rounding failed' }

    $res = Set-ShutdownTimer -Minutes 45 -ForceClose $true
    if (-not $res.Ok) { throw ('schedule failed: ' + $res.Message) }
    $state = Get-ActiveState
    if (-not $state) { throw 'state was not saved' }
    if ([int]$state.minutes -ne 45) { throw 'state minutes mismatch' }
    if (-not [bool]$state.force) { throw 'force state mismatch' }
    if ([int]$state.graceSeconds -ne 120) { throw 'grace state mismatch' }
    if ((Get-LastMinutes) -ne 45) { throw 'last minutes were not saved' }
    if (-not (Get-LastForce)) { throw 'last force was not saved' }

    $cancel = Remove-ShutdownTimer
    if (-not $cancel.Ok) { throw ('cancel failed: ' + $cancel.Message) }
    if (Get-ActiveState) { throw 'state was not cleared' }
    if (Test-Path -LiteralPath $script:StatePath) { throw 'state file still exists' }

    $past = [DateTime]::UtcNow.AddMinutes(-30)
    $bootTest = $null
    if ($script:CurrentBootUtc) {
        $bootTest = $script:CurrentBootUtc.ToString('o')
    }
    $pastState = [ordered]@{
        version      = 2
        targetUtc    = $past.ToString('o')
        bootTimeUtc  = $bootTest
        minutes      = 1
        force        = $true
        graceSeconds = 120
    } | ConvertTo-Json
    [System.IO.File]::WriteAllText($script:StatePath, $pastState, (New-Object System.Text.UTF8Encoding($false)))
    if (Get-ActiveState) { throw 'expired state was not cleared' }

    Remove-Item -LiteralPath $testDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Output 'SELFTEST OK'
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\DSH.ShutdownTimer', [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.MessageBox]::Show('Таймер уже открыт.', $script:AppTitle, 'OK', 'Information') | Out-Null
    exit 0
}

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Таймер выключения"
        Width="380" Height="318"
        WindowStartupLocation="CenterScreen"
        ResizeMode="NoResize"
        Background="#1B1B1F"
        Foreground="#F2F2F5"
        FontFamily="Segoe UI"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">
  <Window.Resources>
    <Style x:Key="FlatButton" TargetType="{x:Type Button}">
      <Setter Property="Background" Value="#2B2B34" />
      <Setter Property="Foreground" Value="#F2F2F5" />
      <Setter Property="FontFamily" Value="Segoe UI" />
      <Setter Property="FontSize" Value="13" />
      <Setter Property="Padding" Value="4,5" />
      <Setter Property="BorderThickness" Value="0" />
      <Setter Property="Cursor" Value="Hand" />
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type Button}">
            <Grid>
              <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}" />
              </Border>
              <Border x:Name="Shade" Background="#FFFFFF" CornerRadius="6" Opacity="0" IsHitTestVisible="False" />
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Shade" Property="Opacity" Value="0.08" />
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="Shade" Property="Opacity" Value="0.16" />
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.45" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PrimaryButton" TargetType="{x:Type Button}" BasedOn="{StaticResource FlatButton}">
      <Setter Property="Background" Value="#276749" />
      <Setter Property="Foreground" Value="#F2F8F4" />
      <Setter Property="FontSize" Value="14" />
      <Setter Property="FontWeight" Value="SemiBold" />
      <Setter Property="Padding" Value="4,9" />
    </Style>
    <Style x:Key="DangerButton" TargetType="{x:Type Button}" BasedOn="{StaticResource FlatButton}">
      <Setter Property="Background" Value="#3A2228" />
      <Setter Property="Foreground" Value="#FFB4B4" />
      <Setter Property="FontSize" Value="14" />
      <Setter Property="FontWeight" Value="SemiBold" />
      <Setter Property="Padding" Value="4,9" />
    </Style>
    <Style x:Key="FlatInput" TargetType="{x:Type TextBox}">
      <Setter Property="Background" Value="#292931" />
      <Setter Property="Foreground" Value="#FFFFFF" />
      <Setter Property="BorderBrush" Value="#454552" />
      <Setter Property="BorderThickness" Value="1" />
      <Setter Property="FontSize" Value="15" />
      <Setter Property="Padding" Value="4,2" />
      <Setter Property="CaretBrush" Value="#FFFFFF" />
      <Setter Property="VerticalContentAlignment" Value="Center" />
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type TextBox}">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="5">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center" />
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsKeyboardFocused" Value="True">
          <Setter Property="BorderBrush" Value="#3FA576" />
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="FlatCheckBox" TargetType="{x:Type CheckBox}">
      <Setter Property="Foreground" Value="#BFCBC4" />
      <Setter Property="FontSize" Value="11.5" />
      <Setter Property="Cursor" Value="Hand" />
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type CheckBox}">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="Box" Width="15" Height="15" CornerRadius="3" Background="#292931" BorderBrush="#454552" BorderThickness="1" VerticalAlignment="Center">
                <Path x:Name="Check" Data="M 3,7.5 L 6.5,11 L 12.5,4" Stroke="#F2F8F4" StrokeThickness="2" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" Visibility="Collapsed" />
              </Border>
              <ContentPresenter Margin="7,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}" />
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Check" Property="Visibility" Value="Visible" />
                <Setter TargetName="Box" Property="Background" Value="#2E8B57" />
                <Setter TargetName="Box" Property="BorderBrush" Value="#2E8B57" />
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Box" Property="BorderBrush" Value="#3FA576" />
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.45" />
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid x:Name="RootGrid" Margin="18,13,18,14" Focusable="True" Background="Transparent">
    <StackPanel x:Name="SetupPanel">
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="&#xE7E8;" FontFamily="Segoe MDL2 Assets" FontSize="17" Foreground="#3FA576" VerticalAlignment="Center" />
        <TextBlock Text="Таймер выключения" Margin="8,0,0,0" FontSize="19" FontWeight="SemiBold" VerticalAlignment="Center" />
      </StackPanel>
      <TextBlock Text="ПК выключится автоматически в заданное время" Margin="0,2,0,0" FontSize="11.5" Foreground="#9A9AA5" />
      <StackPanel Orientation="Horizontal" Margin="0,12,0,0">
        <TextBlock Text="Через" VerticalAlignment="Center" FontSize="13.5" Foreground="#DADAE0" />
        <TextBox x:Name="MinutesBox" Style="{StaticResource FlatInput}" Width="62" Height="28" Margin="8,0,0,0" Text="60" MaxLength="5" HorizontalContentAlignment="Center" VerticalContentAlignment="Center" />
        <TextBlock Text="минут" VerticalAlignment="Center" Margin="8,0,0,0" FontSize="13.5" Foreground="#DADAE0" />
      </StackPanel>
      <Grid Margin="0,9,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="*" />
        </Grid.ColumnDefinitions>
        <Button x:Name="Preset15" Grid.Column="0" Content="15 мин" Tag="15" Style="{StaticResource FlatButton}" Height="28" Margin="0,0,3,0" />
        <Button x:Name="Preset30" Grid.Column="1" Content="30 мин" Tag="30" Style="{StaticResource FlatButton}" Height="28" Margin="3,0,3,0" />
        <Button x:Name="Preset60" Grid.Column="2" Content="1 час" Tag="60" Style="{StaticResource FlatButton}" Height="28" Margin="3,0,3,0" />
        <Button x:Name="Preset120" Grid.Column="3" Content="2 часа" Tag="120" Style="{StaticResource FlatButton}" Height="28" Margin="3,0,0,0" />
      </Grid>
      <CheckBox x:Name="ForceCheck" Content="Принудительно через 2 мин, если не выключится" Style="{StaticResource FlatCheckBox}" Margin="0,10,0,0" />
      <Button x:Name="ScheduleButton" Content="Выключить через 60 мин" Style="{StaticResource PrimaryButton}" Margin="0,11,0,0" Height="36" />
      <TextBlock Text="Окно можно закрыть — таймер продолжит работать" Margin="0,7,0,0" FontSize="10.5" Foreground="#777781" />
    </StackPanel>
    <StackPanel x:Name="ActivePanel" Visibility="Collapsed">
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="&#xE7E8;" FontFamily="Segoe MDL2 Assets" FontSize="17" Foreground="#3FA576" VerticalAlignment="Center" />
        <TextBlock Text="Выключение запланировано" Margin="8,0,0,0" FontSize="19" FontWeight="SemiBold" VerticalAlignment="Center" />
      </StackPanel>
      <TextBlock x:Name="CountdownText" Text="00:00:00" Margin="0,15,0,0" FontSize="43" FontWeight="SemiBold" Foreground="#3FA576" HorizontalAlignment="Center" />
      <TextBlock x:Name="TargetText" Margin="0,1,0,0" FontSize="12.5" Foreground="#B6B6C0" HorizontalAlignment="Center" />
      <TextBlock x:Name="ForceNote" Margin="0,6,0,0" FontSize="11" Foreground="#8FA99A" HorizontalAlignment="Center" />
      <Button x:Name="CancelButton" Content="Отменить выключение" Style="{StaticResource DangerButton}" Margin="0,12,0,0" Height="36" />
      <TextBlock Text="Окно можно закрыть — таймер продолжит работать" Margin="0,7,0,0" FontSize="10.5" Foreground="#777781" />
    </StackPanel>
  </Grid>
</Window>
'@

$window = $null
try {
    $xmlReader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
    $window = [System.Windows.Markup.XamlReader]::Load($xmlReader)

    try {
        if (Test-Path -LiteralPath $script:IconPath) {
            $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($script:IconPath)))
        }
    } catch {
    }

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ShutdownTimerDwm
{
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
}
'@ -ErrorAction SilentlyContinue

    $window.Add_SourceInitialized({
        try {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
            if ($helper.Handle -ne [IntPtr]::Zero) {
                $dark = 1
                [void][ShutdownTimerDwm]::DwmSetWindowAttribute($helper.Handle, 20, [ref]$dark, 4)
                [void][ShutdownTimerDwm]::DwmSetWindowAttribute($helper.Handle, 19, [ref]$dark, 4)
                $corner = 2
                [void][ShutdownTimerDwm]::DwmSetWindowAttribute($helper.Handle, 33, [ref]$corner, 4)
            }
        } catch {
        }
    })

    $MinutesBox = $window.FindName('MinutesBox')
    $Preset15 = $window.FindName('Preset15')
    $Preset30 = $window.FindName('Preset30')
    $Preset60 = $window.FindName('Preset60')
    $Preset120 = $window.FindName('Preset120')
    $ScheduleButton = $window.FindName('ScheduleButton')
    $SetupPanel = $window.FindName('SetupPanel')
    $ActivePanel = $window.FindName('ActivePanel')
    $CountdownText = $window.FindName('CountdownText')
    $TargetText = $window.FindName('TargetText')
    $CancelButton = $window.FindName('CancelButton')
    $RootGrid = $window.FindName('RootGrid')
    $ForceCheck = $window.FindName('ForceCheck')
    $ForceNote = $window.FindName('ForceNote')

    $script:CountdownTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:CountdownTimer.Interval = [TimeSpan]::FromSeconds(1)

    function Update-ScheduleButton {
        $parsed = 0
        if ([int]::TryParse($MinutesBox.Text.Trim(), [ref]$parsed) -and $parsed -ge 1 -and $parsed -le $script:MaxMinutes) {
            $ScheduleButton.Content = 'Выключить через ' + $parsed + ' мин'
        } else {
            $ScheduleButton.Content = 'Запланировать выключение'
        }
    }

    function Update-Countdown {
        if (-not $script:TargetUtc) {
            return
        }
        $remaining = $script:TargetUtc - [DateTime]::UtcNow
        if ($remaining.TotalSeconds -le 0) {
            $script:CountdownTimer.Stop()
            $CountdownText.Text = '00:00:00'
            $TargetText.Text = 'Время вышло — Windows выключает ПК'
            return
        }
        $CountdownText.Text = Format-Countdown -Remaining $remaining
        $TargetText.Text = Get-TargetText -TargetUtc $script:TargetUtc
        $CancelButton.IsEnabled = $true
    }

    function Show-SetupView {
        $script:CountdownTimer.Stop()
        $script:TargetUtc = $null
        $ActivePanel.Visibility = [System.Windows.Visibility]::Collapsed
        $SetupPanel.Visibility = [System.Windows.Visibility]::Visible
        $CancelButton.IsEnabled = $true
        Update-ScheduleButton
        $RootGrid.Focus() | Out-Null
    }

    function Show-ActiveView {
        param(
            [DateTime]$TargetUtc,
            [bool]$ForceClose = $true,
            [int]$GraceSeconds = 120
        )
        $script:TargetUtc = $TargetUtc
        $SetupPanel.Visibility = [System.Windows.Visibility]::Collapsed
        $ActivePanel.Visibility = [System.Windows.Visibility]::Visible
        if ($ForceClose) {
            $minutes = [Math]::Max(1, [int][Math]::Round($GraceSeconds / 60.0))
            $ForceNote.Text = 'Если не выключится за ' + $minutes + ' мин — принудительное завершение'
        } else {
            $ForceNote.Text = 'Только мягкое выключение, без принудительного'
        }
        $CancelButton.IsEnabled = $true
        Update-Countdown
        $script:CountdownTimer.Start()
    }

    $script:CountdownTimer.Add_Tick({ Update-Countdown })

    $MinutesBox.Add_TextChanged({ Update-ScheduleButton })

    $MinutesBox.Add_PreviewTextInput({
        param($sender, $e)
        $e.Handled = -not ($e.Text -match '^[0-9]+$')
    })

    $MinutesBox.Add_PreviewKeyDown({
        param($sender, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Space) {
            $e.Handled = $true
        }
    })

    $minutesKeyDown = {
        param($sender, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
            $e.Handled = $true
            $ScheduleButton.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent)))
        }
    }
    $MinutesBox.Add_KeyDown($minutesKeyDown)

    $presetAction = {
        param($sender, $e)
        $MinutesBox.Text = [string]$sender.Tag
    }
    $Preset15.Add_Click($presetAction)
    $Preset30.Add_Click($presetAction)
    $Preset60.Add_Click($presetAction)
    $Preset120.Add_Click($presetAction)

    $ScheduleButton.Add_Click({
        $value = 0
        if (-not [int]::TryParse($MinutesBox.Text.Trim(), [ref]$value) -or $value -lt 1 -or $value -gt $script:MaxMinutes) {
            [System.Windows.MessageBox]::Show($window, 'Введите целое число минут от 1 до ' + $script:MaxMinutes + '.', $script:AppTitle, 'OK', 'Warning') | Out-Null
            return
        }

        $forceClose = [bool]$ForceCheck.IsChecked
        $result = Set-ShutdownTimer -Minutes $value -ForceClose $forceClose
        if (-not $result.Ok) {
            [System.Windows.MessageBox]::Show($window, $result.Message, $script:AppTitle, 'OK', 'Warning') | Out-Null
            return
        }
        Show-ActiveView -TargetUtc $result.TargetUtc -ForceClose $result.ForceClose -GraceSeconds $result.GraceSeconds
    })

    $CancelButton.Add_Click({
        $result = Remove-ShutdownTimer
        if (-not $result.Ok) {
            [System.Windows.MessageBox]::Show($window, $result.Message, $script:AppTitle, 'OK', 'Warning') | Out-Null
            return
        }
        Show-SetupView
    })

    $window.Add_Closed({
        if ($script:CountdownTimer) {
            $script:CountdownTimer.Stop()
        }
    })

    $window.Add_Loaded({
        $RootGrid.Focus() | Out-Null
    })

    $script:CurrentBootUtc = Get-CurrentBootUtc
    $state = Get-ActiveState
    if ($state) {
        $stateForce = [bool]$state.force
        if (-not (Test-TimerTasks -ForceClose $stateForce)) {
            Write-AppLog 'ACTIVE STATE WITHOUT TASKS'
            Clear-AppState
            [void](Remove-TimerTasks)
            $state = $null
        }
    }
    if ($state) {
        $target = ConvertFrom-IsoUtc ([string]$state.targetUtc)
        $stateForce = [bool]$state.force
        $stateGrace = $script:DefaultGraceSeconds
        if ($null -ne $state.graceSeconds) {
            [void][int]::TryParse([string]$state.graceSeconds, [ref]$stateGrace)
            if ($stateGrace -lt 1) {
                $stateGrace = $script:DefaultGraceSeconds
            }
        }
        $MinutesBox.Text = [string]$state.minutes
        $ForceCheck.IsChecked = $stateForce
        if ($target) {
            Show-ActiveView -TargetUtc $target -ForceClose $stateForce -GraceSeconds $stateGrace
        } else {
            Show-SetupView
        }
    } else {
        [void](Remove-TimerTasks)
        $MinutesBox.Text = [string](Get-LastMinutes)
        $ForceCheck.IsChecked = Get-LastForce
        Show-SetupView
    }

    $window.ShowDialog() | Out-Null
} catch {
    Write-AppLog ('FATAL ' + $_.Exception.ToString())
    try {
        [System.Windows.MessageBox]::Show('Не удалось запустить таймер. Подробности в ' + $script:LogPath, $script:AppTitle, 'OK', 'Error') | Out-Null
    } catch {
    }
} finally {
    try {
        if ($script:CountdownTimer) {
            $script:CountdownTimer.Stop()
        }
    } catch {
    }
    try {
        $mutex.ReleaseMutex()
    } catch {
    }
}
