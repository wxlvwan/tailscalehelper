Tailscale 连接助手 Windows v1.3
适用：WX-JSCN；连接目标：Mac mini（100.73.5.118）。请与 Mac 直连助手 v1.5 一起使用。

安装或升级
1. 把整个ZIP包复制到WX-JSCN，完整解压。
2. 关闭旧助手窗口，双击 Install.cmd。它将程序安装到当前用户的本地应用目录，保留上一版备份。
3. 如此前已启用登录自动检查，安装器会更新现有快捷方式并保留启用状态；如未启用，在新窗口点击“设为登录后自动检查”。
4. 也可直接双击解压目录中的 Start.cmd 做一次检查；已有登录项仍须通过 Install.cmd 更新，避免继续启动旧版。

v1.3 的工作方式
- 先等本机 Tailscale VPN Ready（Backend=Running 且已有 100.x 地址），最多约 90 秒；避免 App 已开、VPN 未稳时的空探。
- 对端在线后进入约 120 秒短窗：连续探测、轮间无长等待；每 4 轮回读一次状态，防止对端离线后盲目 ping。
- 三次全部直连才显示“本轮已确认直连”；混合路径、专用中继、错误输出和超时均不会冒报成功。
- Windows本端只做主动探测，不执行restun或rebind。自动修复仍由 Mac v1.5 负责。
- 事件摘要含 helperVersion=1.3、role=windows、pairHint=mac-v1.5+windows-v1.3、backendReadyAfterStartSeconds、softRetries。

日志与统计
位置：%LOCALAPPDATA%\TailscaleQuickConnect\Logs
原始日志按天复用并轮转；上线事件摘要保留 30 天。只清理助手目录内符合命名规则的日志。日志不上传。

验证与限制
本机 Verify.ps1 覆盖就绪门闩、短窗重试与双端对齐字段。Windows 窗口与登录启动仍须在 WX-JSCN 现场确认。
无法控制单位网关，不能保证提升真实打洞成功率。请与 Mac v1.5 配合，勿同时运行旧 Windows 助手。

如需恢复：关闭助手，保留 Logs，把 %LOCALAPPDATA%\TailscaleQuickConnect\Backups 下对应旧版文件复制回 App 目录。
