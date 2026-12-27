<#
===============================================================================
  ZAPRET ULTRA - Happ (xray-core) <-> zapret sync (WinDivert-level protection)
  Replaces utils\happ-zapret-sync.ps1 (original backed up to ultra\backup\).

  Why this design:
    * WinDivert 2.2 does NOT expose processId at the NETWORK layer used by
      winws2.exe, so filtering by xray.exe PID is impossible.
    * Lua --ipset-exclude only skips desync; packets are still diverted by
      WinDivert and can be dropped on service restart -> TLS EPROTO.
    * Therefore the Happ TUN interface (ifIdx) AND Happ node IPs
      are excluded directly from the WinDivert filter via
      --wf-raw-filter=@"..\lists\windivert-happ-exclude.wf".
      Those packets never enter the interception queue at all.

  Safety:
    * No automatic zapret restarts (a restart breaks the active TLS session).
    * Filter file is regenerated continuously; apply it at a safe moment via
      "zapret-ultra.ps1 -Command happ-filter-apply".
    * Manual exclusions in lists\ipset-exclude-user.txt.manual are preserved.
===============================================================================
#>
[CmdletBinding()]
param(
    [int]$IntervalSec = 15
)

$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$UltraDir   = $PSScriptRoot
$Root       = Split-Path -Parent $UltraDir
$ListsDir   = Join-Path $Root 'lists'
$UserFile   = Join-Path $ListsDir 'ipset-exclude-user.txt'
$ManualFile = Join-Path $ListsDir 'ipset-exclude-user.txt.manual'
$HappFile   = Join-Path $ListsDir 'ipset-exclude-user.txt.happ'
$CoarseFile = Join-Path $ListsDir 'ipset-exclude-user.txt.happ.coarse-backup'
$WfFile     = Join-Path $ListsDir 'windivert-happ-exclude.wf'
$LogFile    = Join-Path $UltraDir 'happ-sync.log'

function Write-Log([string]$msg) {
    if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 1048576) {
        Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force -ErrorAction SilentlyContinue
    }
    $line = ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Read-List([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue |
        Where-Object { $_ -and $_ -notmatch '^\s*#' } |
        ForEach-Object { $_.Trim() })
}

function Test-PrivateIp([string]$ip) {
    if ($ip -match '^:\d+$') { return $true }
    if ($ip -match ':') { return ($ip -match '^(::1|fe80:|fc|fd|::ffff:127\.)') }
    try { $o = [System.Net.IPAddress]::Parse($ip).GetAddressBytes() } catch { return $true }
    return ($o[0] -eq 10 -or $o[0] -eq 127 -or $o[0] -eq 0 -or
            ($o[0] -eq 172 -and $o[1] -ge 16 -and $o[1] -le 31) -or
            ($o[0] -eq 192 -and $o[1] -eq 168) -or
            ($o[0] -eq 169 -and $o[1] -eq 254) -or
            ($o[0] -eq 100 -and $o[1] -ge 64 -and $o[1] -le 127))
}

function Get-HappEndpoints {
    $xray = @(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction SilentlyContinue)
    if ($xray.Count -eq 0) { return [PSCustomObject]@{ Ips = @(); Running = $false } }
    # Prefer the Happ install, fall back to any xray-core so IP learning
    # survives Happ updates / new install locations
    $happOnly = @($xray | Where-Object { $_.ExecutablePath -like '*FlyFrogLLC\Happ*' })
    if ($happOnly.Count -gt 0) { $xray = $happOnly }
    $procPids = @($xray | ForEach-Object { $_.ProcessId })

    $ips = New-Object System.Collections.Generic.List[string]
    $tcp = @(Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object { $procPids -contains $_.OwningProcess -and $_.State -in @('Established','SynSent','CloseWait') })
    foreach ($c in $tcp) {
        $a = ($c.RemoteAddress + '').Trim()
        if ($a -match '^\d+\.\d+\.\d+\.\d+$' -or $a -match '^[0-9A-Fa-f:]+$') {
            if (-not (Test-PrivateIp $a)) { $ips.Add($a) }
        }
    }
    $udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue |
        Where-Object { $procPids -contains $_.OwningProcess })
    foreach ($u in $udp) {
        $a = ($u.RemoteAddress + '').Trim()
        if ($a -match '^\d+\.\d+\.\d+\.\d+$' -or $a -match '^[0-9A-Fa-f:]+$') {
            if ($a -notmatch '^0\.0\.0\.0$|^::$' -and -not (Test-PrivateIp $a)) { $ips.Add($a) }
        }
    }
    return [PSCustomObject]@{ Ips = @($ips | Sort-Object -Unique); Running = ($procPids.Count -gt 0) }
}

function Get-VpnIfIdx {
    # Exclude the Happ TUN adapter at the WinDivert filter level. All traffic
    # routed through the VPN is seen by WinDivert with this ifIdx BEFORE xray
    # encapsulates it, so excluding the interface prevents zapret from ever
    # touching VPN packets.
    @(Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and
                       ($_.IfDesc -match 'Happ|Tunnel|WireGuard|Wintun|OpenVPN|TAP-Windows|Tailscale|ZeroTier|Proton|NordLynx|Mullvad' -or
                        $_.Name   -match '^(happ|wg|tun|tap|utun|tailscale|zerotier)') } |
        ForEach-Object { $_.InterfaceIndex } | Sort-Object -Unique)
}

function ConvertTo-UInt32([byte[]]$bytes) {
    return [uint64](([uint64]$bytes[0] -shl 24) -bor ([uint64]$bytes[1] -shl 16) -bor
                    ([uint64]$bytes[2] -shl 8)  -bor [uint64]$bytes[3])
}
function ConvertTo-Ipv4String([uint64]$v) {
    return ('{0}.{1}.{2}.{3}' -f (($v -shr 24) -band 255), (($v -shr 16) -band 255),
                                (($v -shr 8) -band 255), ($v -band 255))
}

function New-WinDivertExclusion([string[]]$cidrs) {
    # WinDivert 2.2 filter grammar: `not` may only prefix a simple TEST, and
    # IPv4 fields only support == / != (no >= / <=). So we use:
    #   * coarse IPv4 /8../24 -> compact byte tests:
    #       (not ip or packet[16] != a or packet[17] != b or packet[18] != c)
    #       (not ip or packet[12] != a or packet[13] != b or packet[14] != c)
    #   * exact IPv4 /25../32 -> ip.DstAddr != X and ip.SrcAddr != X
    #   * IPv6 /128            -> ipv6.DstAddr != X and ipv6.SrcAddr != X
    $coarse = New-Object System.Collections.Generic.List[object]
    $exact  = New-Object System.Collections.Generic.List[string]
    # Preserve caller priority order (current xray endpoints first), dedup only.
    $seenEntries = @{}
    $uniqueCidrs = @()
    foreach ($c in $cidrs) {
        if (-not $seenEntries.ContainsKey($c)) { $seenEntries[$c] = $true; $uniqueCidrs += $c }
    }
    foreach ($entry in $uniqueCidrs) {
        if ($entry -notmatch '^([^/]+)/(\d+)$') { continue }
        $ipText = $Matches[1]; $prefix = [int]$Matches[2]
        try {
            $addr = [System.Net.IPAddress]::Parse($ipText)
            $bytes = $addr.GetAddressBytes()
            if ($bytes.Length -eq 4) {
                $allOnes = [uint64]4294967295
                $mask = if ($prefix -eq 0) { [uint64]0 } else { ($allOnes -shl (32 - $prefix)) -band $allOnes }
                $start = (ConvertTo-UInt32 $bytes) -band $mask
                $netBytes = [BitConverter]::GetBytes([uint32]$start)
                [Array]::Reverse($netBytes)  # big-endian
                if ($prefix -ge 8 -and $prefix -le 24) {
                    $k = [Math]::Floor($prefix / 8)
                    $dst = @(); $src = @()
                    for ($j = 0; $j -lt $k; $j++) {
                        $dst += "packet[$((16 + $j))] != $($netBytes[$j])"
                        $src += "packet[$((12 + $j))] != $($netBytes[$j])"
                    }
                    $coarse.Add([PSCustomObject]@{
                        Net  = (ConvertTo-Ipv4String $start)
                        Mask = $prefix
                        Dst  = '(not ip or ' + ($dst -join ' or ') + ')'
                        Src  = '(not ip or ' + ($src -join ' or ') + ')'
                    })
                } elseif ($prefix -ge 25 -and $prefix -le 32) {
                    $ip = ConvertTo-Ipv4String $start
                    $exact.Add("ip.DstAddr != $ip")
                    $exact.Add("ip.SrcAddr != $ip")
                }
            } elseif ($bytes.Length -eq 16 -and $prefix -eq 128) {
                $norm = $addr.ToString()
                $exact.Add("ipv6.DstAddr != $norm")
                $exact.Add("ipv6.SrcAddr != $norm")
            }
        } catch { }
    }
    # Skip exact entries already covered by a coarse subnet to keep the filter short
    $exactFiltered = New-Object System.Collections.Generic.List[string]
    foreach ($e in $exact) {
        if ($e -notmatch '^(ip|ipv6)\.(DstAddr|SrcAddr) != (.+)$') { continue }
        $field = $Matches[1]; $val = $Matches[3]
        $covered = $false
        if ($field -eq 'ip') {
            $vb = [System.Net.IPAddress]::Parse($val).GetAddressBytes()
            foreach ($c in $coarse) {
                if ($c.Mask -eq 24 -and $vb[0] -eq $c.Net.Split('.')[0] -and
                    $vb[1] -eq $c.Net.Split('.')[1] -and $vb[2] -eq $c.Net.Split('.')[2]) { $covered = $true; break }
            }
        }
        if (-not $covered) { $exactFiltered.Add($e) }
    }
    # Group exact IPv4s sharing a /24 (>=3 nodes) into one range test pair,
    # e.g. (not ip or ip.DstAddr < a.b.c.0 or ip.DstAddr > a.b.c.255) for both
    # directions. The (not ip or ...) wrapper is required: without it the test
    # is false for IPv6 packets, silently excluding ALL IPv6 from interception.
    $exactIpList = @($exactFiltered | ForEach-Object {
        if ($_ -match '^ip\.(?:DstAddr|SrcAddr) != (\d+\.\d+\.\d+\.\d+)$') { $Matches[1] }
    } | Sort-Object -Unique)
    $by24 = @{}
    foreach ($ip in $exactIpList) {
        $net = ($ip -split '\.')[0..2] -join '.'
        if (-not $by24.ContainsKey($net)) { $by24[$net] = @() }
        $by24[$net] += $ip
    }
    $groupParts = New-Object System.Collections.Generic.List[string]
    $groupedIps = @()
    foreach ($net in $by24.Keys) {
        if ($by24[$net].Count -ge 3) {
            $groupParts.Add("(not ip or ip.DstAddr < $net.0 or ip.DstAddr > $net.255)")
            $groupParts.Add("(not ip or ip.SrcAddr < $net.0 or ip.SrcAddr > $net.255)")
            $groupedIps += $by24[$net]
        }
    }
    $remainingExact = @()
    foreach ($e in $exactFiltered) {
        $skip = $false
        if ($e -match '^ip\.(?:DstAddr|SrcAddr) != (\d+\.\d+\.\d+\.\d+)$' -and $groupedIps -contains $Matches[1]) { $skip = $true }
        if (-not $skip) { $remainingExact += $e }
    }
    # WinDivertOpen rejects overlong combined filters (err=87 -> winws2 exit 87),
    # which left the zapret service constantly stopped once enough Happ nodes
    # were learned. The limit is on compiled filter size, and coarse packet[]
    # tests cost far more bytecode than exact ip.DstAddr tests (measured: 34
    # coarse lines alone exceed it, while 26 coarse + 43 exact lines fit).
    # Emit tests in priority/value order and cap the WEIGHTED cost instead of
    # the line count: coarse=7, grouped range=4, exact=1, cap=210 (plus a hard
    # 110-line backstop). Order: coarse Dst, exact Dst, range Dst, exact Src,
    # range Src, coarse Src. Dropped lines stay in the Lua ipset-exclude list,
    # so those nodes are still skipped by desync; they only lose
    # WinDivert-queue protection.
    $ordered = New-Object System.Collections.Generic.List[string]
    foreach ($c in $coarse) { $ordered.Add($c.Dst) }
    foreach ($e in @($remainingExact | Where-Object { $_ -match '\.DstAddr' })) { $ordered.Add($e) }
    foreach ($p in @($groupParts | Where-Object { $_ -match 'DstAddr' })) { $ordered.Add($p) }
    foreach ($e in @($remainingExact | Where-Object { $_ -match '\.SrcAddr' })) { $ordered.Add($e) }
    foreach ($p in @($groupParts | Where-Object { $_ -match 'SrcAddr' })) { $ordered.Add($p) }
    foreach ($c in $coarse) { $ordered.Add($c.Src) }
    $parts = New-Object System.Collections.Generic.List[string]
    $dropped = 0
    $cost = 0
    foreach ($p in $ordered) {
        $w = if ($p -like '(not ip or packet*') { 7 } elseif ($p -match '\.(?:DstAddr|SrcAddr) <') { 4 } else { 1 }
        if ($cost + $w -gt 210 -or $parts.Count -ge 110) { $dropped++; continue }
        $parts.Add($p); $cost += $w
    }
    if ($dropped -gt 0) {
        $now = Get-Date
        if (-not $script:LastFilterBudgetLog -or ($now - $script:LastFilterBudgetLog).TotalMinutes -ge 60) {
            $script:LastFilterBudgetLog = $now
            Write-Log ("WinDivert filter cost budget hit (cap 210): {0} exclusion line(s) kept only in Lua ipset list" -f $dropped)
        }
    }
    if ($parts.Count -eq 0) { return 'ip.DstAddr != 255.255.255.255' }
    return ($parts -join "`r`nand ")
}

if (-not (Test-Path -LiteralPath $ManualFile)) {
    $existing = Read-List $UserFile
    if (-not $existing) { $existing = @('203.0.113.113/32') }
    [IO.File]::WriteAllText($ManualFile, ($existing -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}

Write-Log 'Happ sync started (WinDivert-level exclusions, no auto-restart)'
$lastWfHash = ''

while ($true) {
    try {
        $manual = @(Read-List $ManualFile)
        $happSaved = @(Read-List $HappFile)
        $coarse = @(Read-List $CoarseFile)
        $ep = Get-HappEndpoints

        $newEntries = @()
        foreach ($ip in $ep.Ips) {
            $cidr = if ($ip -match ':') { "$ip/128" } else { "$ip/32" }
            if ($happSaved -notcontains $cidr -and $newEntries -notcontains $cidr) {
                $newEntries += $cidr
            }
        }
        if ($newEntries.Count -gt 0) {
            $happSaved = @($happSaved + $newEntries | Sort-Object -Unique)
            [IO.File]::WriteAllText($HappFile, ($happSaved -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
            Write-Log ("Learned Happ node(s): {0}" -f ($newEntries -join ', '))
        }

        # Prune learned nodes not seen for 30 days (only while xray runs:
        # absence then means the node is gone, not that the VPN is off)
        if ($ep.Running) {
            $seenFile = Join-Path $ListsDir 'ipset-exclude-user.txt.happ.seen'
            $seen = @{}
            if (Test-Path -LiteralPath $seenFile) {
                try {
                    (Get-Content -LiteralPath $seenFile -Raw | ConvertFrom-Json).PSObject.Properties |
                        ForEach-Object { $seen[$_.Name] = [string]$_.Value }
                } catch { }
            }
            $now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
            foreach ($ip in $ep.Ips) {
                $cidr = if ($ip -match ':') { "$ip/128" } else { "$ip/32" }
                $seen[$cidr] = $now
            }
            $cutoff = (Get-Date).AddDays(-30).ToString('yyyy-MM-ddTHH:mm:ss')
            $stale = @($happSaved | Where-Object { $seen.ContainsKey($_) -and $seen[$_] -lt $cutoff })
            if ($stale.Count -gt 0) {
                $happSaved = @($happSaved | Where-Object { $stale -notcontains $_ })
                [IO.File]::WriteAllText($HappFile, ($happSaved -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
                Write-Log ("Pruned stale Happ node(s): {0}" -f ($stale -join ', '))
            }
            $clean = @{}
            foreach ($cidr in $happSaved) { if ($seen.ContainsKey($cidr)) { $clean[$cidr] = $seen[$cidr] } }
            ($clean | ConvertTo-Json -Compress) | Set-Content -LiteralPath $seenFile -Encoding ASCII
        }

        $combined = @($manual + $coarse + $happSaved | Sort-Object -Unique)
        $userOut = (@('# Manual exclusions - edit ipset-exclude-user.txt.manual') + $combined) -join "`r`n"
        [IO.File]::WriteAllText($UserFile, $userOut, (New-Object System.Text.UTF8Encoding($false)))

        # Priority order for the WF filter budget: currently connected xray
        # endpoints first, so their SrcAddr exclusions survive the 69-line cap.
        $epCidrs = @($ep.Ips | ForEach-Object { if ($_ -match ':') { "$_/128" } else { "$_/32" } })
        $wfCidrs = @($epCidrs + $coarse + $manual + $happSaved)
        $tunIdx = @(Get-VpnIfIdx)
        $exclusions = New-Object System.Collections.Generic.List[string]
        foreach ($idx in $tunIdx) { $exclusions.Add("ifIdx != $idx") }
        $exclusions.Add((New-WinDivertExclusion $wfCidrs))
        $wfText = $exclusions -join "`r`nand "
        $sha256 = [Security.Cryptography.SHA256]::Create()
        try { $hash = ([BitConverter]::ToString($sha256.ComputeHash([Text.Encoding]::ASCII.GetBytes($wfText))) -replace '-', '') }
        finally { $sha256.Dispose() }
        if ($hash -ne $lastWfHash) {
            $tmp = $WfFile + '.tmp'
            [IO.File]::WriteAllText($tmp, $wfText, (New-Object System.Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $tmp -Destination $WfFile -Force
            $lastWfHash = $hash
            Write-Log ("WinDivert Happ filter rebuilt: {0} CIDR(s) (restart zapret to apply)" -f $wfCidrs.Count)
        }
    } catch {
        Write-Log ("ERROR: {0}" -f $_.Exception.Message)
    }
    Start-Sleep -Seconds $IntervalSec
}
