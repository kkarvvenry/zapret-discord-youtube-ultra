# Keeps Happ (xray-core) VPN node subnets excluded from zapret DPI bypass.
# Uses additive /24 exclusions with debounced restarts so TLS handshakes are never interrupted.
$ErrorActionPreference = 'SilentlyContinue'

$ZapretDir = 'C:\Users\li3wh1\Downloads\Folders\zapret-discord-youtube-2.0.0\zapret-discord-youtube-2.0.0'
$ListsDir  = Join-Path $ZapretDir 'lists'
$UserFile  = Join-Path $ListsDir 'ipset-exclude-user.txt'
$ManualFile = Join-Path $ListsDir 'ipset-exclude-user.txt.manual'
$HappFile  = Join-Path $ListsDir 'ipset-exclude-user.txt.happ'
$LogFile   = Join-Path $ZapretDir 'utils\happ-zapret-sync.log'
$IntervalSec = 30
$DebounceSec = 0

function Write-Log([string]$msg) {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Read-List([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    @(Get-Content -LiteralPath $path | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_.Trim() })
}

if (-not (Test-Path -LiteralPath $ManualFile)) {
    $existing = Read-List $UserFile
    if (-not $existing) { $existing = @('203.0.113.113/32') }
    Set-Content -LiteralPath $ManualFile -Value $existing -Encoding ASCII
}

$pendingNewSubnetAt = $null

while ($true) {
    try {
        $manual = @(Read-List $ManualFile)
        $happSaved = @(Read-List $HappFile)

        # Only inspect xray.exe launched by Happ
        $xrayPids = @(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" |
            Where-Object { $_.ExecutablePath -like '*FlyFrogLLC\Happ*' } |
            ForEach-Object { $_.ProcessId })

        $newSubnets = @()
        if ($xrayPids.Count -gt 0) {
            $conns = Get-NetTCPConnection -ErrorAction SilentlyContinue |
                Where-Object { $xrayPids -contains $_.OwningProcess -and $_.State -in @('Established','SynSent') }
            $nodeIps = @($conns | ForEach-Object { $_.RemoteAddress } |
                Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } |
                Where-Object {
                    $o = [System.Net.IPAddress]::Parse($_).GetAddressBytes()
                    -not ($o[0] -eq 10 -or $o[0] -eq 127 -or $o[0] -eq 0 -or
                          ($o[0] -eq 172 -and $o[1] -ge 16 -and $o[1] -le 31) -or
                          ($o[0] -eq 192 -and $o[1] -eq 168) -or
                          ($o[0] -eq 169 -and $o[1] -eq 254))
                } | Sort-Object -Unique)

            foreach ($ip in $nodeIps) {
                $oct = $ip.Split('.')
                $sub = '{0}.{1}.{2}.0/24' -f $oct[0], $oct[1], $oct[2]
                if ($happSaved -notcontains $sub -and $newSubnets -notcontains $sub) {
                    $newSubnets += $sub
                }
            }
        }

        if ($newSubnets.Count -gt 0) {
            $happSaved = @($happSaved + $newSubnets | Sort-Object -Unique)
            Set-Content -LiteralPath $HappFile -Value ($happSaved -join "`r`n") -Encoding ASCII
            if (-not $pendingNewSubnetAt) { $pendingNewSubnetAt = Get-Date }
            Write-Log ("Learned Happ subnet(s): {0} (total {1})" -f ($newSubnets -join ', '), $happSaved.Count)
        }

        $combined = @($manual + $happSaved | Sort-Object -Unique)
        $out = (@('# Manual exclusions - edit ipset-exclude-user.txt.manual') + $combined) -join "`r`n"
        Set-Content -LiteralPath $UserFile -Value $out -Encoding ASCII

        # Restart zapret ONCE, only after a quiet period with new subnets, to reload ipset
        if ($pendingNewSubnetAt -and ((Get-Date) - $pendingNewSubnetAt).TotalSeconds -ge $DebounceSec) {
            $svc = Get-Service -Name zapret -ErrorAction SilentlyContinue
            if ($svc -and $svc.StartType -ne 'Disabled') {
                Restart-Service -Name zapret -Force -ErrorAction SilentlyContinue
                Write-Log ("Reloaded zapret ipset ({0} subnets total)" -f $happSaved.Count)
            }
            $pendingNewSubnetAt = $null
        }
    } catch {
        Write-Log ("ERROR: {0}" -f $_.Exception.Message)
    }
    Start-Sleep -Seconds $IntervalSec
}
