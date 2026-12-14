# Tailscale 直连助手

Mac / Windows 配套工具：在困难 NAT 下加快发现与确认直连；**不**替代 Tailscale 本身连网。

## 当前版本

| 端 | 版本 | 目录 / 包 |
|---|---|---|
| Mac | **1.5** | `outputs/TailscaleMacHelper-v1.5/` · `outputs/Tailscale直连助手_Mac_v1.5.zip` |
| Windows | **1.3** | `outputs/TailscaleQuickConnect-v1.3/` · `outputs/Tailscale连接助手_Windows_v1.3.zip` |

双端对齐标记：`mac-v1.5+windows-v1.3`。

## 安装摘要

**Mac（Apple 芯片，macOS 13+）**

1. 解压 `Tailscale直连助手_Mac_v1.5.zip`
2. 退出旧助手后双击 `安装或更新.command`
3. 建议开启：持续守护、自动修复、路由器出口监测；可自行加入登录项

**Windows（WX-JSCN）**

1. 解压 `Tailscale连接助手_Windows_v1.3.zip`
2. 双击 **`Install.cmd`**（写入 `%LOCALAPPDATA%\TailscaleQuickConnect\App`，更新登录启动）
3. 需要时点击「设为登录后自动检查」

仅双击 ZIP 内 `Start.cmd` 只会跑解压目录，**不会**更新已安装的登录项副本。

## 分工

- **Windows**：等本机 Tailscale VPN Ready 后短窗主动探测；不执行 restun/rebind
- **Mac**：持续守护、出口重探测、短窗密集探测、有限重绑；困难映射下暂缓重绑

## 构建与测试

```bash
# Mac
cd outputs/TailscaleMacHelper-v1.5
zsh test.sh
zsh build.sh

# Windows（需 PowerShell）
pwsh -File outputs/TailscaleQuickConnect-v1.3/Tests/Verify.ps1 -Package outputs/TailscaleQuickConnect-v1.3
```

## 说明文档

- `outputs/Tailscale助手_v1.5升级交付_20261213.md`
- `outputs/Tailscale助手_Windows_v1.3升级交付_20261213.md`
