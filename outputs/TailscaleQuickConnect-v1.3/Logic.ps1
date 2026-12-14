# Compatible with Windows PowerShell 5.1. No system changes in this file.
function ConvertTo-LatencyMs {
    param([string]$Duration)
    if ($Duration -match '^(\d+(?:\.\d+)?)(ms|s)$') {
        $value = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
        if ($Matches[2] -eq 's') { return ($value * 1000) }
        return $value
    }
    return $null
}

function Get-PathObservation {
    param([string]$Text, [int]$ExitCode = 0)
    $samples = @()
    foreach ($line in ($Text -split '\r?\n')) {
        if ($line -notmatch '^pong from .+ via (.+) in (\d+(?:\.\d+)?(?:ms|s))\s*$') { continue }
        $path = $Matches[1]
        $duration = $Matches[2]
        $kind = 'Unknown'
        if ($path -match '^DERP\([^)]+\)$') { $kind = 'DERP' }
        elseif ($path -match '^peer-relay\(.+\)$') { $kind = 'PeerRelay' }
        elseif ($path -match '^(?:\d{1,3}\.){3}\d{1,3}:\d+$' -or $path -match '^\[[0-9a-fA-F:]+\]:\d+$') {
            if (Test-DirectEndpoint $path) { $kind = 'Direct' }
        }
        $samples += [pscustomobject]@{ Kind = $kind; Path = $path; LatencyMs = (ConvertTo-LatencyMs $duration) }
    }
    $direct = @($samples | Where-Object { $_.Kind -eq 'Direct' })
    $derp = @($samples | Where-Object { $_.Kind -eq 'DERP' })
    $peer = @($samples | Where-Object { $_.Kind -eq 'PeerRelay' })
    $mode = 'Unreachable'
    if ($samples.Count -gt 0) { $mode = 'Unknown' }
    if ($direct.Count -gt 0) { $mode = 'Mixed' }
    if ($samples.Count -gt 0 -and $direct.Count -eq $samples.Count) { $mode = 'Direct' }
    if ($samples.Count -gt 0 -and $derp.Count -eq $samples.Count) { $mode = 'DERP' }
    if ($samples.Count -gt 0 -and $peer.Count -eq $samples.Count) { $mode = 'PeerRelay' }
    $stable = ($ExitCode -eq 0 -and $direct.Count -eq 3 -and $samples.Count -eq 3 -and $Text -notmatch '(?i)timed out|no reply|failed to load preferences|permission denied|unknown command|usage:')
    $average = $null
    if ($samples.Count -gt 0) { $average = [math]::Round(($samples | Measure-Object LatencyMs -Average).Average, 1) }
    [pscustomobject]@{
        Mode = $mode; Stable = $stable; Count = $samples.Count
        DirectCount = $direct.Count; AverageMs = $average; Samples = $samples
    }
}

function Get-ProbeDecision {
    param($Observation, [bool]$RestunUsed, [bool]$RebindUsed, [int]$Round, [int]$MaxRounds=24)
    if ($Observation.Stable -and $Observation.AverageMs -ge 100) { return 'DirectSlow' }
    if ($Observation.Stable) { return 'Success' }
    if ($Observation.Mode -eq 'PeerRelay' -and $Observation.Count -eq 3) { return 'PeerRelay' }
    if ($Round -ge $MaxRounds) { return 'Stop' }
    return 'Retry' # Windows discovers paths; Mac owns automatic refreshes.
}

function Test-LocalTailscaleReady {
    param($Status)
    if ($null -eq $Status) { return $false }
    if ($Status.BackendState -ne 'Running') { return $false }
    $ips = @($Status.TailscaleIPs)
    foreach ($ip in $ips) {
        if ($ip -match '^(?:100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)') { return $true }
    }
    return ($ips.Count -gt 0)
}

function Get-RetrySchedule {
    param([double]$NowSeconds, [double]$SoftUntilSeconds, [int]$SoftGapSeconds=0, [int]$StatusEveryRounds=4, [int]$Round=1)
    # Inside the soft window, probe densely. Re-check status periodically so peer offline is still noticed.
    if ($SoftUntilSeconds -gt 0 -and $NowSeconds -lt $SoftUntilSeconds) {
        if (($Round % [Math]::Max(1,$StatusEveryRounds)) -eq 0) {
            return [pscustomobject]@{ Action='Status'; DelaySeconds=0 }
        }
        return [pscustomobject]@{ Action='Ping'; DelaySeconds=[Math]::Max(0,$SoftGapSeconds) }
    }
    return [pscustomobject]@{ Action='Status'; DelaySeconds=0 }
}

function Get-PeerReadiness {
    param($Status, [string]$TargetIP)
    if ($Status.BackendState -in @('NeedsLogin', 'NeedsMachineAuth')) { return 'LoginRequired' }
    if ($Status.BackendState -eq 'Stopped') { return 'Disconnected' }
    if ($Status.BackendState -ne 'Running') { return 'Starting' }
    if (-not (Test-LocalTailscaleReady $Status)) { return 'Starting' }
    if (@($Status.TailscaleIPs) -contains $TargetIP) { return 'SelfTarget' }
    $peers = @()
    if ($null -ne $Status.Peer) {
        $peers = @($Status.Peer.PSObject.Properties | ForEach-Object { $_.Value } |
            Where-Object { @($_.TailscaleIPs) -contains $TargetIP })
    }
    if ($peers.Count -eq 0) { return 'MissingPeer' }
    if ($peers[0].Online -eq $false) { return 'Offline' }
    if ($peers[0].Online -ne $true) { return 'Starting' }
    return 'Ready'
}

function Get-RefreshError {
    param([string]$Text)
    if ($Text -match '(?i)access.*denied|permission.*denied|administrator|not permitted|拒绝访问|权限') { return 'Permission' }
    if ($Text -match '(?i)unknown|unrecognized|not defined|no such|usage:') { return 'Unsupported' }
    return 'Other'
}

function Test-DirectEndpoint {
    param([string]$Endpoint)
    $hostText=''; $portText=''
    if ($Endpoint -match '^\[([^\]]+)\]:(\d+)$') { $hostText=$Matches[1]; $portText=$Matches[2] }
    elseif ($Endpoint -match '^([0-9.]+):(\d+)$') { $hostText=$Matches[1]; $portText=$Matches[2] }
    else { return $false }
    $address=$null; $port=0
    return ([Net.IPAddress]::TryParse($hostText,[ref]$address) -and [int]::TryParse($portText,[ref]$port) -and $port -ge 1 -and $port -le 65535)
}
function Clear-HelperLogs {
    param([string]$Directory,[string]$ActivePath='', [DateTime]$Now=[DateTime]::UtcNow,
          [long]$RawLimit=20971520,[long]$SummaryLimit=2097152)
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    $root=Get-Item -LiteralPath $Directory -Force
    if (($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw '日志目录不能是链接。' }
    $files=@(Get-ChildItem -LiteralPath $Directory -File -Force | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 })
    foreach ($summary in @($false,$true)) {
        $pattern='^(?:run_[0-9]{8}_[0-9]{6}_[0-9a-fA-F]{6}|daily_[0-9]{8}_[0-9a-fA-F]{32})\.log$'
        $limit=$RawLimit; $days=7
        if ($summary) { $pattern='^episode_[0-9a-fA-F-]{36}\.json$'; $limit=$SummaryLimit; $days=30 }
        $chosen=@($files | Where-Object { $_.Name -match $pattern -and $_.FullName -ne $ActivePath } | Sort-Object LastWriteTimeUtc)
        $total=0L
        foreach ($file in $chosen) { $total+=$file.Length }
        foreach ($file in $chosen) {
            if (($Now-$file.LastWriteTimeUtc).TotalDays -gt $days -or $total -gt $limit) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                $total-=$file.Length
            }
        }
    }
}
function Get-DailyLogPath {
    param([string]$Directory,[DateTime]$Now=[DateTime]::UtcNow)
    $day=$Now.ToString('yyyyMMdd')
    $files=@(Get-ChildItem -LiteralPath $Directory -File -Force | Where-Object {
        $_.Name -match ('^daily_'+$day+'_[0-9a-fA-F]{32}\.log$') -and $_.Length -lt 900000 -and ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0
    } | Sort-Object LastWriteTimeUtc -Descending)
    if ($files.Count -gt 0) { return $files[0].FullName }
    return (Join-Path $Directory ('daily_{0}_{1}.log' -f $day,[guid]::NewGuid().ToString('N')))
}
