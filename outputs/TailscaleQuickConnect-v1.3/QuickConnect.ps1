#Requires -Version 5.1
param([switch]$OnLogon)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Logic.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$script:Cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$ip = $null
if (-not [Net.IPAddress]::TryParse([string]$script:Cfg.TargetIP, [ref]$ip)) { throw '目标 IP 配置无效。' }
$bytes = $ip.GetAddressBytes()
if ($bytes.Length -ne 4 -or $bytes[0] -ne 100 -or $bytes[1] -lt 64 -or $bytes[1] -gt 127) { throw '目标必须是 Tailscale 的 100.64.0.0/10 IPv4 地址。' }
if ([int]$script:Cfg.MaxRuntimeSeconds -lt 60 -or [int]$script:Cfg.MaxRuntimeSeconds -gt 300) { throw '运行时限应为 60–300 秒。' }
if ([int]$script:Cfg.MaxProbeRounds -lt 3 -or [int]$script:Cfg.MaxProbeRounds -gt 40) { throw '检测轮数应为 3–40。' }
if ($null -eq $script:Cfg.ReadyWaitSeconds) { $script:Cfg | Add-Member -NotePropertyName ReadyWaitSeconds -NotePropertyValue 90 }
if ($null -eq $script:Cfg.SoftWindowSeconds) { $script:Cfg | Add-Member -NotePropertyName SoftWindowSeconds -NotePropertyValue 120 }
if ($null -eq $script:Cfg.SoftProbeGapSeconds) { $script:Cfg | Add-Member -NotePropertyName SoftProbeGapSeconds -NotePropertyValue 0 }
if ([int]$script:Cfg.ReadyWaitSeconds -lt 30 -or [int]$script:Cfg.ReadyWaitSeconds -gt 180) { throw '就绪等待应为 30–180 秒。' }
if ([int]$script:Cfg.SoftWindowSeconds -lt 30 -or [int]$script:Cfg.SoftWindowSeconds -gt 180) { throw '短窗时长应为 30–180 秒。' }
if ([int]$script:Cfg.SoftProbeGapSeconds -lt 0 -or [int]$script:Cfg.SoftProbeGapSeconds -gt 5) { throw '短窗探测间隔应为 0–5 秒。' }
$script:Target = $ip.ToString()
$script:PairHint = 'mac-v1.5+windows-v1.3'
$script:HelperVersion = '1.3'
$script:Cli = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
if (-not (Test-Path -LiteralPath $script:Cli)) {
    $found = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($null -ne $found) { $script:Cli = $found.Source }
}
$script:Store = Join-Path $env:LOCALAPPDATA 'TailscaleQuickConnect'
$script:LogDir = Join-Path $script:Store 'Logs'
[void](New-Item -ItemType Directory -Force -Path $script:LogDir)
if (((Get-Item -LiteralPath $script:LogDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw '日志目录不能是链接。' }
$script:StartupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'Tailscale Quick Connect.lnk'
$script:Mutex = New-Object Threading.Mutex($false, 'Local\TailscaleQuickConnect_100735118')
$script:OwnsMutex = $false
try { $script:OwnsMutex = $script:Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $script:OwnsMutex = $true }
if (-not $script:OwnsMutex) {
    [void][Windows.Forms.MessageBox]::Show('检查工具已经在运行，请查看已打开的窗口。', 'Tailscale 连接助手')
    $script:Mutex.Dispose()
    exit 0
}

$form = New-Object Windows.Forms.Form
$form.Text = 'Tailscale 连接助手 1.3'
$form.ClientSize = New-Object Drawing.Size(740, 520)
$form.MinimumSize = New-Object Drawing.Size(756, 559)
$form.StartPosition = 'CenterScreen'
$form.AutoScaleMode = 'Dpi'
$form.Font = New-Object Drawing.Font('Microsoft YaHei UI', 10)
$form.BackColor = [Drawing.Color]::FromArgb(247,249,252)
$title = New-Object Windows.Forms.Label
$title.Text = 'Tailscale 就绪后，短窗主动探测'
$title.Font = New-Object Drawing.Font('Microsoft YaHei UI', 18, [Drawing.FontStyle]::Bold)
$title.SetBounds(24,20,690,40)
$form.Controls.Add($title)
$targetLabel = New-Object Windows.Forms.Label
$targetLabel.Text = ('连接目标：{0}   {1}' -f $script:Cfg.TargetLabel, $script:Target)
$targetLabel.SetBounds(26,66,685,27)
$form.Controls.Add($targetLabel)
$statusLabel = New-Object Windows.Forms.Label
$statusLabel.Text = '准备检查…'
$statusLabel.Font = New-Object Drawing.Font('Microsoft YaHei UI', 13, [Drawing.FontStyle]::Bold)
$statusLabel.SetBounds(25,108,685,34)
$form.Controls.Add($statusLabel)
$detailLabel = New-Object Windows.Forms.Label
$detailLabel.SetBounds(26,148,684,48)
$form.Controls.Add($detailLabel)
$progress = New-Object Windows.Forms.ProgressBar
$progress.SetBounds(26,205,685,8)
$progress.Style = 'Marquee'
$form.Controls.Add($progress)
$logBox = New-Object Windows.Forms.TextBox
$logBox.SetBounds(26,228,685,174)
$logBox.Multiline = $true
$logBox.ReadOnly = $true
$logBox.ScrollBars = 'Vertical'
$logBox.BackColor = [Drawing.Color]::White
$logBox.Anchor = 'Top, Bottom, Left, Right'
$form.Controls.Add($logBox)
$runButton = New-Object Windows.Forms.Button
$runButton.Text = '正在检查'
$runButton.SetBounds(26,420,138,38)
$runButton.Anchor = 'Bottom, Left'
$runButton.Enabled = $false
$form.Controls.Add($runButton)
$cancelButton = New-Object Windows.Forms.Button
$cancelButton.Text = '停止检查'
$cancelButton.SetBounds(174,420,105,38)
$cancelButton.Anchor = 'Bottom, Left'
$form.Controls.Add($cancelButton)
$logsButton = New-Object Windows.Forms.Button
$logsButton.Text = '打开日志'
$logsButton.SetBounds(289,420,105,38)
$logsButton.Anchor = 'Bottom, Left'
$form.Controls.Add($logsButton)
$startupButton = New-Object Windows.Forms.Button
$startupButton.SetBounds(404,420,307,38)
$startupButton.Anchor = 'Bottom, Left'
$form.Controls.Add($startupButton)
$foot = New-Object Windows.Forms.Label
$foot.Text = '本端仅探测，对齐 Mac v1.5；就绪后短窗连探；自动修复由 Mac 负责。'
$foot.SetBounds(26,474,685,25)
$foot.Anchor = 'Bottom, Left'
$foot.ForeColor = [Drawing.Color]::DimGray
$form.Controls.Add($foot)


$script:Active=$null; $script:Running=$false; $script:Clock=New-Object Diagnostics.Stopwatch
$script:NextAction=$null; $script:NextAt=0.0; $script:Round=0
$script:LogPath=''; $script:Episode=$null; $script:OnlineElapsed=0.0; $script:LastMode='Unknown'; $script:LastReadyMessage=''
$script:SoftUntil=0.0; $script:BackendReadyLogged=$false
function Write-RunLog {
    param([string]$Message)
    if ($Message.Length -gt 4000) { $Message=$Message.Substring(0,4000)+' [输出已截断]' }
    $line='[{0}] {1}' -f ([DateTime]::UtcNow.ToString('o')),$Message
    $logBox.AppendText($line+[Environment]::NewLine)
    if ($logBox.TextLength -gt 60000) { $logBox.Text=$logBox.Text.Substring($logBox.TextLength-35000) }
    try {
        if (-not $script:LogPath -or ((Test-Path -LiteralPath $script:LogPath) -and (Get-Item -LiteralPath $script:LogPath).Length -gt 1000000)) {
            $script:LogPath=Get-DailyLogPath $script:LogDir
            Clear-HelperLogs $script:LogDir $script:LogPath
        }
        [IO.File]::AppendAllText($script:LogPath,$line+[Environment]::NewLine,(New-Object Text.UTF8Encoding($true)))
    } catch { $script:LogPath=''; $logBox.AppendText('日志无法写入，请保留窗口记录。'+[Environment]::NewLine) }
}
function Save-Episode {
    param([string]$Reason,[bool]$Censored=$false)
    if ($null -eq $script:Episode) { return }
    $e=$script:Episode; $e.finishedReason=$Reason; $e.censored=$Censored
    $elapsed=$script:Clock.Elapsed.TotalSeconds-$script:OnlineElapsed
    foreach ($seconds in @(30,60,120)) {
        $value=$null
        if ($null -ne $e.firstDirect) { $value=($e.firstDirectAfterOnlineSeconds -le $seconds) }
        elseif ($elapsed -ge $seconds) { $value=$false }
        $e.('within'+$seconds)=$value
    }
    try {
        $path=Join-Path $script:LogDir ('episode_'+$e.id+'.json')
        if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw '摘要路径不能是链接。' }
        [IO.File]::WriteAllText($path,($e|ConvertTo-Json -Depth 5),(New-Object Text.UTF8Encoding($true)))
        Clear-HelperLogs $script:LogDir $script:LogPath
    } catch { Write-RunLog ('统计保存失败：'+$_.Exception.Message) }
}
function Stop-Child {
    if ($null -eq $script:Active) { return }
    try { if (-not $script:Active.Process.HasExited) { $script:Active.Process.Kill() } } catch { }
    $script:Active.Process.Dispose(); $script:Active=$null
}
function Finish-Run {
    param([string]$Title,[string]$Detail,[string]$Kind='Warning')
    Stop-Child; $script:Running=$false; $script:NextAction=$null
    Save-Episode $Title ($Title -match '停止|关闭|错误|超时|未就绪')
    $script:Clock.Stop()
    $statusLabel.Text=$Title; $detailLabel.Text=$Detail
    $statusLabel.ForeColor=[Drawing.Color]::DarkOrange
    if ($Kind -eq 'Success') { $statusLabel.ForeColor=[Drawing.Color]::FromArgb(0,116,75) }
    if ($Kind -eq 'Error') { $statusLabel.ForeColor=[Drawing.Color]::DarkRed }
    $progress.Style='Blocks'; $progress.Value=100
    $runButton.Text='再检查一次'; $runButton.Enabled=$true; $cancelButton.Enabled=$false
    Write-RunLog ($Title+'。'+$Detail)
    Write-RunLog ('本次耗时{0}秒；本端未执行连接刷新。' -f [math]::Round($script:Clock.Elapsed.TotalSeconds,1))
}
function Schedule-Action {
    param([string]$Action,[int]$DelaySeconds=0)
    $script:NextAction=$Action; $script:NextAt=$script:Clock.Elapsed.TotalSeconds+$DelaySeconds
}
function Start-Cli {
    param([string]$Kind,[string]$Arguments,[int]$TimeoutSeconds)
    # Only these two commands can be launched; there is no refresh fallback.
    if ($Kind -notin @('Status','Ping','Fixture')) { throw '不支持的命令类型。' }
    $psi=New-Object Diagnostics.ProcessStartInfo
    $psi.FileName=$script:Cli; $psi.Arguments=$Arguments; $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
    $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
    $psi.StandardOutputEncoding=[Text.Encoding]::UTF8; $psi.StandardErrorEncoding=[Text.Encoding]::UTF8
    $proc=New-Object Diagnostics.Process; $proc.StartInfo=$psi; [void]$proc.Start()
    $script:Active=[pscustomobject]@{Kind=$Kind;Process=$proc;Out=$proc.StandardOutput.ReadToEndAsync();Err=$proc.StandardError.ReadToEndAsync();Deadline=($script:Clock.Elapsed.TotalSeconds+$TimeoutSeconds)}
}
function Wait-ForReady {
    param([string]$Message)
    $limit=[int]$script:Cfg.ReadyWaitSeconds
    if ($script:Clock.Elapsed.TotalSeconds -ge $limit) { Finish-Run '网络或服务尚未就绪' ($Message+'。请确认联网和Tailscale已连接。'); return }
    $detailLabel.Text=$Message
    if ($script:LastReadyMessage -ne $Message) { Write-RunLog $Message; $script:LastReadyMessage=$Message }
    Schedule-Action 'Status' 2
}
function Complete-Status {
    param([string]$Out,[string]$Err,[int]$Code)
    if ($Code -ne 0) { Wait-ForReady '暂时无法读取Tailscale服务'; return }
    try { $st=$Out|ConvertFrom-Json } catch { Wait-ForReady '等待有效的Tailscale状态'; return }
    if (-not (Has-LocalNetwork)) { Wait-ForReady '等待Windows获得可用网络'; return }
    if (-not (Test-LocalTailscaleReady $st)) {
        if ($st.BackendState -in @('NeedsLogin', 'NeedsMachineAuth')) { Finish-Run '需要登录或授权' '请在Tailscale完成登录或设备授权。' 'Error'; return }
        Wait-ForReady '等待本机Tailscale连接完成（VPN Ready）'; return
    }
    if (-not $script:BackendReadyLogged) {
        $script:BackendReadyLogged=$true
        Write-RunLog ('本机Tailscale已Ready；Backend='+$st.BackendState+'；开始确认对端。')
    }
    $ready=Get-PeerReadiness $st $script:Target
    switch ($ready) {
        'LoginRequired' { Finish-Run '需要登录或授权' '请在Tailscale完成登录或设备授权。' 'Error'; return }
        'Disconnected' { Wait-ForReady '等待本机Tailscale连接完成（VPN Ready）'; return }
        'SelfTarget' { Finish-Run '这台电脑就是连接目标' '请在WX-JSCN运行本工具。' 'Error'; return }
        'Offline' { Wait-ForReady 'Mac mini当前离线，等待上线'; return }
        'MissingPeer' { Wait-ForReady '等待同步Mac mini设备信息'; return }
        'Starting' { Wait-ForReady '等待Tailscale完成启动'; return }
    }
    if ($null -eq $script:Episode) {
        $script:OnlineElapsed=$script:Clock.Elapsed.TotalSeconds
        $script:SoftUntil=$script:Clock.Elapsed.TotalSeconds+[double]$script:Cfg.SoftWindowSeconds
        $script:Episode=[pscustomobject]@{
            id=[guid]::NewGuid().ToString(); helperVersion=$script:HelperVersion; role='windows'; pairHint=$script:PairHint;
            targetIP=$script:Target; targetLabel=[string]$script:Cfg.TargetLabel; tailscaleVersion=[string]$st.Version;
            observedOnline=[DateTime]::UtcNow.ToString('o'); backendReadyAfterStartSeconds=[math]::Round($script:OnlineElapsed,1);
            softWindowSeconds=[int]$script:Cfg.SoftWindowSeconds; firstProbe=$null; firstDirect=$null; confirmedDirect=$null;
            firstDirectAfterOnlineSeconds=$null; probeAfterOnlineSeconds=$null;
            restuns=0; rebinds=0; samples=0; directSamples=0; softRetries=0;
            within30=$null; within60=$null; within120=$null; finishedReason=$null; censored=$false
        }
        Write-RunLog ('Windows网络及Tailscale已就绪，Mac在线；助手'+$script:HelperVersion+'；双端对齐 '+$script:PairHint+'；短窗'+[int]$script:Cfg.SoftWindowSeconds+'秒；Tailscale '+$st.Version)
        $statusLabel.Text='已就绪，短窗主动探测'
        $detailLabel.Text=('对端在线后开始连续探测，短窗约{0}秒。' -f [int]$script:Cfg.SoftWindowSeconds)
    }
    Schedule-Action 'Ping'
}
function Complete-Ping {
    param([string]$Out,[string]$Err,[int]$Code)
    $text=($Out+[Environment]::NewLine+$Err).Trim(); Write-RunLog $text
    if ($text -match '(?i)unknown command|unrecognized|usage:|failed to load preferences|permission denied') { Finish-Run '探测命令未完成' '命令错误，本次已停止。' 'Error'; return }
    $ob=Get-PathObservation $text $Code; $script:LastMode=$ob.Mode
    if ($null -ne $script:Episode) {
        $script:Episode.samples+=$ob.Count; $script:Episode.directSamples+=$ob.DirectCount
        if ($Code -eq 0 -and $ob.DirectCount -gt 0 -and [string]::IsNullOrEmpty($Err) -and $null -eq $script:Episode.firstDirect) { $script:Episode.firstDirect=[DateTime]::UtcNow.ToString('o'); $script:Episode.firstDirectAfterOnlineSeconds=$script:Clock.Elapsed.TotalSeconds-$script:OnlineElapsed }
    }
    Write-RunLog ('第{0}组：{1}，回应{2}/3，平均{3}毫秒。' -f $script:Round,$ob.Mode,$ob.Count,$ob.AverageMs)
    if ($null -ne $script:Episode -and $ob.Stable -and [string]::IsNullOrEmpty($Err)) { $script:Episode.confirmedDirect=[DateTime]::UtcNow.ToString('o') }
    $decision=Get-ProbeDecision $ob $false $false $script:Round ([int]$script:Cfg.MaxProbeRounds)
    if (-not [string]::IsNullOrEmpty($Err) -or $Code -ne 0) { $decision='Retry'; if ($script:Round -ge [int]$script:Cfg.MaxProbeRounds) { $decision='Stop' } }
    switch ($decision) {
        'Success' { if ($null -ne $script:Episode) { $script:Episode.confirmedDirect=[DateTime]::UtcNow.ToString('o') }; Finish-Run '本轮已确认直连' ('三次均直连，平均{0}毫秒；后续稳定性由Mac助手观察。' -f $ob.AverageMs) 'Success' }
        'DirectSlow' { Finish-Run '已经直连，延迟仍偏高' ('平均{0}毫秒，保持连接。' -f $ob.AverageMs) }
        'PeerRelay' { Finish-Run '通过专用中继连接' '保持现有路径；专用中继不等于直连。' }
        'Stop' { Finish-Unresolved }
        default {
            $plan=Get-RetrySchedule $script:Clock.Elapsed.TotalSeconds $script:SoftUntil ([int]$script:Cfg.SoftProbeGapSeconds) 4 $script:Round
            if ($null -ne $script:Episode -and $plan.Action -eq 'Ping') { $script:Episode.softRetries++ }
            Schedule-Action $plan.Action ([int]$plan.DelaySeconds)
        }
    }
}
function Finish-Unresolved { Finish-Run '暂未确认直连' '本端有限探测已结束；Mac助手可继续守护，日志已留在本机。' }
function Start-Run {
    Stop-Child; $script:Round=0; $script:Episode=$null; $script:LastReadyMessage=''; $script:SoftUntil=0.0; $script:BackendReadyLogged=$false
    Clear-HelperLogs $script:LogDir; $script:LogPath=Get-DailyLogPath $script:LogDir
    $logBox.Clear(); $script:Clock.Restart(); $script:Running=$true
    $runButton.Enabled=$false; $runButton.Text='正在检查'; $cancelButton.Enabled=$true
    $statusLabel.Text='等待Tailscale就绪'; $detailLabel.Text='本端不刷新连接；VPN Ready 且对端在线后再短窗探测。'; $progress.Style='Marquee'
    Write-RunLog ('助手'+$script:HelperVersion+'；程序{0}；目标{1}；登录启动={2}；就绪等待{3}秒；短窗{4}秒；本端仅探测，对齐Mac v1.5。' -f $PSScriptRoot,$script:Target,$OnLogon,[int]$script:Cfg.ReadyWaitSeconds,[int]$script:Cfg.SoftWindowSeconds)
    if (-not (Test-Path -LiteralPath $script:Cli)) { Finish-Run '没有找到Tailscale' '安装并登录Tailscale后重试。' 'Error'; return }
    Schedule-Action 'Status'
}
function Has-LocalNetwork {
    foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up) { continue }
        if ($nic.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
        if ($nic.Name -match '(?i)tailscale' -or $nic.Description -match '(?i)tailscale') { continue }
        try {
            foreach ($gateway in $nic.GetIPProperties().GatewayAddresses) {
                if ($gateway.Address.ToString() -notin @('0.0.0.0','::') -and $gateway.Address.AddressFamily -in @([Net.Sockets.AddressFamily]::InterNetwork,[Net.Sockets.AddressFamily]::InterNetworkV6)) { return $true }
            }
        } catch { }
    }
    return $false
}
function Update-StartupText {
    if (Test-Path -LiteralPath $script:StartupLink) { $startupButton.Text = '取消登录后自动检查' }
    else { $startupButton.Text = '设为登录后自动检查' }
}
function Toggle-Startup {
    if (Test-Path -LiteralPath $script:StartupLink) {
        Remove-Item -LiteralPath $script:StartupLink -Force
        Write-RunLog '已取消登录后自动检查，仍可手动双击运行。'
        Update-StartupText
        return
    }
    $appDir = Join-Path $script:Store 'App'
    [void](New-Item -ItemType Directory -Force -Path $appDir)
    foreach ($name in @('QuickConnect.ps1','Logic.ps1','settings.json','Start.cmd')) {
        $src = Join-Path $PSScriptRoot $name
        $dst = Join-Path $appDir $name
        if ([IO.Path]::GetFullPath($src) -ne [IO.Path]::GetFullPath($dst)) { Copy-Item -LiteralPath $src -Destination $dst -Force }
    }
    $shell = New-Object -ComObject WScript.Shell
    [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $script:StartupLink))
    $link = $shell.CreateShortcut($script:StartupLink)
    $link.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $link.Arguments = '-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $appDir 'QuickConnect.ps1') + '" -OnLogon'
    $link.WorkingDirectory = $appDir
    if (Test-Path -LiteralPath $script:Cli) { $link.IconLocation = $script:Cli + ',0' }
    $link.Description = '登录 Windows 后运行一次有时限的 Tailscale 连接检查'
    $link.Save()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($link)
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    Write-RunLog '已设置：下次登录 Windows 后自动检查一次；先等 VPN Ready，再短窗探测。'
    Update-StartupText
}


$timer=New-Object Windows.Forms.Timer; $timer.Interval=250
$timer.Add_Tick({
    if (-not $script:Running) { return }
    try {
        if ($script:Clock.Elapsed.TotalSeconds -ge [int]$script:Cfg.MaxRuntimeSeconds) { Finish-Unresolved; return }
        if ($null -ne $script:Active) {
            $a=$script:Active
            if ($script:Clock.Elapsed.TotalSeconds -ge $a.Deadline) { Stop-Child; Write-RunLog ('命令超时：'+$a.Kind); Wait-ForReady '暂未获得服务或路径回应'; return }
            if (-not $a.Process.HasExited -or -not $a.Out.IsCompleted -or -not $a.Err.IsCompleted) { return }
            $out=$a.Out.GetAwaiter().GetResult(); $err=$a.Err.GetAwaiter().GetResult(); $code=$a.Process.ExitCode
            $a.Process.Dispose(); $script:Active=$null
            switch ($a.Kind) { 'Status' { Complete-Status $out $err $code }; 'Ping' { Complete-Ping $out $err $code } }
            return
        }
        if ($null -eq $script:NextAction -or $script:Clock.Elapsed.TotalSeconds -lt $script:NextAt) { return }
        $action=$script:NextAction; $script:NextAction=$null
        if ($action -eq 'Status') { Start-Cli 'Status' 'status --json' 8 }
        elseif ($action -eq 'Ping') {
            $script:Round++
            if ($script:Round -gt [int]$script:Cfg.MaxProbeRounds) { Finish-Unresolved; return }
            if ($null -ne $script:Episode -and $null -eq $script:Episode.firstProbe) { $script:Episode.firstProbe=[DateTime]::UtcNow.ToString('o'); $script:Episode.probeAfterOnlineSeconds=$script:Clock.Elapsed.TotalSeconds-$script:OnlineElapsed }
            Start-Cli 'Ping' ('ping --c 3 --until-direct=false --timeout=2s '+$script:Target) 12
        }
    } catch { Finish-Run '检查遇到错误' $_.Exception.Message 'Error' }
})
$runButton.Add_Click({ Start-Run }); $cancelButton.Add_Click({ Finish-Run '已停止检查' 'Tailscale保持原有连接。' })
$logsButton.Add_Click({ Start-Process explorer.exe -ArgumentList ('"'+$script:LogDir+'"') })
$startupButton.Add_Click({ try { Toggle-Startup } catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,'未能设置自动检查') } })
$form.Add_Shown({ Start-Run; $timer.Start() })
$form.Add_FormClosing({ if ($script:Running) { Save-Episode '窗口关闭' $true }; $timer.Stop(); Stop-Child })
Update-StartupText
try { [void]$form.ShowDialog() }
finally { $timer.Dispose(); Stop-Child; if ($script:OwnsMutex) { $script:Mutex.ReleaseMutex() }; $script:Mutex.Dispose(); $form.Dispose() }
