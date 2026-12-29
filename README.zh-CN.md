<p align="center">
  <img src="docs/assets/macremote-icon.png" alt="MacRemote" width="96">
</p>

<h1 align="center">MacRemote</h1>
<p align="center"><strong>双向原生 macOS 远程桌面（标准 RDP 服务端 + 客户端一体化）。</strong></p>
<p align="center">
  既可以用 Windows 自带 <code>mstsc</code> 直接连上你的 Mac，也可以从 Mac 原生远控 Windows 或其他 Mac。<br>
  标准 RDP 协议，不用注册云账号，不需要中转服务器。
</p>

<p align="center">
  <a href="https://github.com/ahang39/MacRemote/releases/latest"><img src="https://img.shields.io/badge/release-v0.9.6-D48752" alt="v0.9.6"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-444444?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-%26%20Intel-444444" alt="Apple Silicon and Intel">
  <a href="https://github.com/ahang39/MacRemote/actions/workflows/source-checks.yml"><img src="https://github.com/ahang39/MacRemote/actions/workflows/source-checks.yml/badge.svg" alt="源码检查"></a>
</p>
<p align="center">
  <a href="https://github.com/ahang39/MacRemote/releases/latest"><strong>下载 MacRemote</strong></a>
  &nbsp;·&nbsp; <a href="#下载安装">下载安装</a>
  &nbsp;·&nbsp; <a href="#原生-rdp-客户端connect">原生客户端</a>
  &nbsp;·&nbsp; <a href="#主要功能">主要功能</a>
  &nbsp;·&nbsp; <a href="README.md">English</a>
</p>

<p align="center">
  <a href="docs/assets/macremote-settings.png"><img src="docs/assets/macremote-settings.png" width="350" alt="MacRemote 共享此 Mac 菜单栏界面：实时速率、高/低带宽模式、远程音量与 HiDPI 缩放"></a>
  &nbsp;&nbsp;
  <a href="docs/assets/macremote-connect.png"><img src="docs/assets/macremote-connect.png" width="350" alt="MacRemote 连接页面：已保存设备、可折叠新建连接、Windows 账号预设与默认 RDP 打开方式开关"></a>
</p>
<p align="center"><sub>克制的单入口菜单栏界面 · <strong>Share this Mac</strong>（被控端服务）与 <strong>Connect</strong>（原生远控客户端）</sub></p>

## 为什么选择 MacRemote？

一个自包含原生 Mac 应用，同时解决**被 Windows 远控**与**从 Mac 远控 Windows / Mac**两件事：

- **Windows 零额外客户端（共享此 Mac）。** 直接打开 Windows 自带 `mstsc` 连接你当前已登录的 Mac 桌面，走 TLS + macOS PAM 认证，支持独立 Retina HiDPI 缩放、无损/压缩音频与 Karabiner 规则兼容。
- **原生远控 Windows 与其他 Mac（连接）。** 内置独立进程客户端 `MacRemoteClient.app`（Metal + VideoToolbox `AVC444v2` 硬解），关闭或重启远程窗口完全不影响本机 `macremote-server` 持续运行。
- **双端统一高/低带宽模式。** 被控端和控制端统一提供 **High Bandwidth**（高画质高流畅）与 **Low Bandwidth**（低流量流畅），支持在线实时切换。
- **可控接管 `.rdp` 与 `rdp://`。** 菜单栏一键切换 MacRemote 为系统默认 RDP 打开方式（或一键还原 Windows App），对非白名单主机弹安全确认，禁止静默挂载本地磁盘。
- **开箱即用。** 双架构（Apple Silicon / Intel）独立打包，内置隔离的 Server / Client 两套 FreeRDP 3.35.1 运行时，无需安装 Homebrew。

## 下载安装

**最新版本：[v0.9.6](https://github.com/ahang39/MacRemote/releases/tag/v0.9.6)** · 要求 macOS 14 或更新版本。

| Mac 机型 | 下载 |
| --- | --- |
| Apple Silicon（M1/M2/M3/M4 等） | **[Apple Silicon 版 DMG](https://github.com/ahang39/MacRemote/releases/download/v0.9.6/MacRemote-v0.9.6-macos-arm64.dmg)** |
| Intel（x86_64） | **[Intel 版 DMG](https://github.com/ahang39/MacRemote/releases/download/v0.9.6/MacRemote-v0.9.6-macos-x86_64.dmg)** |

1. 打开 DMG，将 **MacRemote.app** 拖进「应用程序」。
2. **被控（共享此 Mac）：** 按提示授予「屏幕与系统音频录制」权限，开启顶部开关（默认监听 **TCP 3389**）；在 Windows 使用 `mstsc /prompt /v:Mac的IP:3389` 并输入 Mac 账号密码连接。
3. **主控（连接其他电脑）：** 切换到菜单栏 **Connect** 页，输入主机地址（或直接拖入 `.rdp` 文件），按需选择 **Microsoft / Local / Domain** 账号类型后点击 **Connect**。

如果 Windows `mstsc` 不弹密码框，可用 `python3 tools/make-mstsc-profile.py --host Mac的IP --output MacRemote.rdp` 辅助诊断，或在 Windows 凭据管理器中添加目标为 `TERMSRV/主机名或IP` 的 Mac 凭据后重连。不要将密码明文写入命令或 `.rdp` 文件。

当前 DMG 使用**固定自签名发布证书（`Ahang Open Source Release Signing`），尚未经过 Apple 公证**。首次启动被阻止时，在「系统设置 → 隐私与安全性 → 仍要打开」中允许。从旧版 `v0.2.x`（Ad-hoc 签名）升级时，由于代码签名身份变化，macOS 可能需要你在隐私设置中先移除再重新勾选一次「屏幕与系统音频录制」（以及「辅助功能」）；后续同证书更新可保持身份稳定。建议在可信局域网或 VPN 中使用，不要把 TCP 3389 直接暴露到公网。

> [!NOTE]
> [v0.9.6 Release](https://github.com/ahang39/MacRemote/releases/tag/v0.9.6) 的源码压缩包与安装包对应同一源码版本。旧 v0.2.0 标签保留历史状态，不再修改。

**v0.9.6：** 升级内置 FreeRDP 3.35.0、OpenSSL 3.5.10 与 Sparkle 2.11.1；全面优化交互式推流与首帧几何、缩放脏区合并、音频队列限流与输入事件防丢释放；客户端将输入与缩放迁至工作线程并新增 Metal P95 上屏监控；优化文件剪贴板锁外准备与 `clipDataId == 0` 兼容，遇到受保护文件夹权限不足时不再退回发文件名，改为在菜单栏显示可关闭的「文件和文件夹」授权提示。v0.9.1 及以上版本可在菜单栏选择「检查更新」，安装更新前请关闭远程会话。

## 原生 RDP 客户端（`Connect`）

<p align="center">
  <a href="docs/assets/macremote-session-hud.png"><img src="docs/assets/macremote-session-hud.png" width="760" alt="MacRemote 原生 RDP 客户端深色烟熏悬浮控制栏与可选右上角性能角标"></a>
</p>
<p align="center"><sub>深色烟熏自动隐藏悬浮控制栏（顶部）与可选常驻极简性能角标（右下预览）</sub></p>

- **Metal + VideoToolbox 硬件管线：** 支持 `RDPGFX` `AVC444v2` / `AVC420` 硬解、RDPEUDP 多传输加速、CoreAudio 低延迟音频、双向文本/图片/文件剪贴板，以及 `disp` 窗口动态分辨率。
- **4K 安全上限 HiDPI 与超宽屏适配：** 首次按主屏比例开窗并记住窗口尺寸；高带宽模式自动将超宽 2x 分辨率等比封顶在 `3840 × 2160` 以内并折算 Windows DPI（兼顾清晰度与 H.264 编码器宽度上限），顶部支持一键切换 `HiDPI` / `1x`。
- **断线自动重连与 UDP→TCP 回退：** 会话中途遇网络或 UDP 隧道抖动时保留最后一帧画面并自动重连；若 UDP 短时间内断流则自动回退纯 TCP 保持稳定，彻底中断时支持原地点击 **Reconnect**。
- **自动隐藏悬浮栏与实时性能监控**。连接 2.5 秒后悬浮栏自动收起，鼠标触顶可唤出。按 **`⌃⌥H`** 固定悬浮栏，按 **`⌃⌥I`** 开关性能角标。FPS 统计最近一秒实际上屏的远程画面更新，Metal P95 表示客户端从写入帧缓冲区到上屏的第 95 百分位耗时，不含网络延迟。展开角标可对照 GDI 提交帧率与实际上屏帧率。
- **Windows 账号预设与钥匙串存储：** 内置 **Microsoft**（自动补 `MicrosoftAccount` 域并提示使用账号密码而非 PIN）、**Local / Mac** 与 **Domain** 三档预设；密码与 TLS 证书信任指纹存于 macOS 钥匙串。
- **安全可控的网页唤起接管：** `Default RDP app` 开关可按需接管 `.rdp` 文件与 `rdp://` 链接（不抢注 `ms-rd://` / `ms-avd://`），非白名单主机必须经确认卡片放行且禁止静默重定向本地磁盘。

### 快捷键归属规则（Mac 本地 vs 远程 Windows）

| 快捷键 | 普通模式（默认 · 贴合 Mac 习惯） | 游戏模式（`⌃⌥G`） |
| --- | --- | --- |
| `Cmd+Tab` / `Cmd+Space` / `Ctrl+←→` | **Mac 本地**（切应用 / 聚焦 / 切换桌面） | **远程 Win**（需授权辅助功能） |
| `Cmd+Q` / `⌃⌥W` | **MacRemote 客户端**（退出 / 关闭当前会话窗） | 先按 `⌃⌥G` 解锁 |
| `⌃⌥G` / `⌃⌥H` / `⌃⌥I` | **MacRemote 悬浮栏**（游戏锁定 / 钉住栏 / 性能角标） | 同左（`⌃⌥G` 随时可退出锁定） |
| `Cmd + C / V / X / A / Z / W / F / L / T / R / ...` | **远程 Win 自动转为 `Ctrl + 键`**（不弹开始菜单，`Cmd+W` 关远程标签页，`Cmd+L` 聚焦地址栏不锁屏） | **远程 Win 原始物理键 `Win + 键`** |
| `Cmd + E / D` 等其他 `Cmd` 组合 | **远程 Win 延迟发送 `Win + 键`** | **远程 Win 原始物理键 `Win + 键`** |
| `Ctrl + 键` / `Option + 键` | **远程 Win 原样直传 `Ctrl` / `Alt`** | 同左 |

> [!TIP]
> **在 Windows 10/11 被控端解锁 60 fps 与 GPU H.264/AVC444：** Windows 默认 RDP 服务端会锁 30 fps 并优先使用 CPU `Clear/RFX` 软编码。在 Windows 管理员 PowerShell 中执行以下命令并重启，即可开启物理 GPU 渲染、硬件 H.264/AVC444 编码与 60 fps：
> ```powershell
> $ts = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
> New-Item -Path $ts -Force | Out-Null
> Set-ItemProperty -Path $ts -Name 'AVC444ModePreferred'        -Type DWord -Value 1
> Set-ItemProperty -Path $ts -Name 'AVCHardwareEncodePreferred' -Type DWord -Value 1
> Set-ItemProperty -Path $ts -Name 'bEnumerateHWBeforeSW'       -Type DWord -Value 1
> $ws = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations'
> Set-ItemProperty -Path $ws -Name 'DWMFRAMEINTERVAL'           -Type DWord -Value 15
> ```

## 主要功能

| 能力 | 实现 |
| --- | --- |
| **原生 RDP 服务端** | Windows `mstsc`、FreeRDP 3.35.1 Shadow、TLS + macOS PAM 账号登录 |
| **原生 RDP 客户端** | 独立 `MacRemoteClient.app` 进程，Metal + VideoToolbox `AVC444v2`/`AVC420`、RDPEUDP + TCP 回退、TLS TOFU 证书校验 |
| **Retina / HiDPI** | 服务端分离 RDP 输出与 Mac UI 缩放（100%–200% 共 8 档）；客户端支持 `disp` 动态分辨率、4K 安全封顶与 `HiDPI`/`1x` 切换 |
| **独立偏好与配置** | 服务端按设备记住显示/音频/带宽设置；客户端设备列表与凭据存于本地 JSON + macOS 钥匙串 |
| **统一双档带宽** | 双端统一 **High Bandwidth** / **Low Bandwidth**，支持会话中实时切换 |
| **远程音频** | 服务端支持 48 kHz / 16-bit 无损 PCM（高带宽）及在线切换 48 kbps Opus / 64 kbps AudioToolbox AAC-LC（低带宽）；客户端走低延迟 CoreAudio |
| **按需屏幕采集** | 服务端在最后一个客户端断开后自动停止 ScreenCaptureKit 视频与系统音频采集 |
| **键鼠与游戏输入** | 服务端支持原生 Quartz 输入与 Karabiner 规则兼容；客户端支持 Mac→Win 快捷键映射与游戏鼠标锁定（`⌃⌥G`） |
| **双向剪贴板** | 服务端与客户端均支持 Unicode 文本与 PNG/DIB 图片双向同步 |
| **网页 / `.rdp` 接管** | 菜单栏开关控制 `.rdp` 与 `rdp://` 默认打开程序，一键还原 Windows App，非白名单主机确认放行 |

### Retina 缩放，不再被传输分辨率绑住

在 **Share this Mac** 服务端，RDP 输出分辨率与 Mac 逻辑桌面缩放分开设置。例如 RDP 输出选择 `1920 × 1080`，Mac 界面可以单独选择 **100%、105%、110%、120%、135%、150%、175%、200%**。能复用现有 HiDPI 模式就直接复用；仅支持的外接物理显示器可按需创建缺少的分辨率并重启生效。内置屏幕和已识别的虚拟显示器仅使用已有模式。如果旧版本影响了本机默认缩放，请参考[恢复步骤](docs/adr/0010-hidpi-output-scaling.md#recovering-a-previous-built-in-display-override)。

<p align="center">
  <a href="docs/assets/macremote-hidpi-scales.png"><img src="docs/assets/macremote-hidpi-scales.png" width="380" alt="MacRemote 八档 HiDPI 缩放下拉菜单实拍"></a>
</p>
<p align="center"><sub>八档非线性缩放，菜单中直接显示实际对应的 HiDPI 分辨率</sub></p>

### 高带宽与低带宽双档模式

MacRemote 在服务端与客户端统一采用硬件加速的 **VideoToolbox H.264** 管线，并提供两档可在线切换的带宽模式：

| 端与模式 | 视频流 | 远程音频 | 流控 / 分辨率策略 |
| --- | --- | --- | --- |
| **服务端 · High Bandwidth**（默认） | 最高 **60 fps** · **100 Mbps** 上限（不设 `DataRateLimits`） | **48 kHz / 16-bit 无损 PCM**（192 KB/s） | 最多 8 帧在途，不限速 |
| **服务端 · Low Bandwidth** | 最高 **30 fps** · **3.5 Mbps** 编码目标码率 | **48 kbps Opus**（6 KB/s）/ **64 kbps AAC-LC**（8 KB/s） | 视频令牌桶补充速率 **165 KB/s**，突发额度 1.2 MB，最多 4 帧在途 |
| **客户端 · High Bandwidth**（默认） | `AVC444v2` + `AVC420` · VideoToolbox 硬件解码 | 低延迟 CoreAudio（`15 ms` 缓冲） | RDPEUDP + TCP 回退，HiDPI 最高 `3840 × 2160` |
| **客户端 · Low Bandwidth** | `AVC420` · 低带宽视觉优化 | CoreAudio（`35 ms` 缓冲） | RDPEUDP + TCP 回退，分辨率封顶 `1920 × 1080` |

帧确认耗时用于诊断。码率和帧率上限由所选带宽档位决定。视频限速不包含音频和协议开销。协商 `<32` 位色的客户端会自动退回经典 `BitmapUpdate` 兼容路径。详见[流控架构](docs/ARCHITECTURE.md#live-streaming-preferences)。

## 技术架构

- **共享此 Mac（服务端）：** `Windows mstsc → TLS/RDP → FreeRDP 3.35.1 Shadow → ScreenCaptureKit / VideoToolbox → 当前登录的 macOS 桌面`
- **连接其他电脑（客户端）：** `MacRemoteClient.app (Metal / CoreAudio) → 干净上游 FreeRDP 3.35.1 Client → RDPEUDP / TLS → Windows 或 MacRemote 主机`

服务端与客户端采用**双进程 + 双隔离 FreeRDP 构建树**打包（分别位于 `MacRemote.app/Contents/Frameworks/` 与 `Contents/Helpers/MacRemoteClient.app/Contents/Frameworks/`），客户端崩溃或退出绝不影响本机 RDP 共享服务。

更多细节：[技术架构](docs/ARCHITECTURE.md) · [设计决策](docs/adr/) · [测试矩阵](docs/TESTING.md) · [发布清单](docs/RELEASE_CHECKLIST.md)。

## 无屏幕远程（开发版）

菜单栏启动 RDP 服务端时，如果 macOS **完全没有在线显示器**，MacRemote 自动创建自有虚拟屏；已有实体屏或 BetterDisplay 虚拟屏时不创建、不释放第三方显示器。命令行需在 `macremote serve` 后加 `--headless`。

## 从源码构建

**v0.8.2 更新：** 新增 11 种语言的界面本地化、原生文本编辑快捷键、已保存电脑的编辑与删除确认、按需保存连接、重复设备检测，以及安全清理旧凭据的 `.rdp` 导入和统一 IPv6 地址格式。

**v0.8.1 修复：** 修正 OpenSSL Legacy Provider 打包依赖，恢复 Windows NLA 认证（包括 FRP 转发连接，[#2](https://github.com/ahang39/MacRemote/issues/2)），新增 MD4/RC4 运行时自检与正式签名后检查。

**v0.8.0 更新：** 新增双向一体化原生 macOS RDP 客户端（独立嵌套 `MacRemoteClient.app`，与服务端进程与 FreeRDP 构建树完全隔离），支持 VideoToolbox H.264/AVC444v2 硬解、RDPEUDP 与断线自动重连/TCP 回退、4K 安全上限 HiDPI 动态分辨率、CoreAudio 音频与双向剪贴板、Mac→Windows 快捷键智能映射、游戏键鼠锁定（`⌃⌥G`）、深色磨砂自动隐藏 HUD 与可切换性能角标（`⌃⌥I` / `⌃⌥H`）、双端统一 **High Bandwidth / Low Bandwidth** 档位，以及可控 `.rdp` / `rdp://` 默认打开方式切换。

需要 macOS 14+、Xcode Command Line Tools、CMake、Ninja、pkg-config、Perl 和 Python 3：

```bash
git clone https://github.com/ahang39/MacRemote.git
cd MacRemote
./tools/build-dev-app.sh
```

构建完成后在 `.build/output/` 得到包含私有运行时依赖的 App。详见[构建指南](docs/m2/README.md)。

## 项目与贡献

MacRemote 处于活跃迭代的**预览阶段**，以真实 Windows RDP 兼容性和可复现实测为开发依据。欢迎提交问题及改进：[参与贡献](CONTRIBUTING.md) · [安全政策](SECURITY.md) · [Issues](https://github.com/ahang39/MacRemote/issues)。

**许可证：**MacRemote 使用 [PolyForm Noncommercial 1.0.0](LICENSE)，第三方组件保留各自[许可证与声明](THIRD_PARTY_NOTICES.md)。

## 友情链接

[LINUX DO — 新的理想型社区](https://linux.do/)
