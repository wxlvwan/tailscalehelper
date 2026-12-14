#Requires -Version 5.1
$ErrorActionPreference='Stop'
function Install-HelperPayload {
    param([string]$Source,[string]$Store)
    $app=Join-Path $Store 'App'
    $names=@('QuickConnect.ps1','Logic.ps1','settings.json','Start.cmd')
    foreach($name in $names) { if(-not (Test-Path -LiteralPath (Join-Path $Source $name) -PathType Leaf)){throw ('安装文件不完整：'+$name)} }
    $stage=Join-Path $Store ('Stage-'+[guid]::NewGuid().ToString('N'))
    $backup=$null
    try {
        [void](New-Item -ItemType Directory -Force -Path $stage)
        foreach($name in $names) { Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $stage $name) -Force }
        if(Test-Path -LiteralPath $app) {
            $backups=Join-Path $Store 'Backups';[void](New-Item -ItemType Directory -Force -Path $backups)
            $backup=Join-Path $backups ([guid]::NewGuid().ToString('N'))
            Move-Item -LiteralPath $app -Destination $backup
        }
        Move-Item -LiteralPath $stage -Destination $app
    } catch {
        if($backup -and (Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $app)) { Move-Item -LiteralPath $backup -Destination $app }
        throw
    } finally { if(Test-Path -LiteralPath $stage){Remove-Item -LiteralPath $stage -Recurse -Force} }
    return $app
}
$store=Join-Path $env:LOCALAPPDATA 'TailscaleQuickConnect'
$app=Join-Path $store 'App'
$mutex=New-Object Threading.Mutex($false,'Local\TailscaleQuickConnect_100735118')
$owns=$false
try {
    try { $owns=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owns=$true }
    if (-not $owns) { throw '请先关闭已有连接助手窗口，再重新运行安装。' }
    $app=Install-HelperPayload $PSScriptRoot $store
    $linkPath=Join-Path ([Environment]::GetFolderPath('Startup')) 'Tailscale Quick Connect.lnk'
    if (Test-Path -LiteralPath $linkPath) {
        $shell=New-Object -ComObject WScript.Shell
        $link=$shell.CreateShortcut($linkPath)
        $link.TargetPath=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $link.Arguments='-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "'+(Join-Path $app 'QuickConnect.ps1')+'" -OnLogon'
        $link.WorkingDirectory=$app;$link.Save()
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($link)
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
    Write-Host ('已更新到 Windows v1.1：'+$app)
    Write-Host '保留原有登录启动状态；本端仅主动探测，不自动重绑。'
} finally { if($owns){$mutex.ReleaseMutex()};$mutex.Dispose() }
Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -STA -ExecutionPolicy Bypass -File "'+(Join-Path $app 'QuickConnect.ps1')+'"') -WorkingDirectory $app
