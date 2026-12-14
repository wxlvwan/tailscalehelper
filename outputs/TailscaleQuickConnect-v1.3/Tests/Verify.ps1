param([string]$Package)
$ErrorActionPreference='Stop'
$script:Checks=0
function Assert($Condition,[string]$Name) { if (-not $Condition) { throw ('FAIL '+$Name) }; $script:Checks++; Write-Output ('PASS '+$Name) }
foreach($file in Get-ChildItem -LiteralPath $Package -Filter '*.ps1') {
 $t=$null;$e=$null;[System.Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$t,[ref]$e)|Out-Null
 Assert ($e.Count -eq 0) ('syntax '+$file.Name)
}
. (Join-Path $Package 'Logic.ps1')
function P([string]$via,[string]$delay='8ms'){ "pong from mac-mini (100.73.5.118) via $via in $delay" }
$d=((P '153.35.182.131:13310'),(P '153.35.182.131:13310'),(P '153.35.182.131:13310')) -join "`n"
$r=((P 'DERP(sfo)'),(P 'DERP(sfo)'),(P 'DERP(sfo)')) -join "`n"
$ob=Get-PathObservation $d 0
Assert ($ob.Stable -and $ob.AverageMs -eq 8) 'three valid direct samples'
Assert ((Get-ProbeDecision $ob $false $false 1) -eq 'Success') 'existing direct preserved'
Assert (-not (Get-PathObservation $d 1).Stable) 'nonzero exit not direct success'
Assert (-not (Get-PathObservation ($d+"`nFailed to load preferences.") 0).Stable) 'exit-zero error text rejected'
Assert (-not (Get-PathObservation (P '1.2.3.4:5') 0).Stable) 'partial direct insufficient'
Assert (-not (Get-PathObservation (P '999.2.3.4:5') 0).Stable) 'invalid IPv4 rejected'
Assert (-not (Test-DirectEndpoint '1.2.3.4:99999')) 'invalid port rejected'
Assert (Test-DirectEndpoint '[2001:db8::1]:41641') 'IPv6 endpoint accepted'
Assert ((ConvertTo-LatencyMs '1.411s') -eq 1411) 'seconds converted'
foreach($round in @(1,2,23)) { Assert ((Get-ProbeDecision (Get-PathObservation $r 0) $false $false $round 24) -eq 'Retry') ('relay round '+$round+' never refreshes') }
Assert ((Get-ProbeDecision (Get-PathObservation $r 0) $false $false 24 24) -eq 'Stop') 'round limit enforced'
$mix=((P 'DERP(sfo)'),(P '1.2.3.4:5'),(P '1.2.3.4:5')) -join "`n"
Assert ((Get-ProbeDecision (Get-PathObservation $mix 0) $false $false 1) -eq 'Retry') 'mixed path preserved'
$peer=((P 'peer-relay(100.73.5.10:4444)'),(P 'peer-relay(100.73.5.10:4444)'),(P 'peer-relay(100.73.5.10:4444)')) -join "`n"
Assert ((Get-ProbeDecision (Get-PathObservation $peer 0) $false $false 1) -eq 'PeerRelay') 'peer relay never direct'
function Status([bool]$online=$true,[string]$backend='Running') { [pscustomobject]@{Version='test';BackendState=$backend;TailscaleIPs=@('100.85.183.88');Peer=[pscustomobject]@{n=[pscustomobject]@{TailscaleIPs=@('100.73.5.118');Online=$online;CurAddr=''}}} }
Assert ((Get-PeerReadiness (Status) '100.73.5.118') -eq 'Ready') 'online readiness'
Assert ((Get-PeerReadiness (Status $false) '100.73.5.118') -eq 'Offline') 'offline readiness'
Assert ((Get-PeerReadiness (Status $true 'NeedsLogin') '100.73.5.118') -eq 'LoginRequired') 'login readiness'
Assert ((Get-PeerReadiness (Status) '100.85.183.88') -eq 'SelfTarget') 'self-target blocked'
Assert ((Test-LocalTailscaleReady (Status)) -eq $true) 'local backend ready when Running with CGNAT IP'
Assert ((Test-LocalTailscaleReady (Status $true 'Stopped')) -eq $false) 'stopped backend is not Ready'
$soft=Get-RetrySchedule 10 120 0 4 1
Assert ($soft.Action -eq 'Ping' -and $soft.DelaySeconds -eq 0) 'soft window schedules dense ping'
$softStatus=Get-RetrySchedule 10 120 0 4 4
Assert ($softStatus.Action -eq 'Status') 'soft window still rechecks status every fourth round'
$normal=Get-RetrySchedule 200 120 0 4 1
Assert ($normal.Action -eq 'Status') 'after soft window retry returns to status gate'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Package 'QuickConnect.ps1'),[ref]$t,[ref]$e)
$funcs=$ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]},$true)
foreach($name in @('Complete-Status','Complete-Ping','Start-Cli','Stop-Child','Schedule-Action','Save-Episode','Start-Run')) { Invoke-Expression ($funcs|Where-Object Name -eq $name).Extent.Text }
function Write-RunLog {param($Message)}
function Has-LocalNetwork { $true }
function Wait-ForReady {param($Message) $script:Recorded='Wait' }
function Finish-Run {param($Title,$Detail,$Kind='Warning') $script:Recorded='Finished';$script:Title=$Title }
function Finish-Unresolved { $script:Recorded='Unresolved' }
$script:Target='100.73.5.118';$script:Episode=$null;$script:Round=1
$script:HelperVersion='1.3';$script:PairHint='mac-v1.5+windows-v1.3';$script:SoftUntil=0;$script:BackendReadyLogged=$false
$script:Cfg=[pscustomobject]@{MaxProbeRounds=24;ReadyWaitSeconds=90;SoftWindowSeconds=120;SoftProbeGapSeconds=0}
$script:Clock=[Diagnostics.Stopwatch]::StartNew();$script:LogPath=''
$statusLabel=New-Object psobject; $detailLabel=New-Object psobject
Add-Member -InputObject $statusLabel -MemberType NoteProperty -Name Text -Value ''
Add-Member -InputObject $detailLabel -MemberType NoteProperty -Name Text -Value ''
Complete-Status ((Status)|ConvertTo-Json -Depth 8) '' 0
Assert ($script:NextAction -eq 'Ping' -and $script:NextAt -lt 1) 'ready handler immediately schedules probe'
Assert ($null -ne $script:Episode.observedOnline -and $script:Episode.rebinds -eq 0) 'one locally observed online event initialized'
Assert ($script:Episode.helperVersion -eq '1.3' -and $script:Episode.role -eq 'windows' -and $script:Episode.pairHint -eq 'mac-v1.5+windows-v1.3') 'dual-end alignment fields present'
Assert ($script:SoftUntil -gt $script:Clock.Elapsed.TotalSeconds) 'soft window armed after peer ready'
Complete-Ping $r '' 0
Assert ($script:NextAction -eq 'Ping') 'soft-window relay retry keeps probing without refresh'
Complete-Ping $d '' 0
Assert ($script:Title -eq '本轮已确认直连') 'actual direct handler'
Complete-Ping $d 'permission denied' 0
Assert ($script:Title -eq '探测命令未完成') 'error handler does not accept direct output'
$script:Recorded=''; Complete-Status ((Status $false)|ConvertTo-Json -Depth 8) '' 0
Assert ($script:Recorded -eq 'Wait') 'offline waits instead of pointless refresh'
$script:Recorded=''; Complete-Status ((Status $true 'Stopped')|ConvertTo-Json -Depth 8) '' 0
Assert ($script:Recorded -eq 'Wait') 'disconnected backend waits for VPN Ready instead of quitting'
$source=Get-Content -LiteralPath (Join-Path $Package 'QuickConnect.ps1') -Raw
Assert ($source -notmatch 'debug restun|debug rebind|Start-Cli .Restun|Start-Cli .Rebind') 'no automatic refresh execution path'
Assert ($source -notmatch "Schedule-Action 'Status' 15") 'no fixed fifteen-second startup wait'
Assert ($source -match "Schedule-Action 'Status' 2") 'ready wait uses two-second polling'
Assert ($source -match 'VPN Ready') 'ready gate mentions VPN Ready'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('windows-helper-test-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp|Out-Null
try {
 $old=Join-Path $temp 'run_20260101_010000_AAAAAA.log';[IO.File]::WriteAllText($old,'old');(Get-Item $old).LastWriteTimeUtc=[DateTime]::UtcNow.AddDays(-8)
 $keep=Join-Path $temp 'run_personal.log';[IO.File]::WriteAllText($keep,'keep');(Get-Item $keep).LastWriteTimeUtc=[DateTime]::UtcNow.AddDays(-8)
 Clear-HelperLogs $temp
 Assert (-not (Test-Path $old) -and (Test-Path $keep)) 'retention deletes only recognized old helper logs'
 $active=Join-Path $temp ('daily_'+[DateTime]::UtcNow.ToString('yyyyMMdd')+'_'+[guid]::NewGuid().ToString('N')+'.log')
 [IO.File]::WriteAllText($active,'active')
 $other=Join-Path $temp ('daily_'+[DateTime]::UtcNow.ToString('yyyyMMdd')+'_'+[guid]::NewGuid().ToString('N')+'.log')
 [IO.File]::WriteAllText($other,('x'*500))
 Clear-HelperLogs $temp $active ([DateTime]::UtcNow) 10 1000
 Assert ((Test-Path $active) -and -not (Test-Path $other)) 'capacity cleanup protects active file'
 Assert ((Get-DailyLogPath $temp) -eq $active) 'same-day log reused'
 $script:LogDir=$temp;$script:LogPath=$active
 Save-Episode 'fixture' $false
 $saved=Get-Content -LiteralPath (Join-Path $temp ('episode_'+$script:Episode.id+'.json')) -Raw|ConvertFrom-Json
 Assert ($saved.restuns -eq 0 -and $saved.rebinds -eq 0 -and $saved.within30 -eq $true) 'event summary records bounded outcome without repairs'
 $script:Episode.observedOnline=[DateTime]::UtcNow.AddHours(3).ToString('o')
 Save-Episode 'clock jump' $false
 $saved=Get-Content -LiteralPath (Join-Path $temp ('episode_'+$script:Episode.id+'.json')) -Raw|ConvertFrom-Json
 Assert ($saved.within30 -eq $true -and $saved.firstDirectAfterOnlineSeconds -ge 0) 'elapsed metric survives wall-clock timestamp jump'
 $installAST=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Package 'Install.ps1'),[ref]$t,[ref]$e)
 $payload=$installAST.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-HelperPayload'},$true)
 Invoke-Expression $payload.Extent.Text
 $store=Join-Path $temp 'installed'
 $app=Install-HelperPayload $Package $store
 Assert ((Test-Path (Join-Path $app 'Start.cmd')) -and (Test-Path (Join-Path $app 'QuickConnect.ps1'))) 'actual installer copies complete payload'
 $app=Install-HelperPayload $Package $store
 Assert (@(Get-ChildItem -LiteralPath (Join-Path $store 'Backups') -Directory).Count -eq 1) 'upgrade preserves previous payload backup'
 $incomplete=Join-Path $temp 'incomplete';New-Item -ItemType Directory -Path $incomplete|Out-Null
 $rejected=$false
 try { Install-HelperPayload $incomplete $store|Out-Null } catch {$rejected=$true}
 Assert ($rejected -and (Test-Path (Join-Path $app 'QuickConnect.ps1'))) 'incomplete package cannot replace working installation'
 $script:Cli=(Get-Process -Id $PID).Path
 Start-Cli 'Fixture' '-NoProfile -Command "[Console]::WriteLine(''out''); [Console]::Error.WriteLine(''err'')"' 10
 $limit=[DateTime]::UtcNow.AddSeconds(10)
 while((-not $script:Active.Process.HasExited -or -not $script:Active.Out.IsCompleted -or -not $script:Active.Err.IsCompleted) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 20 }
 Assert ($script:Active.Out.GetAwaiter().GetResult().Trim() -eq 'out') 'actual asynchronous child stdout'
 Assert ($script:Active.Err.GetAwaiter().GetResult().Trim() -eq 'err') 'actual asynchronous child stderr'
 Stop-Child
 Start-Cli 'Fixture' '-NoProfile -Command "Start-Sleep -Seconds 30"' 1
 $childId=$script:Active.Process.Id;Stop-Child;Start-Sleep -Milliseconds 200
 Assert ($null -eq (Get-Process -Id $childId -ErrorAction SilentlyContinue) -and $null -eq $script:Active) 'stop kills only helper child and clears active state'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
Write-Output ('TOTAL PASSED: '+$script:Checks)
