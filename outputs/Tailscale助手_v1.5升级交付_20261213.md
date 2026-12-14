# Mac v1.5 + Windows v1.2 升级交付

日期：2026-12-13。目标：加快有机会打洞时的触发与确认，不提高 rebind 频率。

## 改了什么

### Mac v1.5
- WAN / 对端上线 / 物理网切换 / 候选端点变化后开启约 120 秒短窗；窗内失败约 12 秒再快速探测。
- restun 后增加单次短探测首包捕捉，再三次确认。
- netcheck 确认目标相关映射后，本轮暂缓 rebind；中继可通时提示“连接可用，尚未确认直连”。
- episode 增加 `helperVersion`、`role`、`pairHint`、短窗/端点/首包/跳过重绑计数。
- 全局限额与冷却不变。

### Windows v1.2
- 就绪轮询 3 秒改为 2 秒。
- episode 对齐字段：`role=windows`、`pairHint=mac-v1.5+windows-v1.2`。
- 仍只探测，不执行 restun/rebind。

## 验证

- Mac：Legacy 68 + Upgrade 170 = **238** 项通过；正式构建版本号 1.5，签名校验通过。
- Windows：`Tests/Verify.ps1` **43** 项通过（含双端对齐字段与 2 秒就绪轮询）。
- 未强制拨号/真机双端联调；自然开机后用两端 episode 对照 30/60/120 秒直连率。

## 文件

- Mac 包：`outputs/Tailscale直连助手_Mac_v1.5.zip`
- Mac 目录：`outputs/TailscaleMacHelper-v1.5`
- Windows 包：`outputs/Tailscale连接助手_Windows_v1.2.zip`
- Windows 目录：`outputs/TailscaleQuickConnect-v1.2`

## 安装

1. Mac：退出旧助手 → 解压 Mac ZIP → 双击 `安装或更新.command`。
2. WX-JSCN：解压 Windows ZIP → `Install.cmd` → 启用“登录后自动检查”。
3. 验收：下几次自然开机记录两端首次直连是否落入 30/60/120 秒窗口；短窗日志应出现“短窗密集探测 / 首包捕捉 / 端点变化”。
