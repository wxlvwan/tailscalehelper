# Windows 连接助手 v1.3 升级交付

日期：2026-12-13。配合 Mac 直连助手 v1.5（pairHint 同步为 `mac-v1.5+windows-v1.3`）。

## 改了什么

- **VPN Ready 门闩**：本机 `Backend=Running` 且已有 100.x 地址后才探对端；登录后 Tailscale 未连稳时等待（默认 90 秒），不再立刻报“尚未连接”退出。
- **短窗密集探测**：对端在线后约 120 秒内连续探测；每 4 轮回读 status。
- episode 增加 `backendReadyAfterStartSeconds`、`softRetries`；版本与 pairHint 升级。
- **仍不** restun/rebind。

## 验证

- `Tests/Verify.ps1`：**51** 项通过。
- Mac 回归 238 项通过；Mac ZIP 仅同步 pairHint 文案。

## 文件

- Windows：`outputs/Tailscale连接助手_Windows_v1.3.zip`
- 目录：`outputs/TailscaleQuickConnect-v1.3`
- Mac（可选重装以对齐 pairHint）：`outputs/Tailscale直连助手_Mac_v1.5.zip`

## 安装

WX-JSCN：退出旧助手 → 解压 → `Install.cmd` → 保持“登录后自动检查”。勿与旧 1.1/1.2 同时跑。
