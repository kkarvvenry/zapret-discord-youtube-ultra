<#
===============================================================================
  ZAPRET ULTRA - control center on top of zapret-discord-youtube 2.0.0
  Engine: bin\winws2.exe + lua\zapret-antidpi.lua (WinDivert)
  Features: strategy installer with backup, live target probes, autopilot,
            self-healing watchdog, diagnostics, Happ/xray coexistence, rollback.
  Run elevated: powershell -NoProfile -ExecutionPolicy Bypass -File zapret-ultra.ps1 menu
===============================================================================
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('status', 'probe', 'autopilot', 'install', 'watchdog', 'watchdog-start',
                 'watchdog-stop', 'diagnose', 'restore', 'menu', 'autostart', 'log',
                 'happ-sync-start', 'happ-sync-stop', 'happ-sync-restore',
                 'happ-filter-apply', 'heal', 'setup', 'report', 'update-check', 'update')]
    [string]$Command = 'menu',
    [string]$Strategy,
    [int]$Timeout = 4,
    [int]$Retries = 1,
    [int]$MaxStrategies = 8,
    [int]$IntervalSec = 30,
    [int]$ProbeEvery = 4,
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$Hidden,
    [switch]$NoColor
)

$ErrorActionPreference = 'Stop'

# Consistent UTF-8 output on any locale / console
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------------------
# Paths and globals
# ---------------------------------------------------------------------------
$UltraDir    = $PSScriptRoot
$Root        = Split-Path -Parent $UltraDir
$BinDir      = Join-Path $Root 'bin'
$ListsDir    = Join-Path $Root 'lists'
$LuaDir      = Join-Path $Root 'lua'
$UtilsDir    = Join-Path $Root 'utils'
$ServiceBat  = Join-Path $Root 'service.bat'
$ExePath     = Join-Path $BinDir 'winws2.exe'
$TargetsFile = Join-Path $UtilsDir 'targets.txt'
$VersionFile = Join-Path $Root 'VERSION'
$StateFile   = Join-Path $UltraDir 'state.json'
$LogFile     = Join-Path $UltraDir 'ultra.log'
$DiagFile    = Join-Path $UltraDir 'diagnostics.txt'
$PidFile     = Join-Path $UltraDir 'watchdog.pid'
$BackupDir   = Join-Path $UltraDir 'backup'
$HappLog     = Join-Path $UtilsDir 'happ-zapret-sync.log'
$HappWfFile  = Join-Path $ListsDir 'windivert-happ-exclude.wf'
$ServiceName = 'zapret'
$RegValue    = 'zapret-discord-youtube'
$RegPath     = "HKLM\System\CurrentControlSet\Services\$ServiceName"

foreach ($dir in @($UltraDir, $BackupDir)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
}

$script:Hidden = [bool]$Hidden
$script:NoColor = [bool]$NoColor
$TimeoutSec = $Timeout

# ---------------------------------------------------------------------------
# Logging / console helpers
# ---------------------------------------------------------------------------
function Write-UltraLog {
    param([string]$Message)
    try {
        if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 1048576)) {
            Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force -ErrorAction SilentlyContinue
        }
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

function Read-MenuLine([string]$Prompt) {
    # Read-Host ignores redirected stdin and hangs waiting for the console
    # device; fall back to Console.ReadLine when input is redirected (pipes/tests).
    if ([Console]::IsInputRedirected) {
        [Console]::Write($Prompt)
        return [Console]::ReadLine()
    }
    return (Read-Host $Prompt)
}

function Write-UltraEvent {
    param([string]$Message, [string]$Type = 'Information', [int]$EventId = 1000)
    try {
        if ([System.Diagnostics.EventLog]::SourceExists('ZapretUltra')) {
            Write-EventLog -LogName Application -Source 'ZapretUltra' -EntryType $Type -EventId $EventId -Message $Message
        }
    } catch { }
}

function Out-Console {
    param([string]$Text, [string]$Color = 'Gray')
    if ($script:Hidden) { return }
    if ($script:NoColor) { Write-Output $Text } else { Write-Host $Text -ForegroundColor $Color }
}
function Info([string]$t) { Out-Console $t 'Cyan';    Write-UltraLog $t }
function Ok([string]$t)   { Out-Console $t 'Green';   Write-UltraLog $t }
function Warn([string]$t) { Out-Console $t 'Yellow';  Write-UltraLog "[WARN] $t" }
function Err([string]$t)  { Out-Console $t 'Red';     Write-UltraLog "[ERROR] $t" }

function Enter-UltraLock {
    $lock = Join-Path $UltraDir '.ultra-lock'
    for ($i = 0; $i -lt 30; $i++) {
        if (-not (Test-Path -LiteralPath $lock)) { break }
        $age = ((Get-Date) - (Get-Item -LiteralPath $lock).LastWriteTime).TotalSeconds
        if ($age -gt 180) { Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue; break }
        Start-Sleep -Milliseconds 500
    }
    Set-Content -LiteralPath $lock -Value "$PID $(Get-Date -Format o)" -Encoding ASCII
}
function Exit-UltraLock {
    Remove-Item -LiteralPath (Join-Path $UltraDir '.ultra-lock') -Force -ErrorAction SilentlyContinue
}

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Err 'Нужны права администратора. Перезапускаю с повышением прав...'
        $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Command', $Command)
        if ($Strategy) { $argsList += @('-Strategy', "`"$Strategy`"") }
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argsList -Verb RunAs
        exit 1
    }
}

# ---------------------------------------------------------------------------
# State helpers
# ---------------------------------------------------------------------------
function Get-State {
    if (Test-Path -LiteralPath $StateFile) {
        try { return (Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}
function Save-State {
    param($Data)
    $Data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

function Get-StrategyList {
    $files = Get-ChildItem -LiteralPath $Root -Filter '*.bat' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike 'service*' }
    # Priority: custom ULTRA strategies first, then newest ALT, FAKE TLS AUTO, EXP, base
    $rank = {
        param($f)
        $n = $f.Name
        if ($n -like 'ULTRA (Adaptive)*') { return 0 }
        if ($n -like 'ULTRA (Max)*')      { return 1 }
        if ($n -like '*ALT1*')            { return 10 + ([int]($n -replace '\D', '')) }
        if ($n -like '*FAKE TLS AUTO*')   { return 40 }
        if ($n -like '*EXP*')             { return 45 }
        if ($n -like '*ALT*')             { return 50 }
        if ($n -like '*SIMPLE FAKE*')     { return 60 }
        return 100
    }
    return @($files | Sort-Object -Property $rank, Name)
}

function Resolve-Strategy {
    param([string]$Name)
    if (-not $Name) { return $null }
    $clean = $Name -replace '\.bat$', ''
    $candidates = @(Get-ChildItem -LiteralPath $Root -Filter '*.bat' -File |
        Where-Object { $_.BaseName -ieq $clean -or $_.Name -ieq $Name })
    if ($candidates.Count -eq 0) {
        $candidates = @(Get-ChildItem -LiteralPath $Root -Filter '*.bat' -File |
            Where-Object { $_.BaseName -like "*$clean*" -and $_.Name -notlike 'service*' })
    }
    if ($candidates.Count -eq 0) { throw "Стратегия '$Name' не найдена в $Root" }
    return $candidates[0]
}

function Get-DefaultStrategy {
    # Portable default: 'general (ALT)' when present, else stock 'general',
    # else the first available strategy. Never hardcode names that may be
    # absent in another build of the package.
    $list = @(Get-StrategyList)
    if ($list.Count -eq 0) { throw 'В папке нет ни одной стратегии (*.bat)' }
    foreach ($name in @('general (ALT)', 'general')) {
        $hit = $list | Where-Object { $_.BaseName -eq $name } | Select-Object -First 1
        if ($hit) { return $hit.BaseName }
    }
    return $list[0].BaseName
}

function Get-ZapretStatus {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    $wd  = Get-Service -Name 'WinDivert' -ErrorAction SilentlyContinue
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='winws2.exe' OR Name='winws.exe'" -ErrorAction SilentlyContinue)
    $strategy = ''
    try {
        $strategy = (reg query $RegPath /v $RegValue 2>$null | Select-String -Pattern 'REG_SZ\s+(.+)$').Matches[0].Groups[1].Value
    } catch { }
    $binPath = ''
    try {
        $svcObj = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
        if ($svcObj -and $svcObj.PathName) { $binPath = ($svcObj.PathName + '').Trim() }
    } catch { }
    if (-not $binPath) {
        try {
            $qc = & sc.exe qc $ServiceName 2>$null | Out-String
            if ($qc -match '(?m)^\s*BINARY_PATH_NAME\s*:\s*(.+)$') { $binPath = $Matches[1].Trim() }
        } catch { }
    }
    $happ = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*happ-zapret-sync.ps1*' })
    $ultraHappPid = Get-Content -LiteralPath $HappPidFile -ErrorAction SilentlyContinue
    $ultraHapp = $false
    if ($ultraHappPid) { $ultraHapp = [bool](Get-Process -Id ([int]$ultraHappPid) -ErrorAction SilentlyContinue) }
    return [PSCustomObject]@{
        ServiceStatus = if ($svc) { $svc.Status.ToString() } else { 'NOT_INSTALLED' }
        WinDivert     = if ($wd)  { $wd.Status.ToString() }  else { 'NOT_INSTALLED' }
        WinwsCount    = $procs.Count
        WinwsPids     = ($procs | ForEach-Object { $_.ProcessId }) -join ','
        Strategy      = $strategy
        BinPath       = $binPath
        HappSync      = ($happ.Count -gt 0)
        UltraHappSync = $ultraHapp
        Healthy       = ($svc -and $svc.Status -eq 'Running' -and $procs.Count -ge 1)
    }
}

function Backup-ServiceConfig {
    param([string]$Reason)
    $st = Get-ZapretStatus
    $snapshot = [PSCustomObject]@{
        Timestamp   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Reason      = $Reason
        BinPath     = $st.BinPath
        Strategy    = $st.Strategy
        ServiceName = $ServiceName
        RegPath     = $RegPath
        RegValue    = $RegValue
    }
    $original = Join-Path $BackupDir 'original-service.json'
    if (-not (Test-Path -LiteralPath $original)) {
        $snapshot | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $original -Encoding UTF8
        Info "Сохранён исходный конфиг сервиса -> $original"
    }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $snapshot | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $BackupDir "service-$stamp.json") -Encoding UTF8
    # Keep only the newest 20 snapshots: a watchdog rotation storm once
    # created hundreds of these files within days.
    $snaps = @(Get-ChildItem -LiteralPath $BackupDir -Filter 'service-*.json' -File |
        Sort-Object LastWriteTime -Descending)
    if ($snaps.Count -gt 20) {
        $snaps | Select-Object -Skip 20 | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    return $snapshot
}

# ---------------------------------------------------------------------------
# Strategy environment + .bat argument parsing (parity with stock service.bat)
# ---------------------------------------------------------------------------
function Get-ServiceEnv {
    $cmdLine = 'chcp 65001 >nul & call "' + $ServiceBat + '" load_game_filter >nul 2>&1 & call "' +
               $ServiceBat + '" load_youtube_ws >nul 2>&1 & call "' + $ServiceBat +
               '" load_user_lists >nul 2>&1 & echo __ULTRA_ENV__ & set GameFilter & set YoutubeWS'
    $out = @(& cmd.exe /c $cmdLine 2>$null)
    $map = @{}
    $started = $false
    foreach ($line in $out) {
        if ($line -eq '__ULTRA_ENV__') { $started = $true; continue }
        if ($started -and $line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $map[$Matches[1]] = $Matches[2]
        }
    }
    if (-not $map.ContainsKey('GameFilterTCP')) { $map['GameFilterTCP'] = '12' }
    if (-not $map.ContainsKey('GameFilterUDP')) { $map['GameFilterUDP'] = '12' }
    if (-not $map.ContainsKey('GameFilter'))    { $map['GameFilter']    = '12' }
    if (-not $map.ContainsKey('YoutubeWSOptions')) { $map['YoutubeWSOptions'] = '' }
    if (-not $map.ContainsKey('YoutubeWSProfile')) { $map['YoutubeWSProfile'] = '' }
    return $map
}

function Parse-StrategyArgs {
    param([string]$StrategyPath, [hashtable]$EnvMap)
    $lines = @(Get-Content -LiteralPath $StrategyPath)
    $collecting = $false
    $sb = New-Object System.Text.StringBuilder
    foreach ($raw in $lines) {
        $line = $raw
        if (-not $collecting) {
            if ($line -match '(?i)^start\s+.*winws2?\.exe') {
                $line = [regex]::Replace($line, '(?i)^.*?winws2?\.exe"?', '', 1)
                $collecting = $true
            } else { continue }
        }
        $trimmed = $line.TrimEnd()
        $cont = $trimmed.EndsWith('^')
        if ($cont) { $trimmed = $trimmed.Substring(0, $trimmed.Length - 1) }
        elseif ($trimmed.Length -eq 0) { continue }
        [void]$sb.Append(' ').Append($trimmed.Trim())
        if (-not $cont) { break }
    }
    if (-not $collecting) { throw "Не удалось найти команду winws2.exe в '$StrategyPath'" }
    $args = $sb.ToString().Trim()
    $args = $args.Replace('%BIN%', '.\').Replace('%LISTS%', '..\lists\').Replace('%LUA%', '..\lua\')
    $args = $args.Replace('%GameFilterTCP%', [string]$EnvMap['GameFilterTCP'])
    $args = $args.Replace('%GameFilterUDP%', [string]$EnvMap['GameFilterUDP'])
    $args = $args.Replace('%GameFilter%',    [string]$EnvMap['GameFilter'])
    $args = $args.Replace('%YoutubeWSOptions%', [string]$EnvMap['YoutubeWSOptions'])
    $args = $args.Replace('%YoutubeWSProfile%', [string]$EnvMap['YoutubeWSProfile'])
    if ($args -match '%[A-Za-z_]+%') { Warn "Неразрешённые переменные в аргументах: $($Matches[0])" }
    return $args
}

function Invoke-CmdScript {
    param([string]$ScriptText, [string]$Label)
    $tmp = Join-Path $env:TEMP ('ultra-' + [guid]::NewGuid().ToString('N') + '.bat')
    [IO.File]::WriteAllText($tmp, $ScriptText, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $out = & cmd.exe /c "`"$tmp`"" 2>&1 | Out-String
        Write-UltraLog ("$Label`r`n" + $out.Trim())
        return $out
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Install-Strategy {
    param([string]$StrategyName, [switch]$Quiet)
    $file = Resolve-Strategy $StrategyName
    if (-not $file) { throw "Стратегия '$StrategyName' не найдена" }
    if (-not (Test-Path -LiteralPath $ExePath)) { throw "Не найден $ExePath" }

    Enter-UltraLock
    try {
    Backup-ServiceConfig -Reason "install:$($file.BaseName)" | Out-Null
    $envMap = Get-ServiceEnv
    $argsLine = Parse-StrategyArgs -StrategyPath $file.FullName -EnvMap $envMap
    $happArg = ''
    if (Test-Path -LiteralPath $HappWfFile) {
        # Exclude Happ/xray node IPs at the WinDivert filter level (packets are
        # never diverted, so a restart cannot break active VPN TLS sessions).
        $happArg = ' --wf-raw-filter=@"..\lists\windivert-happ-exclude.wf"'
    } else {
        Warn 'Нет lists\windivert-happ-exclude.wf — трафик Happ не защищён на уровне WinDivert!'
    }
    $binPath = '"' + $ExePath + '" --chdir ' + $argsLine + $happArg
    $escapedBinPath = $binPath.Replace('"', '\"')

    # Ensure TCP timestamps enabled (needed by fakedsplit / tcp_ts)
    & netsh.exe interface tcp set global timestamps=enabled > $null 2>&1

    $created = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $bat = @(
            '@echo off',
            'chcp 65001 >nul',
            'sc stop zapret >nul 2>&1',
            'sc delete zapret >nul 2>&1',
            'ping -n 3 127.0.0.1 >nul',
            ('sc create zapret binPath= "' + $escapedBinPath + '" DisplayName= "zapret" start= auto'),
            'sc description zapret "Zapret ULTRA DPI bypass software"',
            'sc start zapret'
        ) -join "`r`n"
        $out = Invoke-CmdScript -ScriptText $bat -Label "install $($file.BaseName) attempt $attempt"
        if ($out -match 'CreateService SUCCESS') { $created = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $created) {
        Err 'Не удалось создать службу zapret (см. ultra\ultra.log)'
        return $false
    }

    & reg.exe add $RegPath /v $RegValue /t REG_SZ /d "$($file.BaseName)" /f > $null 2>&1

    # Wait for winws2 to come up
    $ready = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 600
        $st = Get-ZapretStatus
        if ($st.Healthy -and $st.Strategy -eq $file.BaseName) { $ready = $true; break }
    }
    if (-not $ready) {
        Err "Стратегия '$($file.BaseName)' не поднялась. Проверьте ultra\ultra.log"
        return $false
    }
    if (-not $Quiet) { Ok "Установлена стратегия: $($file.BaseName)" }
    Write-UltraLog "Installed strategy: $($file.BaseName)"
    return $true
    } finally { Exit-UltraLock }
}

# ---------------------------------------------------------------------------
# Target probing via curl.exe (same transport as stock test zapret.ps1)
# ---------------------------------------------------------------------------
function Get-Targets {
    $targets = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $TargetsFile) {
        foreach ($line in (Get-Content -LiteralPath $TargetsFile)) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*"https?://([^"]+)"') {
                $targets.Add([PSCustomObject]@{ Name = $Matches[1]; Host = $Matches[2] })
            }
        }
    }
    if ($targets.Count -eq 0) {
        @(
            @{ Name='DiscordMain'; Host='discord.com' },
            @{ Name='DiscordGateway'; Host='gateway.discord.gg' },
            @{ Name='DiscordCDN'; Host='cdn.discordapp.com' },
            @{ Name='YouTubeWeb'; Host='www.youtube.com' },
            @{ Name='YouTubeShort'; Host='youtu.be' },
            @{ Name='YouTubeImage'; Host='i.ytimg.com' },
            @{ Name='YouTubeVideoRedirect'; Host='redirector.googlevideo.com' },
            @{ Name='GoogleMain'; Host='www.google.com' }
        ) | ForEach-Object { $targets.Add([PSCustomObject]$_) }
    }
    return $targets.ToArray()
}

$CoreTargetNames = @('DiscordMain', 'DiscordGateway', 'DiscordCDN', 'YouTubeWeb',
                     'YouTubeShort', 'YouTubeImage', 'YouTubeVideoRedirect', 'GoogleMain')
$WatchTargetNames = @('DiscordMain', 'DiscordGateway', 'YouTubeWeb')

function Test-OneTarget {
    param([object]$Target, [int]$TimeoutSec, [int]$Retries)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:WINDIR 'System32\curl.exe'
    if (-not (Test-Path -LiteralPath $psi.FileName)) { $psi.FileName = 'curl.exe' }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $connectTimeout = [Math]::Min(2, $TimeoutSec)
    $best = $null
    for ($i = 0; $i -le $Retries; $i++) {
        $psi.Arguments = '-q --noproxy * -I -s -m ' + $TimeoutSec + ' --connect-timeout ' +
                         $connectTimeout + ' -o NUL -w "%{http_code} %{time_total}" https://' + $Target.Host
        $p = [System.Diagnostics.Process]::Start($psi)
        $exited = $p.WaitForExit(($TimeoutSec + 3) * 1000)
        if (-not $exited) {
            try { $p.Kill() } catch { }
            $p.WaitForExit(1000) | Out-Null
        }
        $stdout = if ($exited) { $p.StandardOutput.ReadToEnd().Trim() } else { '' }
        $stderr = if ($exited) { $p.StandardError.ReadToEnd().Trim() } else { 'timeout' }
        $exitCode = if ($exited) { $p.ExitCode } else { -1 }
        $code = '000'
        $ms = -1
        if ($stdout -match '^(\d{3})\s+([\d\.]+)$') {
            $code = $Matches[1]; $ms = [int]([double]$Matches[2] * 1000)
        }
        $ok = ($exited -and $exitCode -eq 0 -and $code -match '^[1-4]\d\d$')
        $res = [PSCustomObject]@{
            Name = $Target.Name
            Host = $Target.Host
            Ok   = $ok
            Code = $code
            Ms   = $ms
            Exit = $exitCode
            Note = if ($ok) { '' } else { ($stderr -split "`r?`n" | Select-Object -First 1) }
        }
        if ($ok) { return $res }   # fast success
        if (-not $best -or $res.Ms -gt $best.Ms) { $best = $res }
    }
    return $best
}

function Invoke-Probe {
    param([string[]]$Names, [int]$TimeoutSec = 4, [int]$Retries = 1, [switch]$Quiet)
    $all = Get-Targets
    if ($Names -and $Names.Count -gt 0) { $all = @($all | Where-Object { $Names -contains $_.Name }) }
    if ($all.Count -eq 0) { throw 'Нет целей для проверки' }
    $results = @()
    foreach ($t in $all) {
        $results += Test-OneTarget -Target $t -TimeoutSec $TimeoutSec -Retries $Retries
    }
    $passed = @($results | Where-Object { $_.Ok })
    $avg = if ($passed.Count -gt 0) { [int](($passed | Measure-Object -Property Ms -Average).Average) } else { -1 }
    $summary = [PSCustomObject]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Passed    = $passed.Count
        Total     = $results.Count
        AvgMs     = $avg
        Score     = [Math]::Round(100.0 * $passed.Count / $results.Count, 1)
        Results   = $results
    }
    if (-not $Quiet) {
        foreach ($r in $results) {
            $tag = if ($r.Ok) { 'OK  ' } else { 'FAIL' }
            $col = if ($r.Ok) { 'Green' } else { 'Red' }
            $detail = if ($r.Ok) { ('{0,5} ms (HTTP {1})' -f $r.Ms, $r.Code) }
                      else { ('exit={0} http={1} {2}' -f $r.Exit, $r.Code, $r.Note) }
            Out-Console ('  [{0}] {1,-22} {2}' -f $tag, $r.Name, $detail) $col
        }
        $color = if ($summary.Score -ge 100) { 'Green' } elseif ($summary.Score -ge 50) { 'Yellow' } else { 'Red' }
        Out-Console ('Итог: {0}/{1} ({2}%), средний отклик {3} ms' -f $summary.Passed, $summary.Total, $summary.Score, $summary.AvgMs) $color
    }
    Write-UltraLog ("Probe: {0}/{1} ({2}%), avg={3}ms" -f $summary.Passed, $summary.Total, $summary.Score, $summary.AvgMs)
    return $summary
}

# ---------------------------------------------------------------------------
# Autopilot: try strategies, rank by real target reachability + latency
# ---------------------------------------------------------------------------
function Invoke-Autopilot {
    $all = @(Get-StrategyList)
    if ($all.Count -eq 0) { throw 'Стратегии не найдены' }
    $current = (Get-ZapretStatus).Strategy
    $candidates = @()
    if ($current) {
        $cur = $all | Where-Object { $_.BaseName -ieq $current } | Select-Object -First 1
        if ($cur) { $candidates += $cur }
    }
    foreach ($f in $all) { if ($candidates.BaseName -notcontains $f.BaseName) { $candidates += $f } }
    $candidates = @($candidates | Select-Object -First $MaxStrategies)

    if (Test-VpnTunActive) {
        Warn 'VPN TUN активен: WinDivert исключает его ifIdx, поэтому зонд измеряет VPN, а не стратегию. Для честного автопилота отключите VPN.'
    }
    Info "Автопилот: проверяем $($candidates.Count) стратегий по $($CoreTargetNames.Count) целям..."
    $records = New-Object System.Collections.Generic.List[object]
    $idx = 0
    foreach ($f in $candidates) {
        $idx++
        $isCurrent = ($current -ieq $f.BaseName)
        if (-not $isCurrent) {
            Out-Console ("[{0}/{1}] Устанавливаю: {2}" -f $idx, $candidates.Count, $f.BaseName) 'Cyan'
            if (-not (Install-Strategy -StrategyName $f.BaseName -Quiet)) { continue }
            Start-Sleep -Seconds 2
        } else {
            Out-Console ("[{0}/{1}] Текущая: {2}" -f $idx, $candidates.Count, $f.BaseName) 'Cyan'
        }
        $probe = Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries $Retries -Quiet
        $rec = [PSCustomObject]@{
            Strategy   = $f.BaseName
            Passed     = $probe.Passed
            Total      = $probe.Total
            Score      = $probe.Score
            AvgMs      = $probe.AvgMs
            CheckedAt  = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }
        $records.Add($rec)
        Out-Console ('       -> {0}/{1} ({2}%), {3} ms' -f $rec.Passed, $rec.Total, $rec.Score, $rec.AvgMs) `
                    $(if ($rec.Score -ge 100) { 'Green' } elseif ($rec.Score -ge 50) { 'Yellow' } else { 'Red' })
    }
    if ($records.Count -eq 0) { Err 'Ни одна стратегия не была проверена'; return $null }

    $ranked = @($records | Sort-Object -Property @{Expression='Passed';Descending=$true},
                                                 @{Expression='AvgMs';Descending=$false})
    # Re-verify top 2 to filter out a random single-run failure
    $finalists = @($ranked | Select-Object -First 2)
    if ($finalists.Count -gt 1 -and $finalists[0].Passed -eq $finalists[1].Passed) {
        Info 'Перепроверка финалистов...'
        foreach ($fin in $finalists) {
            if (-not (Install-Strategy -StrategyName $fin.Strategy -Quiet)) { continue }
            Start-Sleep -Seconds 2
            $p2 = Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
            $fin.Score = $p2.Score; $fin.Passed = $p2.Passed; $fin.AvgMs = $p2.AvgMs
            $fin.CheckedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        }
        $ranked = @($records | Sort-Object -Property @{Expression='Passed';Descending=$true},
                                                     @{Expression='AvgMs';Descending=$false})
    }

    $winner = $null
    foreach ($cand in $ranked) {
        if (Install-Strategy -StrategyName $cand.Strategy -Quiet) { $winner = $cand; break }
        Warn ("Не удалось установить '{0}', пробую следующую" -f $cand.Strategy)
    }
    if (-not $winner) { Err 'Не удалось установить ни одну стратегию'; return $null }
    $stateObj = [PSCustomObject]@{
        UpdatedAt       = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        CurrentStrategy = $winner.Strategy
        BestScore       = $winner.Score
        Ranking         = @($ranked | Select-Object Strategy, Passed, Total, Score, AvgMs, CheckedAt)
    }
    Save-State $stateObj
    Ok "Автопилот выбрал: $($winner.Strategy) ($($winner.Passed)/$($winner.Total), $($winner.AvgMs) ms)"
    $stateObj
}

# ---------------------------------------------------------------------------
# Watchdog: self-healing service + health rotation
# ---------------------------------------------------------------------------
function Test-BasicConnectivity {
    # Raw TCP to well-known IPs: if even this fails, the problem is the
    # network/VPN, not the desync strategy - rotating would be pointless.
    param([int]$TimeoutMs = 2000)
    foreach ($t in @(@('1.1.1.1', 443), @('8.8.8.8', 443))) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($t[0], $t[1], $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $client.Connected) { return $true }
        } catch { } finally { $client.Close() }
    }
    return $false
}

function Test-VpnTunActive {
    # When a VPN TUN is up, WinDivert excludes its ifIdx, so zapret does
    # not affect traffic through the VPN. Probe failures then mean VPN/network
    # trouble, NOT a bad desync strategy - rotating strategies would be useless.
    return (@(Get-VpnTunIndex).Count -gt 0)
}

function Get-HappRecentReload {
    if (-not (Test-Path -LiteralPath $HappLog)) { return $false }
    $item = Get-Item -LiteralPath $HappLog
    if ($item.LastWriteTime -gt (Get-Date).AddSeconds(-20) -and
        (Get-Content -LiteralPath $HappLog -Tail 6) -match 'Reloaded zapret') { return $true }
    return $false
}

function Start-Watchdog {
    $existing = Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue
    if ($existing) {
        $p = Get-Process -Id ([int]$existing) -ErrorAction SilentlyContinue
        if ($p) { Warn "Watchdog уже запущен (PID $existing)"; return }
    }
    # Keep the scheduled-task autostart pointing at this copy of the script
    $taskXml = Get-AutostartTaskXml
    if ($taskXml -and $taskXml.IndexOf($PSCommandPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        Set-Autostart -Mode (Get-AutostartMode) | Out-Null
        Info 'Автозапуск обновлён под текущий путь'
    }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath +
               '" -Command watchdog -Hidden -IntervalSec ' + $IntervalSec + ' -ProbeEvery ' + $ProbeEvery
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $PidFile -Value $p.Id -Encoding ASCII
    Ok "Watchdog запущен (PID $($p.Id)), интервал $IntervalSec с"
    Write-UltraLog "Watchdog started pid=$($p.Id)"
}

function Stop-Watchdog {
    $existing = Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue
    if ($existing) {
        $p = Get-Process -Id ([int]$existing) -ErrorAction SilentlyContinue
        if ($p) {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            Ok "Watchdog остановлен (PID $existing)"
            Write-UltraLog "Watchdog stopped pid=$existing"
        } else { Info 'Watchdog не был запущен' }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    } else { Info 'Watchdog не был запущен' }
}

function Run-WatchdogLoop {
    Assert-Admin
    $existing = Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue
    if ($existing -and [int]$existing -ne $PID -and
        (Get-Process -Id ([int]$existing) -ErrorAction SilentlyContinue)) {
        Info "Watchdog уже запущен (PID $existing) - выхожу"
        return
    }
    Set-Content -LiteralPath $PidFile -Value $PID -Encoding ASCII
    Info "Watchdog стартовал (PID $PID), interval=${IntervalSec}s, probeEvery=${ProbeEvery}"
    $cycle = 0
    $consecutiveFails = 0
    $lastRotationFail = [datetime]::MinValue
    $lastUnhealthyRotation = [datetime]::MinValue
    $lastTunStartAttempt = [datetime]::MinValue
    $lastBinFix = [datetime]::MinValue
    $restartTimes = New-Object System.Collections.Generic.List[datetime]
    while ($true) {
        try {
            $cycle++
            $lock = Join-Path $UltraDir '.ultra-lock'
            if ((Test-Path -LiteralPath $lock) -and
                ((Get-Date) - (Get-Item -LiteralPath $lock).LastWriteTime).TotalSeconds -lt 180) {
                Write-UltraLog ("Cycle {0} skipped: another ULTRA operation holds the lock" -f $cycle)
                Start-Sleep -Seconds $IntervalSec
                continue
            }
            # Daily update check (once per 24h)
            $updateStamp = Join-Path $UltraDir '.last-update-check'
            if (-not (Test-Path -LiteralPath $updateStamp) -or
                (Get-Item -LiteralPath $updateStamp).LastWriteTime -lt (Get-Date).AddHours(-24)) {
                try { Invoke-UpdateCheck -Quiet | Out-Null } catch { }
                Set-Content -LiteralPath $updateStamp -Value (Get-Date -Format o) -Encoding ASCII
            }
            $st = Get-ZapretStatus
            if ($st.BinPath -and $st.BinPath.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
                $lastBinFix -lt (Get-Date).AddMinutes(-10)) {
                # The service runs a winws2 from another folder (copied/moved install)
                Warn ("Служба zapret указывает на чужой путь - переустанавливаю стратегию")
                $cur = if ($st.Strategy) { $st.Strategy } else { Get-DefaultStrategy }
                Install-Strategy -StrategyName $cur -Quiet | Out-Null
                $lastBinFix = Get-Date
                $st = Get-ZapretStatus
            }
            $happReload = Get-HappRecentReload
            $tunActive = Test-VpnTunActive
            if ($tunActive) {
                try { Repair-HappSync -Quiet }
                catch { Write-UltraLog ('Happ sync repair error: ' + $_.Exception.Message) }
            }

            if (-not $st.Healthy) {
                while ($restartTimes.Count -gt 0 -and $restartTimes[0] -lt (Get-Date).AddMinutes(-5)) { $restartTimes.RemoveAt(0) }
                if ($tunActive) {
                    # Never rotate or reinstall strategies while VPN TUN is up:
                    # the VPN is excluded at WinDivert, so service issues are not
                    # caused by the desync strategy. Only try a plain start, and
                    # throttle attempts/log lines to once per 2 minutes.
                    if ($lastTunStartAttempt -le (Get-Date).AddSeconds(-120)) {
                        $lastTunStartAttempt = Get-Date
                        Warn "zapret нездоров при активном VPN TUN, пробую только запуск сервиса..."
                        & sc.exe start $ServiceName > $null 2>&1
                    }
                    $restartTimes.Add((Get-Date))
                    Start-Sleep -Seconds $IntervalSec
                    continue
                }
                if ($happReload) {
                    Warn 'Сервис перезапускается sync-скриптом Happ, пропускаю цикл'
                } else {
                    $recent = @($restartTimes | Where-Object { $_ -gt (Get-Date).AddMinutes(-5) }).Count
                    if ($recent -ge 3 -and $lastUnhealthyRotation -le (Get-Date).AddMinutes(-30)) {
                        # Cooldown: if no strategy rises at all (e.g. filter/driver
                        # problem), rotating every ~2 minutes only churns the
                        # service and floods ultra\backup with snapshots. After a
                        # rotation, wait 30 minutes before trying the next one;
                        # meanwhile the else-branch does plain restarts only.
                        Err 'Слишком много рестартов за 5 минут - пробую сменить стратегию'
                        $lastUnhealthyRotation = Get-Date
                        $restartTimes.Clear()
                        $next = Get-NextStrategy -Current $st.Strategy
                        if ($next) { Install-Strategy -StrategyName $next -Quiet | Out-Null }
                    } else {
                        Warn "zapret нездоров (service=$($st.ServiceStatus), winws=$($st.WinwsCount)), перезапускаю..."
                        if ($st.ServiceStatus -eq 'NOT_INSTALLED') {
                            $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue
                            if (-not $cur) { $cur = Get-DefaultStrategy }
                            Install-Strategy -StrategyName $cur -Quiet | Out-Null
                        } else {
                            & sc.exe start $ServiceName > $null 2>&1
                            if (-not (Get-ZapretStatus).Healthy) {
                                & sc.exe stop $ServiceName > $null 2>&1
                                Start-Sleep -Seconds 2
                                & sc.exe start $ServiceName > $null 2>&1
                            }
                        }
                        $restartTimes.Add((Get-Date))
                    }
                }
            } elseif (($cycle % $ProbeEvery) -eq 0 -and -not $happReload) {
                if ($tunActive) {
                    Write-UltraLog ("Heartbeat cycle={0} strategy={1} healthy=True happTun=True happSync={2} (WinDivert excluded, probe/rotation skipped)" -f $cycle, $st.Strategy, $st.UltraHappSync)
                    Start-Sleep -Seconds $IntervalSec
                    continue
                }
                $probe = Invoke-Probe -Names $WatchTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
                if ($probe.Score -lt 100) {
                    $consecutiveFails++
                    Warn "Проверка каналов не прошла ($($probe.Passed)/$($probe.Total)), серия $consecutiveFails"
                    if ($consecutiveFails -ge 2) {
                        if (-not (Test-BasicConnectivity)) {
                            Warn 'Нет базового интернета (1.1.1.1:443 недоступен) - стратегии не трогаю'
                            $consecutiveFails = 0
                        } elseif ($lastRotationFail -gt (Get-Date).AddMinutes(-10)) {
                            Write-UltraLog 'Смена стратегии на паузе: прошлая попытка не помогла'
                            $consecutiveFails = 0
                        } else {
                            $next = Get-NextStrategy -Current $st.Strategy
                            if ($next) {
                                Warn "Переключаюсь на стратегию: $next"
                                if (Install-Strategy -StrategyName $next -Quiet) {
                                    Start-Sleep -Seconds 2
                                    $p2 = Invoke-Probe -Names $WatchTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
                                    if ($p2.Score -gt $probe.Score) {
                                        $state = Get-State
                                        if ($state) { $state.CurrentStrategy = $next; Save-State $state }
                                        Ok "Смена стратегии помогла: $next ($($p2.Passed)/$($p2.Total))"
                                        Write-UltraEvent ("Watchdog: смена стратегии помогла: $next ($($p2.Passed)/$($p2.Total))") 'Warning'
                                        $consecutiveFails = 0
                                    } else {
                                        Warn "Новая стратегия не лучше, откатываюсь к $($st.Strategy)"
                                        Write-UltraEvent ("Watchdog: стратегия $next не лучше, откат к $($st.Strategy)") 'Warning'
                                        Install-Strategy -StrategyName $st.Strategy -Quiet | Out-Null
                                        $lastRotationFail = Get-Date
                                        $consecutiveFails = 0
                                    }
                                }
                            }
                        }
                    }
                } else {
                    if ($consecutiveFails -gt 0) { Ok 'Каналы восстановлены' }
                    $consecutiveFails = 0
                }
            } else {
                Write-UltraLog ("Heartbeat cycle={0} strategy={1} healthy=True happSync={2}" -f $cycle, $st.Strategy, $st.UltraHappSync)
            }
        } catch {
            Err ("Watchdog exception: " + $_.Exception.Message)
        }
        Start-Sleep -Seconds $IntervalSec
    }
}

function Get-NextStrategy {
    param([string]$Current)
    $ranked = @()
    $state = Get-State
    if ($state -and $state.Ranking) { $ranked = @($state.Ranking | ForEach-Object { $_.Strategy }) }
    $all = @(Get-StrategyList | ForEach-Object { $_.BaseName })
    $ordered = @()
    foreach ($n in ($ranked + $all)) { if ($ordered -notcontains $n) { $ordered += $n } }
    $idx = [Array]::IndexOf($ordered, $Current)
    if ($idx -lt 0 -or $idx -ge ($ordered.Count - 1)) { return $ordered[0] }
    return $ordered[$idx + 1]
}

# ---------------------------------------------------------------------------
# Autostart: scheduled task with highest privileges (HKCU Run cannot elevate)
# ---------------------------------------------------------------------------
$RunKey   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName  = 'ZapretUltraWatchdog'
$TaskName = 'ZapretUltraWatchdog'

function Get-AutostartTaskXml {
    $xml = & schtasks.exe /Query /TN $TaskName /XML 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($xml | Out-String)
}

function Get-AutostartMode {
    $xml = Get-AutostartTaskXml
    if (-not $xml) { return $null }
    if ($xml -match '<BootTrigger') { return 'system' }
    return 'on'
}

function Set-Autostart {
    param([ValidateSet('on','off','status','system')][string]$Mode = 'status')
    $legacy = (Get-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue).$RunName
    if ($Mode -in @('on','system')) {
        $esc = { param($s) [Security.SecurityElement]::Escape($s) }
        $argLine = & $esc ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '" -Command watchdog -Hidden')
        if ($Mode -eq 'system') {
            # SYSTEM at boot: watchdog works even before login
            $trigger   = '<BootTrigger><Enabled>true</Enabled></BootTrigger>'
            $principal = '<Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal>'
        } else {
            $userId    = & $esc "$env:USERDOMAIN\$env:USERNAME"
            $trigger   = '<LogonTrigger><Enabled>true</Enabled></LogonTrigger>'
            $principal = '<Principal id="Author"><UserId>' + $userId + '</UserId><LogonType>InteractiveToken</LogonType><RunLevel>HighestAvailable</RunLevel></Principal>'
        }
        $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers>$trigger</Triggers>
  <Principals>$principal</Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Hidden>true</Hidden>
  </Settings>
  <Actions Context="Author"><Exec><Command>powershell.exe</Command><Arguments>$argLine</Arguments></Exec></Actions>
</Task>
"@
        $tmp = Join-Path $env:TEMP ('zapret-task-' + [guid]::NewGuid().ToString('N') + '.xml')
        [IO.File]::WriteAllText($tmp, $taskXml, [Text.Encoding]::Unicode)
        try { & schtasks.exe /Create /F /TN $TaskName /XML $tmp > $null 2>&1 } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        if ($LASTEXITCODE -ne 0) { Err 'Не удалось создать задачу автозапуска'; return }
        if ($legacy) { Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue }
        Ok ('Автозапуск включён (' + $(if ($Mode -eq 'system') { 'SYSTEM, при загрузке' } else { 'при входе, права администратора' }) + ')')
        return
    }
    switch ($Mode) {
        'off' {
            & schtasks.exe /Delete /F /TN $TaskName > $null 2>&1
            if ($legacy) { Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue }
            Ok 'Автозапуск выключен'
        }
        'status' {
            $autoMode = Get-AutostartMode
            if ($autoMode -eq 'system') { Info 'Автозапуск: ВКЛЮЧЁН (SYSTEM, при загрузке)' }
            elseif ($autoMode) { Info 'Автозапуск: ВКЛЮЧЁН (при входе пользователя)' }
            elseif ($legacy) { Info 'Автозапуск: старый Run-ключ без прав админа - включи заново' }
            else { Info 'Автозапуск: ВЫКЛЮЧЕН' }
        }
    }
}

# ---------------------------------------------------------------------------
# Diagnostics
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Support bundle: everything needed to debug a problem, in one zip
# ---------------------------------------------------------------------------
function Invoke-Report {
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $work = Join-Path $env:TEMP ('zapret-report-' + $stamp)
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        $st = Get-ZapretStatus
        $statusText = @(
            '=== ZAPRET ULTRA STATUS SNAPSHOT ===',
            ('Time      : ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')),
            ('Version   : ' + (Get-LocalVersion)),
            ('Path      : ' + $Root),
            ('OS        : ' + [Environment]::OSVersion.VersionString + ' ' + $env:PROCESSOR_ARCHITECTURE),
            ('PS        : ' + $PSVersionTable.PSVersion),
            ('Service   : ' + $st.ServiceStatus),
            ('WinDivert : ' + $st.WinDivert),
            ('winws2    : ' + $st.WinwsCount + ' (' + $st.WinwsPids + ')'),
            ('Strategy  : ' + $st.Strategy),
            ('BinPath   : ' + $st.BinPath),
            ('Happ sync : ' + $(if (Test-HappSyncAlive) { 'ULTRA pid ' + (Get-Content $HappPidFile) } elseif ($st.HappSync) { 'legacy' } else { 'off' })),
            ('VPN TUN  : ' + $(if (@(Get-VpnTunIndex).Count) { @(Get-VpnTunIndex) -join ',' } else { 'not active' })),
            ('Happ wf   : ' + $(if (@(Get-HappWfIndex).Count) { @(Get-HappWfIndex) -join ',' } else { '(none)' })),
            ('Watchdog  : ' + $(if (Test-Path $PidFile) { 'pid ' + (Get-Content $PidFile) } else { 'off' })),
            ('Autostart : ' + $(if (Get-AutostartTaskXml) { Get-AutostartMode } else { 'off' }))
        )
        $statusText | Set-Content -LiteralPath (Join-Path $work 'status.txt') -Encoding UTF8

        & sc.exe qc $ServiceName 2>&1 | Out-File -LiteralPath (Join-Path $work 'service-config.txt') -Encoding UTF8
        Get-StrategyList | ForEach-Object { $_.BaseName } | Set-Content -LiteralPath (Join-Path $work 'strategies.txt') -Encoding UTF8

        if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Tail 400 | Set-Content -LiteralPath (Join-Path $work 'ultra.log.tail') -Encoding UTF8 }
        $hsLog = Join-Path $UltraDir 'happ-sync.log'
        if (Test-Path -LiteralPath $hsLog) { Get-Content -LiteralPath $hsLog -Tail 200 | Set-Content -LiteralPath (Join-Path $work 'happ-sync.log.tail') -Encoding UTF8 }

        try { Invoke-Diagnose | Out-Null } catch { }
        if (Test-Path -LiteralPath $DiagFile) { Copy-Item -LiteralPath $DiagFile -Destination (Join-Path $work 'diagnostics.txt') -Force }

        $zipOut = Join-Path $UltraDir ('report-' + $stamp + '.zip')
        Compress-Archive -Path (Join-Path $work '*') -DestinationPath $zipOut -Force
        Ok "Пакет диагностики: $zipOut"
        return $zipOut
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# Update check against GitHub releases
# ---------------------------------------------------------------------------
function Get-LocalVersion {
    if (Test-Path -LiteralPath $VersionFile) {
        return (((Get-Content -LiteralPath $VersionFile -TotalCount 1) + '').Trim())
    }
    return 'unknown'
}

function ConvertTo-Ver {
    param([string]$Tag)
    $m = [regex]::Match($Tag, '\d+(\.\d+){1,3}')
    if ($m.Success) { try { return [version]$m.Value } catch { } }
    return $null
}

function Invoke-UpdateCheck {
    param([switch]$Quiet, [string]$Tag)
    $local = Get-LocalVersion
    $latestTag = ''
    $url = ''
    $assetUrl = ''
    try {
        $api = if ($Tag) { "https://api.github.com/repos/kkarvvenry/zapret-discord-youtube-ultra/releases/tags/$Tag" }
               else { 'https://api.github.com/repos/kkarvvenry/zapret-discord-youtube-ultra/releases/latest' }
        $rel = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent' = 'zapret-ultra' } -TimeoutSec 10
        $latestTag = $rel.tag_name
        $url = $rel.html_url
        $asset = @($rel.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1)
        if ($asset) { $assetUrl = $asset[0].browser_download_url }
    } catch {
        if (-not $Quiet) { Warn 'Не удалось проверить обновления (нет сети или лимит GitHub API)' }
        return $null
    }
    $lv = ConvertTo-Ver $local
    $rv = ConvertTo-Ver $latestTag
    $newer = [bool]($lv -and $rv -and $rv -gt $lv)
    if (-not $Quiet) {
        Info ("Текущая версия : {0}" -f $local)
        Info ("Последний релиз: {0}" -f $latestTag)
        if ($newer) { Warn ("Доступно обновление: {0}" -f $url) }
        elseif ($lv -and $rv -and $lv -gt $rv) { Ok 'Локальная сборка новее последнего релиза (dev)' }
        else { Ok 'Установлена актуальная версия' }
    }
    if ($newer) {
        Write-UltraLog ("Update available: local=$local latest=$latestTag $url")
        Write-UltraEvent ("Доступно обновление ZAPRET ULTRA: $latestTag ($url)") 'Information' 1001
    }
    return [PSCustomObject]@{ Local = $local; Latest = $latestTag; Newer = $newer; Url = $url; AssetUrl = $assetUrl }
}

function Invoke-Update {
    param([switch]$Yes, [switch]$DryRun, [string]$Tag)
    $chk = Invoke-UpdateCheck -Tag $Tag
    if (-not $chk) { return }
    if (-not $chk.Newer -and -not $Tag) { Ok 'Обновление не требуется'; return }
    if (-not $chk.AssetUrl) { Err 'В последнем релизе нет zip-архива'; return }
    if (-not $Yes) {
        $ans = Read-MenuLine ("Обновить {0} -> {1}? (Y/N) " -f $chk.Local, $chk.Latest)
        if ($ans -notmatch '^(y|Y|д|Д)') { Info 'Отменено'; return }
    }

    $tmp = Join-Path $env:TEMP ('zapret-update-' + [guid]::NewGuid().ToString('N'))
    $zip = Join-Path $env:TEMP ('zapret-update-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        Info "Скачиваю $($chk.Latest)..."
        Invoke-WebRequest -Uri $chk.AssetUrl -OutFile $zip -UseBasicParsing -TimeoutSec 120
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force

        # Release archives have files at the root; tolerate a single top folder
        $src = $tmp
        if (-not (Test-Path (Join-Path $src 'ultra\zapret-ultra.ps1'))) {
            $sub = @(Get-ChildItem -LiteralPath $tmp -Directory)
            if ($sub.Count -eq 1 -and (Test-Path (Join-Path $sub[0].FullName 'ultra\zapret-ultra.ps1'))) { $src = $sub[0].FullName }
        }
        foreach ($must in @('ultra\zapret-ultra.ps1', 'bin\winws2.exe')) {
            if (-not (Test-Path -LiteralPath (Join-Path $src $must))) { throw "Архив неполный: нет $must" }
        }

        # User data that must survive an update
        $preserve = @(
            'lists\ipset-exclude-user.txt', 'lists\ipset-exclude-user.txt.happ',
            'lists\ipset-exclude-user.txt.happ.seen', 'lists\ipset-exclude-user.txt.happ.coarse-backup',
            'lists\ipset-exclude-user.txt.manual',
            'lists\list-general-user.txt', 'lists\list-exclude-user.txt',
            'ultra\state.json', 'ultra\.happ-ifidx-applied', 'ultra\.last-update-check', 'ultra\diagnostics.txt'
        )
        $files = @(Get-ChildItem -LiteralPath $src -Recurse -File)
        if ($DryRun) {
            Info ("Dry run: в архиве {0} файлов, всё на месте. Файлы НЕ скопированы." -f $files.Count)
            return
        }
        # Stop the service first: winws2.exe locks bin\*.dll (e.g. cygwin1.dll)
        Info 'Останавливаю службу для замены файлов...'
        & sc.exe stop $ServiceName > $null 2>&1
        & sc.exe stop WinDivert > $null 2>&1
        for ($i = 0; $i -lt 20; $i++) {
            if (-not (Get-Process winws2,winws -ErrorAction SilentlyContinue)) { break }
            Start-Sleep -Milliseconds 500
        }
        # Snapshot bin: WinDivert.dll and WinDivert64.sys must stay the same version
        $binBackup = Join-Path $env:TEMP ('zapret-bin-backup-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $binBackup -Force | Out-Null
        Copy-Item -Path (Join-Path $BinDir '*') -Destination $binBackup -Force -ErrorAction SilentlyContinue
        $copied = 0; $skipped = 0
        $failed = New-Object System.Collections.Generic.List[string]
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($src.Length).TrimStart('\')
            if ($preserve -contains $rel) { $skipped++; continue }
            if ($rel -like 'ultra\backup\*') { $skipped++; continue }
            if ($f.Name -like '*.log' -or $f.Name -like '*.pid' -or $f.Name -eq '.ultra-lock') { $skipped++; continue }
            $dst = Join-Path $Root $rel
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
            try {
                Copy-Item -LiteralPath $f.FullName -Destination $dst -Force -ErrorAction Stop
                $copied++
            } catch {
                $failed.Add($rel) | Out-Null
            }
        }
        Ok ("Обновлено файлов: {0}, сохранено пользовательских: {1}" -f $copied, $skipped)
        if ($failed.Count -gt 0) { Warn ("Не удалось заменить: {0}" -f ($failed -join ', ')) }
        if (@($failed | Where-Object { $_ -like 'bin\*' }).Count -gt 0) {
            Warn 'bin занят - откатываю bin целиком, чтобы WinDivert.dll и WinDivert64.sys остались одной версии'
            Get-ChildItem -LiteralPath $binBackup -File | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $BinDir $_.Name) -Force -ErrorAction SilentlyContinue
            }
        }
        Remove-Item -LiteralPath $binBackup -Recurse -Force -ErrorAction SilentlyContinue

        # Load the new binaries and the new watchdog code
        $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue
        if (-not $cur) { $cur = Get-DefaultStrategy }
        Install-Strategy -StrategyName $cur -Quiet | Out-Null
        Stop-Watchdog; Start-Watchdog
        if (@(Get-VpnTunIndex).Count -gt 0) { Stop-UltraHappSync; Start-UltraHappSync }
        Ok "Обновление до $($chk.Latest) применено"
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

function Get-AgeDays([string]$ts) {
    try { return [int]((Get-Date) - [datetime]::Parse($ts)).TotalDays } catch { return -1 }
}

function Invoke-Diagnose {
    $lines = New-Object System.Collections.Generic.List[string]
    function Add([string]$s, [string]$tag = '') { $lines.Add(('{0} {1}' -f $tag, $s)) }

    Add '=== ZAPRET ULTRA DIAGNOSTICS ==='
    Add ('Time      : ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    Add ('Path      : ' + $Root)
    $st = Get-ZapretStatus
    Add ('Strategy  : ' + $(if ($st.Strategy) { $st.Strategy } else { '(none)' }))
    Add ('Service   : ' + $st.ServiceStatus)
    Add ('WinDivert : ' + $st.WinDivert)
    Add ('winws2    : ' + $st.WinwsCount + ' (' + $st.WinwsPids + ')')
    Add ('Happ sync : ' + $(if (Test-HappSyncAlive) { "ULTRA (pid $(Get-Content $HappPidFile))" } elseif ($st.HappSync) { 'legacy' } else { 'off' }))
    Add ('Watchdog  : ' + $(if (Test-Path $PidFile) { 'pid ' + (Get-Content $PidFile) } else { 'off' }))
    Add ''
    Add '--- Checks ---'
    Add ('BFE service          : ' + $(if ((Get-Service BFE -ErrorAction SilentlyContinue).Status -eq 'Running') { 'OK' } else { 'FAIL (required)' }))
    $proxy = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue)
    Add ('System proxy         : ' + $(if ($proxy.ProxyEnable -eq 1) { 'ENABLED ' + $proxy.ProxyServer } else { 'OK (off)' }))
    $tsOk = (& netsh.exe interface tcp show global | Out-String) -match 'timestamps\s*:\s*enabled'
    Add ('TCP timestamps       : ' + $(if ($tsOk) { 'OK' } else { 'DISABLED' }))
    Add ('WinDivert64.sys      : ' + $(if (Test-Path (Join-Path $BinDir 'WinDivert64.sys')) { 'OK' } else { 'MISSING' }))
    $missingRefs = 0
    foreach ($bat in Get-ChildItem -LiteralPath $Root -Filter '*.bat' -File | Where-Object { $_.Name -notlike 'service*' }) {
        $c = Get-Content $bat.FullName -Raw
        foreach ($m in [regex]::Matches($c, '[\\/]?([\w\.\-\(\) ]+\.(lua|txt|bin|wf))')) {
            $ref = $m.Groups[1].Value.Trim()
            if ($ref -match '^winws') { continue }
            if (-not ((Test-Path (Join-Path $LuaDir $ref)) -or (Test-Path (Join-Path $ListsDir $ref)) -or (Test-Path (Join-Path $BinDir $ref)))) { $missingRefs++ }
        }
    }
    Add ('Strategy file refs   : ' + $(if ($missingRefs -eq 0) { 'OK' } else { "$missingRefs MISSING (неполный архив?)" }))
    $hosts = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
    Add ('Hosts youtube entry  : ' + $(if ((Select-String -LiteralPath $hosts -Pattern 'youtube\.com|youtu\.be' -Quiet -ErrorAction SilentlyContinue)) { 'FOUND (may break YouTube)' } else { 'OK' }))
    Add ('Cyrillic path        : ' + $(if ($Root -match '[а-яА-ЯёЁ]') { 'YES (move to ASCII path)' } else { 'OK' }))
    Add ('OneDrive path        : ' + $(if ($env:OneDrive -and $Root.StartsWith($env:OneDrive, [StringComparison]::OrdinalIgnoreCase)) { 'YES (move)' } else { 'OK' }))
    Add ('OS / arch            : ' + [Environment]::OSVersion.VersionString + '  ' + $env:PROCESSOR_ARCHITECTURE)
    Add ('PowerShell           : ' + $PSVersionTable.PSVersion)
    Add ('Service BinPath      : ' + $(if ($st.BinPath) { $st.BinPath } else { '(none)' }))
    Add ('BinPath matches root : ' + $(if (-not $st.BinPath -or $st.BinPath.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 'OK' } else { 'MISMATCH (переустанови стратегию)' }))
    $tunI = @(Get-VpnTunIndex); $wfI = @(Get-HappWfIndex)
    Add ('VPN TUN ifIdx       : ' + $(if ($tunI.Count) { $tunI -join ',' } else { 'not active' }))
    Add ('Happ filter ifIdx    : ' + $(if ($wfI.Count) { $wfI -join ',' } else { '(none)' }))
    $taskXml = Get-AutostartTaskXml
    $autoMode = Get-AutostartMode
    Add ('Autostart task       : ' + $(if (-not $taskXml) { 'off' } else { $autoMode + ' ' + $(if ($taskXml.IndexOf($PSCommandPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 'OK (текущий путь)' } else { 'STALE (старый путь)' }) }))
    try {
        $mp = Get-MpPreference -ErrorAction Stop
        $defOk = @($mp.ExclusionPath | Where-Object { $_ -and $Root.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        Add ('Defender exclusion   : ' + $(if ($defOk) { 'OK' } else { 'MISSING (Add-MpPreference -ExclusionPath "' + $Root + '")' }))
    } catch { Add 'Defender exclusion   : (Defender недоступен)' }
    $conflicts = @()
    foreach ($n in @('GoodbyeDPI','discordfix_zapret','winws1','winws2','AdguardSvc','Killer','SmartByte')) {
        if (Get-Service -Name $n -ErrorAction SilentlyContinue) { $conflicts += $n }
    }
    Add ('Conflicting services : ' + $(if ($conflicts) { $conflicts -join ', ' } else { 'none' }))
    $vpn = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'VPN|HappService' } | ForEach-Object { $_.Name })
    Add ('VPN/Happ services    : ' + $(if ($vpn) { $vpn -join ', ' } else { 'none' }))
    Add ('curl.exe             : ' + $(if (Test-Path (Join-Path $env:WINDIR 'System32\curl.exe')) { 'OK' } else { 'MISSING' }))
    Add ''
    Add '--- Last probe / autopilot state ---'
    $state = Get-State
    if ($state) {
        $age = Get-AgeDays $state.UpdatedAt
        Add ('Updated      : ' + $state.UpdatedAt + $(if ($age -ge 7) { ' (УСТАРЕЛО ' + $age + ' дн. — запусти autopilot)' } elseif ($age -ge 1) { ' (' + $age + ' дн. назад)' } else { '' }))
        Add ('Winner       : ' + $state.CurrentStrategy + ' (' + $state.BestScore + '%)')
        foreach ($r in @($state.Ranking)) { Add ('  {0,-32} {1}/{2} {3,5}% {4,6}ms' -f $r.Strategy, $r.Passed, $r.Total, $r.Score, $r.AvgMs) }
    } else { Add '(autopilot not run yet)' }
    Add ''
    Add '--- Live probe (core targets) ---'
    $probe = Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
    foreach ($r in @($probe.Results)) {
        Add ('  {0,-22} {1,-6} {2,6} ms  http={3} exit={4}' -f $r.Name, $(if ($r.Ok) {'OK'} else {'FAIL'}), $r.Ms, $r.Code, $r.Exit)
    }
    Add ('Score: {0}/{1} ({2}%)' -f $probe.Passed, $probe.Total, $probe.Score)

    $report = $lines -join "`r`n"
    [IO.File]::WriteAllText($DiagFile, $report, (New-Object System.Text.UTF8Encoding($false)))
    Out-Console $report 'Gray'
    Ok "Отчёт сохранён: $DiagFile"
}

# ---------------------------------------------------------------------------
# Rollback to the exact original service configuration
# ---------------------------------------------------------------------------
function Invoke-Restore {
    $original = Join-Path $BackupDir 'original-service.json'
    if (-not (Test-Path -LiteralPath $original)) { throw "Нет бэкапа: $original" }
    Enter-UltraLock
    try {
    $b = Get-Content -LiteralPath $original -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $b.BinPath) { throw 'В бэкапе нет BIN_PATH' }
    $binPath = $b.BinPath
    if ($binPath.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        # Backup from another folder/machine: keep the args, rebase the exe path
        $rebased = [regex]::Replace($binPath, '^"[^"]*?winws2?\.exe"', ('"' + $ExePath + '"'))
        if ($rebased -ne $binPath) {
            Warn 'Бэкап сделан на другой машине/папке - подменяю путь к exe на текущий'
            $binPath = $rebased
        } else {
            Warn 'Не удалось перебазировать путь в бэкапе - будет установлена текущая стратегия'
            $tgt = if ($b.Strategy) { $b.Strategy } else { Get-DefaultStrategy }
            if (Resolve-Strategy $tgt) { Install-Strategy -StrategyName $tgt -Quiet | Out-Null; return }
        }
    }
    Backup-ServiceConfig -Reason 'before-restore' | Out-Null
    $bat = @(
        '@echo off',
        'chcp 65001 >nul',
        'sc stop zapret >nul 2>&1',
        'sc delete zapret >nul 2>&1',
        'ping -n 3 127.0.0.1 >nul',
        ('sc create zapret binPath= "' + ($binPath.Replace('"', '\"')) + '" DisplayName= "zapret" start= auto'),
        'sc start zapret'
    ) -join "`r`n"
    Invoke-CmdScript -ScriptText $bat -Label 'restore original' | Out-Null
    if ($b.Strategy) { & reg.exe add $RegPath /v $RegValue /t REG_SZ /d "$($b.Strategy)" /f > $null 2>&1 }
    Ok ("Восстановлен исходный сервис (стратегия: {0})" -f $(if ($b.Strategy) { $b.Strategy } else { 'не указана' }))
    if (Test-VpnTunActive) {
        Warn 'Активен VPN TUN, а исходная служба НЕ содержит Happ-исключение (--wf-raw-filter): трафик через VPN перехватывается обходом и может ломаться/таймаутиться (проверено: зонд падает почти полностью). Вернуть защиту: happ-filter-apply (переустановит текущую стратегию уже с фильтром).'
    }
    } finally { Exit-UltraLock }
}

# ---------------------------------------------------------------------------
# Improved Happ sync management
# ---------------------------------------------------------------------------
$OldHappSync = Join-Path $UtilsDir 'happ-zapret-sync.ps1'
$NewHappSync = Join-Path $UltraDir 'happ-sync.ps1'
$HappPidFile = Join-Path $UltraDir 'happ-sync.pid'
$HappMarker  = Join-Path $UltraDir '.happ-ifidx-applied'

function Start-UltraHappSync {
    if (-not (Test-Path -LiteralPath $NewHappSync)) { throw "Не найден $NewHappSync" }
    # Backup original user sync script once
    $bak = Join-Path $BackupDir 'happ-zapret-sync.ps1.orig'
    if ((Test-Path -LiteralPath $OldHappSync) -and -not (Test-Path -LiteralPath $bak)) {
        Copy-Item -LiteralPath $OldHappSync -Destination $bak
        Info "Оригинальный скрипт сохранён: $bak"
    }
    # Stop old sync process (it restarts zapret with zero debounce)
    $oldProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*utils\happ-zapret-sync.ps1*' })
    foreach ($op in $oldProcs) {
        Stop-Process -Id $op.ProcessId -Force -ErrorAction SilentlyContinue
        Info "Остановлен старый happ-zapret-sync (PID $($op.ProcessId))"
    }
    # Archive coarse /24 learned list and start fresh exact-IP list
    $happList = Join-Path $ListsDir 'ipset-exclude-user.txt.happ'
    if ((Test-Path -LiteralPath $happList) -and -not (Test-Path -LiteralPath ($happList + '.coarse-backup'))) {
        Copy-Item -LiteralPath $happList -Destination ($happList + '.coarse-backup') -Force
        Set-Content -LiteralPath $happList -Value '' -Encoding ASCII
        Info "Старый список /24 перенесён в $happList.coarse-backup"
    }
    $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $NewHappSync + '"'
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $HappPidFile -Value $p.Id -Encoding ASCII
    Ok "Улучшенный Happ sync запущен (PID $($p.Id)), точные /32"
}

function Stop-UltraHappSync {
    $pidVal = Get-Content -LiteralPath $HappPidFile -ErrorAction SilentlyContinue
    if ($pidVal) {
        Stop-Process -Id ([int]$pidVal) -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $HappPidFile -Force -ErrorAction SilentlyContinue
        Ok 'Улучшенный Happ sync остановлен'
    } else { Info 'Улучшенный Happ sync не запущен' }
}

function Restore-OldHappSync {
    Stop-UltraHappSync
    $bak = Join-Path $BackupDir 'happ-zapret-sync.ps1.orig'
    if (-not (Test-Path -LiteralPath $bak)) { throw "Нет бэкапа оригинального скрипта: $bak" }
    $bakList = Join-Path $ListsDir 'ipset-exclude-user.txt.happ.coarse-backup'
    if (Test-Path -LiteralPath $bakList) {
        Copy-Item -LiteralPath $bakList -Destination (Join-Path $ListsDir 'ipset-exclude-user.txt.happ') -Force
    }
    $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $OldHappSync + '"'
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -WindowStyle Hidden -PassThru
    Ok "Восстановлен исходный happ-zapret-sync (PID $($p.Id))"
}

# ---------------------------------------------------------------------------
# Happ sync self-healing (used by watchdog)
# ---------------------------------------------------------------------------
function Get-VpnTunIndex {
    # Any active VPN/TUN interface: excluding it from WinDivert keeps the DPI
    # bypass from desyncing (and breaking) encrypted VPN traffic. Happ, xray,
    # WireGuard, OpenVPN, Tailscale, ZeroTier and friends are covered; plain
    # virtual Ethernet adapters (Radmin, Hyper-V) are intentionally not.
    @(Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and
                       ($_.IfDesc -match 'Happ|Tunnel|WireGuard|Wintun|OpenVPN|TAP-Windows|Tailscale|ZeroTier|Proton|NordLynx|Mullvad' -or
                        $_.Name   -match '^(happ|wg|tun|tap|utun|tailscale|zerotier)') } |
        ForEach-Object { $_.InterfaceIndex } | Sort-Object -Unique)
}

function Get-HappWfIndex {
    if (-not (Test-Path -LiteralPath $HappWfFile)) { return @() }
    $idx = foreach ($line in (Get-Content -LiteralPath $HappWfFile -ErrorAction SilentlyContinue)) {
        if ($line -match 'ifIdx\s*!=\s*(\d+)') { [int]$Matches[1] }
    }
    @($idx | Sort-Object -Unique)
}

function Test-HappSyncAlive {
    $pidVal = Get-Content -LiteralPath $HappPidFile -ErrorAction SilentlyContinue
    if (-not $pidVal) { return $false }
    return [bool](Get-Process -Id ([int]$pidVal) -ErrorAction SilentlyContinue)
}

function Repair-HappSync {
    # Self-heal the Happ layer: the sync process can die and the WinDivert
    # exclusion filter can go stale (old TUN ifIdx), which makes zapret
    # desync the VPN traffic and breaks every TLS connection.
    param([switch]$Quiet)
    $tunIdx = @(Get-VpnTunIndex)
    if ($tunIdx.Count -eq 0) { return }
    if (-not (Test-HappSyncAlive)) {
        Write-UltraLog 'Happ sync: процесс не найден, перезапуск'
        Start-UltraHappSync | Out-Null
    }
    $deadline = (Get-Date).AddSeconds(30)
    while ($true) {
        $wfIdx = @(Get-HappWfIndex)
        $missing = @($tunIdx | Where-Object { $wfIdx -notcontains $_ })
        if ($missing.Count -eq 0) { break }
        if ((Get-Date) -gt $deadline) {
            Write-UltraLog ("Happ sync: фильтр устарел (TUN={0}, wf={1}), обновить не удалось" -f ($tunIdx -join ','), ($wfIdx -join ','))
            return
        }
        Start-Sleep -Seconds 2
    }
    $sig = (@(Get-HappWfIndex) -join ',')
    $applied = ''
    if (Test-Path -LiteralPath $HappMarker) { $applied = ((Get-Content -LiteralPath $HappMarker -Raw) + '').Trim() }
    if ($sig -ne $applied) {
        $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue
        if (-not $cur) { $cur = Get-DefaultStrategy }
        Install-Strategy -StrategyName $cur -Quiet | Out-Null
        Set-Content -LiteralPath $HappMarker -Value $sig -Encoding ASCII
        Write-UltraLog ("Happ sync: фильтр изменён (ifIdx={0}), стратегия {1} переустановлена" -f $sig, $cur)
        Write-UltraEvent ("Happ sync: фильтр ifIdx=$sig применён, стратегия $cur переустановлена") 'Warning'
        if (-not $Quiet) { Ok "Happ sync вылечен: фильтр ifIdx=$sig применён" }
    }
}

# ---------------------------------------------------------------------------
# One-shot heal: diagnose everything, fix what can be fixed safely
# ---------------------------------------------------------------------------
function Invoke-Heal {
    Assert-Admin
    Out-Console '=== ZAPRET ULTRA: АВТОЛЕЧЕНИЕ ===' 'Cyan'
    $issues = New-Object System.Collections.Generic.List[string]

    # 1. Service + Windows-level recovery actions
    $st = Get-ZapretStatus
    if ($st.BinPath -and $st.BinPath.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $issues.Add('служба указывает на другой путь')
        Warn ("Служба zapret указывает на чужой путь: {0} - переустанавливаю" -f $st.BinPath)
        $def = if ($st.Strategy) { $st.Strategy } else { Get-DefaultStrategy }
        Install-Strategy -StrategyName $def -Quiet | Out-Null
        $st = Get-ZapretStatus
    }
    if (-not $st.Healthy) {
        $issues.Add("zapret: service=$($st.ServiceStatus) winws=$($st.WinwsCount)")
        Warn ("zapret нездоров (service={0}, winws={1}) - перезапускаю" -f $st.ServiceStatus, $st.WinwsCount)
        if ($st.ServiceStatus -eq 'NOT_INSTALLED') {
            $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue
            if (-not $cur) { $cur = Get-DefaultStrategy }
            Install-Strategy -StrategyName $cur -Quiet | Out-Null
        } else {
            & sc.exe stop $ServiceName > $null 2>&1
            Start-Sleep -Seconds 2
            & sc.exe start $ServiceName > $null 2>&1
        }
        Start-Sleep -Seconds 2
        $st = Get-ZapretStatus
    }
    if ($st.Healthy) { Ok 'Сервис zapret: OK' } else { Err 'Сервис zapret: не удалось поднять автоматически' }
    if ($st.ServiceStatus -ne 'NOT_INSTALLED') {
        & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/30000 > $null 2>&1
        Ok 'Восстановление службы Windows настроено (restart при падении)'
    }

    # 2. Happ layer: sync process + filter freshness
    $tunIdx = @(Get-VpnTunIndex)
    if ($tunIdx.Count -gt 0) {
        $aliveBefore = Test-HappSyncAlive
        $wfBefore = (@(Get-HappWfIndex) -join ',')
        Repair-HappSync
        $wfAfter = @(Get-HappWfIndex)
        if (-not $aliveBefore) { $issues.Add('happ-sync был не запущен') }
        if ($wfBefore -ne ($wfAfter -join ',')) { $issues.Add("фильтр Happ: $wfBefore -> $($wfAfter -join ',')") }
        $missing = @($tunIdx | Where-Object { $wfAfter -notcontains $_ })
        if ($missing.Count -eq 0) { Ok ("Happ sync: OK (TUN ifIdx={0})" -f ($tunIdx -join ',')) }
        else { Err ('Happ sync: фильтр не содержит ifIdx ' + ($missing -join ',')) }
    } else {
        Info 'VPN TUN не активен - слой VPN пропущен'
    }

    # 3. DNS
    if (@(Resolve-DnsName 'youtube.com' -QuickTimeout -ErrorAction SilentlyContinue).Count -gt 0) {
        Ok 'DNS: OK'
    } else {
        $issues.Add('DNS не отвечает')
        Err 'DNS: не отвечает (проверь DNS адаптера или Happ)'
    }

    # 4. Channels / strategy
    $probe = Invoke-Probe -Names $WatchTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
    if ($probe.Score -ge 100) {
        Ok ("Каналы: {0}/{1} OK" -f $probe.Passed, $probe.Total)
    } else {
        $issues.Add("каналы $($probe.Passed)/$($probe.Total)")
        if (-not (Test-VpnTunActive) -and (Test-BasicConnectivity)) {
            $next = Get-NextStrategy -Current $st.Strategy
            if ($next) {
                Warn "Каналы не проходят - пробую стратегию '$next'"
                if (Install-Strategy -StrategyName $next -Quiet) {
                    Start-Sleep -Seconds 2
                    $p2 = Invoke-Probe -Names $WatchTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
                    if ($p2.Score -gt $probe.Score) {
                        Ok ("Помогло: '{0}' ({1}/{2})" -f $next, $p2.Passed, $p2.Total)
                        $state = Get-State
                        if ($state) { $state.CurrentStrategy = $next; Save-State $state }
                    } else {
                        Warn ("Не помогло - откатываюсь к '{0}'" -f $st.Strategy)
                        Install-Strategy -StrategyName $st.Strategy -Quiet | Out-Null
                        $issues.Add('смена стратегии не помогла')
                    }
                }
            } else { Warn 'Нет альтернативных стратегий для перебора' }
        } elseif (-not (Test-VpnTunActive)) {
            Warn 'Нет базового интернета - смену стратегии пропускаю'
            $issues.Add('нет базового интернета')
        } else {
            Warn 'VPN TUN активен - сбои каналов через VPN, стратегии не трогаю'
        }
    }

    if ($issues.Count -eq 0) { Ok 'Итог: всё здорово, лечить нечего' }
    else { Warn ('Итог: обнаружено/исправлено - ' + (($issues | Select-Object -Unique) -join '; ')) }
    Write-UltraEvent ('Heal: ' + $(if ($issues.Count -eq 0) { 'all healthy' } else { (($issues | Select-Object -Unique) -join '; ') })) `
                     $(if ($issues.Count -eq 0) { 'Information' } else { 'Warning' })
}

# ---------------------------------------------------------------------------
# Setup on a fresh machine: bootstrap everything with sane defaults
# ---------------------------------------------------------------------------
function Invoke-Setup {
    Assert-Admin
    Out-Console '=== ZAPRET ULTRA: НАСТРОЙКА ===' 'Cyan'
    Info ([Environment]::OSVersion.VersionString + '  ' + $env:PROCESSOR_ARCHITECTURE + '  PowerShell ' + $PSVersionTable.PSVersion)
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') {
        Warn 'ARM64: драйвер WinDivert собран под x64 и может не загрузиться - проверь после установки'
    }
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists('ZapretUltra')) {
            New-EventLog -LogName Application -Source 'ZapretUltra'
        }
    } catch { }
    $missing = @()
    foreach ($f in @($ExePath, (Join-Path $BinDir 'WinDivert.dll'), (Join-Path $BinDir 'WinDivert64.sys'))) {
        if (-not (Test-Path -LiteralPath $f)) { $missing += (Split-Path -Leaf $f) }
    }
    if ($missing.Count -gt 0) { throw ('Не хватает файлов в bin: ' + ($missing -join ', ')) }

    # 1. Service / strategy
    $st = Get-ZapretStatus
    if ($st.ServiceStatus -eq 'NOT_INSTALLED' -or
        ($st.BinPath -and $st.BinPath.IndexOf($Root, [StringComparison]::OrdinalIgnoreCase) -lt 0)) {
        $def = Get-DefaultStrategy
        Info "Ставлю стратегию по умолчанию: '$def'"
        Install-Strategy -StrategyName $def -Quiet | Out-Null
    } elseif (-not $st.Healthy) {
        Invoke-Heal
    }

    # 2. Happ layer only if Happ is present
    if (@(Get-VpnTunIndex).Count -gt 0 -or (Get-Process Happ,xray -ErrorAction SilentlyContinue)) {
        if (-not (Test-HappSyncAlive)) { Start-UltraHappSync }
    } else {
        Info 'Happ не обнаружен - слой VPN пропущен'
    }

    # 3. Channels: autopilot only when the result is meaningful (no VPN TUN)
    $p = Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries 0 -Quiet
    if ($p.Score -lt 100) {
        if (Test-VpnTunActive) {
            Warn ("Каналы {0}/{1}, но активен VPN TUN - автопилот недостоверен, отключи VPN и запусти autopilot" -f $p.Passed, $p.Total)
        } else {
            Warn ("Каналы {0}/{1} - запускаю автопилот" -f $p.Passed, $p.Total)
            Invoke-Autopilot | Out-Null
        }
    }

    # 4. Watchdog + autostart (preserve SYSTEM boot mode if already set)
    if (-not (Test-Path -LiteralPath $PidFile)) { Start-Watchdog }
    Set-Autostart -Mode $(if ((Get-AutostartMode) -eq 'system') { 'system' } else { 'on' })

    # 5. Final verification
    Invoke-Heal
}

# ---------------------------------------------------------------------------
# Status / Menu
# ---------------------------------------------------------------------------
function Show-Status {
    $st = Get-ZapretStatus
    $state = Get-State
    Out-Console '=== ZAPRET ULTRA: СТАТУС ===' 'Cyan'
    Out-Console ('  Версия             : ' + (Get-LocalVersion)) 'Gray'
    Out-Console ('  Сервис zapret      : ' + $st.ServiceStatus) $(if ($st.Healthy) {'Green'} else {'Red'})
    Out-Console ('  WinDivert          : ' + $st.WinDivert) 'Gray'
    Out-Console ('  winws2 процесс      : ' + $st.WinwsCount + ' PID ' + $st.WinwsPids) 'Gray'
    Out-Console ('  Стратегия          : ' + $(if ($st.Strategy) { $st.Strategy } else { '(none)' })) 'Yellow'
    $tunIdx = @(Get-VpnTunIndex); $wfIdx = @(Get-HappWfIndex)
    $wfStale = ($tunIdx.Count -gt 0 -and @($tunIdx | Where-Object { $wfIdx -notcontains $_ }).Count -gt 0)
    $hs = if (Test-HappSyncAlive) { 'ULTRA (PID ' + (Get-Content $HappPidFile) + $(if ($wfStale) { ', ФИЛЬТР УСТАРЕЛ' } else { ', фильтр ok' }) + ')' }
          elseif ($st.HappSync) { 'старый (DebounceSec=0)' } else { 'не запущен' }
    Out-Console ('  Happ sync          : ' + $hs) 'Gray'
    $wdPid = Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue
    $wdAlive = $false
    if ($wdPid) { $wdAlive = [bool](Get-Process -Id ([int]$wdPid) -ErrorAction SilentlyContinue) }
    Out-Console ('  Watchdog           : ' + $(if ($wdAlive) { 'PID ' + $wdPid } else { 'выключен' })) 'Gray'
    if ($state) {
        $age = Get-AgeDays $state.UpdatedAt
        $ageTxt = if ($age -ge 7) { ' (устарело ' + $age + ' дн. — запусти autopilot)' } elseif ($age -ge 1) { ' (' + $age + ' дн. назад)' } else { '' }
        Out-Console ('  Автопилот          : ' + $state.CurrentStrategy + ' (' + $state.BestScore + '%) от ' + $state.UpdatedAt + $ageTxt) $(if ($age -ge 7) { 'Yellow' } else { 'Green' })
    }
    $autoMode = Get-AutostartMode
    Out-Console ('  Автозапуск         : ' + $(if ($autoMode -eq 'system') { 'вкл (SYSTEM)' } elseif ($autoMode) { 'вкл (при входе)' } else { 'выкл' })) 'Gray'
}

function Show-Menu {
    while ($true) {
        Show-Status
        Out-Console '' 'Gray'
        Out-Console '  1. Проверить цели (probe)' 'White'
        Out-Console '  2. Автопилот: подобрать лучшую стратегию' 'White'
        Out-Console '  3. Выбрать стратегию вручную' 'White'
        Out-Console '  4. Watchdog: включить / выключить' 'White'
        Out-Console '  5. Автозапуск watchdog: вкл / выкл' 'White'
        Out-Console '  6. Диагностика' 'White'
        Out-Console '  7. Восстановить исходный zapret 2.0.0' 'White'
        Out-Console '  8. Последние строки лога' 'White'
        Out-Console ('  9. Happ sync: ' + $(if (Test-HappSyncAlive) { 'вернуть старый' } else { 'включить ULTRA' })) 'White'
        Out-Console ' 10. Применить фильтр Happ (перезапуск zapret)' 'White'
        Out-Console ' 11. Автолечение (heal)' 'White'
        Out-Console ' 12. Настройка на новой машине (setup)' 'White'
        Out-Console ' 13. Собрать пакет диагностики (report)' 'White'
        Out-Console ' 14. Проверить обновления' 'White'
        Out-Console ' 15. Обновить сборку из релиза (update)' 'White'
        Out-Console '  0. Выход' 'White'
        $choice = Read-MenuLine '  Выберите пункт: '
        if ($null -eq $choice) { break }
        switch ($choice) {
            '1' { Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries $Retries | Out-Null }
            '2' { Invoke-Autopilot | Out-Null }
            '3' {
                $list = @(Get-StrategyList)
                for ($i = 0; $i -lt $list.Count; $i++) { Out-Console ('  {0,2}. {1}' -f ($i + 1), $list[$i].BaseName) 'Gray' }
                $n = Read-MenuLine '  Номер стратегии (0 = отмена): '
                $idx = 0
                if ([int]::TryParse($n, [ref]$idx) -and $idx -ge 1 -and $idx -le $list.Count) {
                    Install-Strategy -StrategyName $list[$idx - 1].BaseName
                    Start-Sleep -Seconds 2
                    Invoke-Probe -Names $WatchTargetNames -TimeoutSec $TimeoutSec -Retries 0 | Out-Null
                }
            }
            '4' {
                $wd = Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue
                if ($wd -and (Get-Process -Id ([int]$wd) -ErrorAction SilentlyContinue)) { Stop-Watchdog } else { Start-Watchdog }
            }
            '5' {
                $taskXml = Get-AutostartTaskXml
                Set-Autostart -Mode $(if ($taskXml) { 'off' } else { 'on' })
            }
            '6' { Invoke-Diagnose }
            '7' { Invoke-Restore }
            '8' { if (Test-Path $LogFile) { Get-Content -LiteralPath $LogFile -Tail 30 } else { Info 'Лог пуст' } }
            '9' { if (Test-HappSyncAlive) { Restore-OldHappSync } else { Start-UltraHappSync } }
            '10' { $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue; Install-Strategy -StrategyName $(if ($cur) { $cur } else { Get-DefaultStrategy }) }
            '11' { Invoke-Heal }
            '12' { Invoke-Setup }
            '13' { Invoke-Report | Out-Null }
            '14' { Invoke-UpdateCheck | Out-Null }
            '15' { Invoke-Update }
            '0' { return }
            default { Warn 'Неверный пункт меню' }
        }
        if ($choice -ne '0') { Read-MenuLine '  Нажмите Enter для продолжения... ' | Out-Null }
    }
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
switch ($Command) {
    'status'        { Show-Status }
    'probe'         { Invoke-Probe -Names $CoreTargetNames -TimeoutSec $TimeoutSec -Retries $Retries | Out-Null }
    'autopilot'     { Assert-Admin; Invoke-Autopilot | Out-Null }
    'install'       { Assert-Admin; if (-not $Strategy) { throw 'Укажите -Strategy "имя"' }; Install-Strategy -StrategyName $Strategy }
    'watchdog'      { Run-WatchdogLoop }
    'watchdog-start'{ Assert-Admin; Start-Watchdog }
    'watchdog-stop' { Assert-Admin; Stop-Watchdog }
    'diagnose'      { Invoke-Diagnose }
    'restore'       { Assert-Admin; Invoke-Restore }
    'autostart'     { Assert-Admin; Set-Autostart -Mode $(if ($Strategy) { $Strategy } else { 'status' }) }
    'log'           { if (Test-Path $LogFile) { Get-Content -LiteralPath $LogFile -Tail 40 } else { Info 'Лог пуст' } }
    'happ-sync-start'   { Assert-Admin; Start-UltraHappSync }
    'happ-sync-stop'    { Assert-Admin; Stop-UltraHappSync }
    'happ-sync-restore' { Assert-Admin; Restore-OldHappSync }
    'happ-filter-apply' {
        Assert-Admin
        if (-not (Test-Path -LiteralPath $HappWfFile)) { throw "Нет файла фильтра: $HappWfFile" }
        $cur = (Get-ItemProperty -Path $RegPath -Name $RegValue -ErrorAction SilentlyContinue).$RegValue
        if (-not $cur) { $cur = Get-DefaultStrategy }
        Info "Применяю WinDivert-фильтр Happ для стратегии '$cur'..."
        Install-Strategy -StrategyName $cur
    }
    'heal'          { Invoke-Heal }
    'setup'         { Invoke-Setup }
    'report'        { Invoke-Report }
    'update-check'  { Invoke-UpdateCheck | Out-Null }
    'update'        { Assert-Admin; Invoke-Update -Yes:$Yes -DryRun:$DryRun -Tag $Strategy }
    'menu'          { Assert-Admin; Show-Menu }
}
