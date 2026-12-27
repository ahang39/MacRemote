<p align="center">
  <img src="docs/assets/macremote-icon.png" alt="MacRemote" width="96">
</p>

<h1 align="center">MacRemote</h1>
<p align="center"><strong>Two-way native Windows Remote Desktop for macOS.</strong></p>
<p align="center">
  Share your logged-in Mac desktop with Windows <code>mstsc</code> — and connect from macOS to Windows or other Macs.<br>
  Standard RDP. No cloud account. No relay server.
</p>

<p align="center">
  <a href="https://github.com/ahang39/MacRemote/releases/latest"><img src="https://img.shields.io/badge/release-v0.9.5-D48752" alt="v0.9.5"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-444444?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-%26%20Intel-444444" alt="Apple Silicon and Intel">
  <a href="https://github.com/ahang39/MacRemote/actions/workflows/source-checks.yml"><img src="https://github.com/ahang39/MacRemote/actions/workflows/source-checks.yml/badge.svg" alt="Source checks"></a>
</p>
<p align="center">
  <a href="https://github.com/ahang39/MacRemote/releases/latest"><strong>Download for macOS</strong></a>
  &nbsp;·&nbsp; <a href="#get-started">Get started</a>
  &nbsp;·&nbsp; <a href="#native-rdp-client-connect">RDP Client</a>
  &nbsp;·&nbsp; <a href="#features">Features</a>
  &nbsp;·&nbsp; <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="docs/assets/macremote-settings.png"><img src="docs/assets/macremote-settings.png" width="350" alt="MacRemote Share this Mac menu bar interface showing live telemetry, High/Low Bandwidth modes, remote audio, and HiDPI display scaling"></a>
  &nbsp;&nbsp;
  <a href="docs/assets/macremote-connect.png"><img src="docs/assets/macremote-connect.png" width="350" alt="MacRemote Connect tab showing saved computers, collapsible quick connect with Windows account presets, and Default RDP app toggle"></a>
</p>
<p align="center"><sub>One compact menu bar app · <strong>Share this Mac</strong> (native RDP server) &amp; <strong>Connect</strong> (native RDP client)</sub></p>

## Why MacRemote?

MacRemote brings full **two-way standard RDP** to macOS in a single self-contained app—without extra Windows software, cloud relays, or subscriptions.

- **Share this Mac (`mstsc` ready).** Connect from Windows' built-in Remote Desktop (`mstsc`) to your existing logged-in Mac desktop with TLS + macOS PAM authentication, independent Retina HiDPI scaling, lossless/compressed audio, and Karabiner compatibility.
- **Connect to Windows & Macs natively.** Launch smooth Metal + VideoToolbox H.264/AVC444v2 sessions in clean standalone windows (`MacRemoteClient.app`), process-isolated so closing or restarting a client session never interrupts your Mac's RDP server.
- **Unified High / Low Bandwidth modes.** Switch live on both host and client between **High Bandwidth** (best quality & smoothness) and **Low Bandwidth** (data-saving smooth mode) without leaving your workflow.
- **Opt-in `.rdp` & `rdp://` handler.** Toggle MacRemote as your default handler for `.rdp` files and `rdp://` links (or restore Windows App in one click), with confirmation prompts for untrusted hosts and no silent local drive redirection.
- **Enterprise RD Gateway and PAA.** Connect through compatible gateways using fresh portal authorization and independently remembered Keychain credentials.
- **In-app updates.** Sparkle checks signed GitHub Releases; choose Check for Updates in the menu bar. Install this DMG once to enable future in-app updates, including when upgrading from v0.9.0.
- **Zero Homebrew required.** Self-contained arm64 & x86_64 macOS app bundles with isolated server and client FreeRDP 3.35.0 runtime trees.

## Get started

**Latest release: [v0.9.5](https://github.com/ahang39/MacRemote/releases/tag/v0.9.5)** · macOS 14 or newer.

| Your Mac | Download |
| --- | --- |
| Apple Silicon (M1, M2, M3, M4 and newer) | **[MacRemote for Apple Silicon (.dmg)](https://github.com/ahang39/MacRemote/releases/download/v0.9.5/MacRemote-v0.9.5-macos-arm64.dmg)** |
| Intel (x86_64) | **[MacRemote for Intel (.dmg)](https://github.com/ahang39/MacRemote/releases/download/v0.9.5/MacRemote-v0.9.5-macos-x86_64.dmg)** |

1. Open the DMG and drag **MacRemote.app** into **Applications**.
2. **To share this Mac:** grant **Screen & System Audio Recording** when prompted, turn on the server toggle (default **TCP 3389**), and connect from Windows via `mstsc /prompt /v:MAC_IP:3389` using your Mac account credentials.
3. **To connect to Windows or another Mac:** switch to the **Connect** tab in the menu bar, enter a host (or drop a `.rdp` file), pick **Microsoft / Local / Domain** account type, and click **Connect**.

For diagnostics when Windows `mstsc` does not prompt, use `python3 tools/make-mstsc-profile.py --host MAC_IP --output MacRemote.rdp`. If Windows still sends no credentials, add the Mac account in Windows Credential Manager under the exact `TERMSRV/hostname-or-IP` target, then reconnect. Do not store a password in a command or `.rdp` file.

These packages use a **fixed self-signed release certificate (`Ahang Open Source Release Signing`)** and are **not notarized**. If macOS blocks the first launch, use **System Settings → Privacy & Security → Open Anyway**. When upgrading from earlier `v0.2.x` ad-hoc builds, macOS may ask you to remove and re-grant **Screen & System Audio Recording** (and **Accessibility**) once because the signing identity changed; updates signed with the same release certificate keep a consistent identity. Connect over a trusted private network or VPN; do not expose TCP 3389 directly to the Internet.

> [!NOTE]
> The [v0.9.5 release](https://github.com/ahang39/MacRemote/releases/tag/v0.9.5) and its source archives are published from the same source revision as the attached DMGs. The older v0.2.0 release tag remains unchanged.

## Native RDP Client (`Connect`)

<p align="center">
  <a href="docs/assets/macremote-session-hud.png"><img src="docs/assets/macremote-session-hud.png" width="760" alt="MacRemote native RDP client dark smoked floating session HUD and optional corner telemetry badge"></a>
</p>
<p align="center"><sub>Auto-hiding dark frosted session toolbar (top) &amp; optional corner performance badge (bottom-right)</sub></p>

- **Hardware-accelerated Metal + VideoToolbox pipeline:** Negotiates RDPGFX `AVC444v2` / `AVC420` with RDPEUDP multitransport, CoreAudio `rdpsnd` playback, bidirectional text/image/file clipboard, and `disp` dynamic resolution.
- **4K-safe HiDPI & ultrawide scaling:** Automatically remembers your window size, caps High Bandwidth sessions cleanly within `3840 × 2160` (preserving aspect ratio and proportionally scaling Windows DPI so ultrawide 2x displays stay inside H.264 hardware encoder limits), and lets you toggle `HiDPI` / `1x` live.
- **Resilient reconnect:** Automatically reconnects on transient transport drops (with smart UDP→TCP fallback if a network/TUN drops UDP), keeps the last rendered frame visible while reconnecting, and provides a one-click **Reconnect** action if a remote host reboots.
- **Auto-hiding HUD & live telemetry.** Hover at the top edge to reveal the toolbar after it hides at 2.5 seconds. Press **`⌃⌥H`** to pin it or **`⌃⌥I`** to toggle the performance badge. FPS counts new remote updates shown in the last second. Metal P95 measures local time from frame staging to presentation, excluding network delay. Expand the badge to compare incoming GDI updates with displayed FPS.
- **Windows account presets & Keychain storage:** Pick **Microsoft** (auto-sets `MicrosoftAccount` domain), **Local / Mac**, or **Domain**; passwords and TOFU TLS certificate fingerprints are stored in macOS Keychain.
- **Controlled web & `.rdp` handoff:** Optional **Default RDP app** switch takes over `.rdp` files and `rdp://` URIs (never registering `ms-rd://` or `ms-avd://`), and displays a security confirmation card for untrusted hosts while blocking silent drive redirection.

### Keyboard & Shortcut Behavior (Mac vs Remote Windows)

| Shortcut | Normal Mode *(default)* | Game Mode (`⌃⌥G`) |
| --- | --- | --- |
| `Cmd+Tab` / `Cmd+Space` / `Ctrl+←→` | **macOS** (switch apps, Spotlight, Spaces) | **Remote Windows** *(with Accessibility permission)* |
| `Cmd+Q` / `⌃⌥W` | **MacRemote Client** (quit / close session window) | Unlock with `⌃⌥G` first |
| `⌃⌥G` / `⌃⌥H` / `⌃⌥I` | **MacRemote HUD** (Game Lock / Pin Bar / Corner Stats) | Same (`⌃⌥G` always releases lock) |
| `Cmd + C / V / X / A / Z / W / F / L / T / R / ...` | **Remote Windows as `Ctrl + key`** (no Start Menu popup, `Cmd+W` closes remote tab, `Cmd+L` focuses URL bar) | **Remote Windows raw physical `Win + key`** |
| `Cmd + E / D` (other `Cmd` combos) | **Remote Windows as lazy `Win + key`** | **Remote Windows raw physical `Win + key`** |
| `Ctrl + key` / `Option + key` | **Remote Windows as `Ctrl` / `Alt`** | Same |

> [!TIP]
> **Unlocking 60 fps & GPU H.264/AVC444 on Windows 10/11 hosts:** By default, stock Windows RDP limits DWM to 30 fps and prefers software `Clear/RFX` tiles. Running the following in an elevated PowerShell on the Windows host (then rebooting) enables physical GPU rendering, hardware H.264/AVC444 encoding, and 60 fps:
> ```powershell
> $ts = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
> New-Item -Path $ts -Force | Out-Null
> Set-ItemProperty -Path $ts -Name 'AVC444ModePreferred'        -Type DWord -Value 1
> Set-ItemProperty -Path $ts -Name 'AVCHardwareEncodePreferred' -Type DWord -Value 1
> Set-ItemProperty -Path $ts -Name 'bEnumerateHWBeforeSW'       -Type DWord -Value 1
> $ws = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations'
> Set-ItemProperty -Path $ws -Name 'DWMFRAMEINTERVAL'           -Type DWord -Value 15
> ```

## Features

| | What you get |
| --- | --- |
| **Native RDP Server** | Standard Windows `mstsc` support, FreeRDP 3.35.0 Shadow, TLS + macOS PAM login |
| **Native RDP Client** | Standalone `MacRemoteClient.app` helper, Metal + VideoToolbox `AVC444v2`/`AVC420`, RDPEUDP + TCP fallback, TLS TOFU certificate trust |
| **HiDPI display** | Server separates RDP output and Mac UI scaling (8 scale levels, 100%–200%); Client supports dynamic `disp` resize with 4K-safe HiDPI & live `1x` toggle |
| **Per-device settings** | Remember server per-client display/audio/bandwidth preferences and client saved profiles in Keychain |
| **Unified bandwidth modes** | Live-switchable **High Bandwidth** and **Low Bandwidth** on both host and client |
| **Remote sound** | Host: lossless 48 kHz 16-bit PCM (High) or live-switched 48 kbps Opus / 64 kbps AudioToolbox AAC-LC (Low). Client: low-latency CoreAudio `rdpsnd` |
| **On-demand capture** | Server suspends ScreenCaptureKit video/audio capture when the last client disconnects |
| **Keyboard & mouse** | Server: Quartz input + Karabiner basic-rule layer. Client: Mac→Windows shortcut mapping + Game Pointer Lock (`⌃⌥G`) |
| **Clipboard** | Two-way Unicode text and PNG/DIB image transfer on both server and client |
| **Web / `.rdp` handoff** | Opt-in default handler for `.rdp` & `rdp://`, one-click restore to Windows App, untrusted-host confirmation |

### Retina, without a one-size-fits-all desktop

On the **Share this Mac** side, MacRemote separates **transport pixels** from **macOS logical desktop pixels**. Pick an RDP output such as `1920 × 1080`, then choose **100%, 105%, 110%, 120%, 135%, 150%, 175% or 200%** Mac UI scaling. Matching existing HiDPI modes are reused; missing modes can be created on demand for supported external physical displays and loaded after a macOS restart. Built-in panels and recognized virtual displays only use existing modes. See [recovery instructions](docs/adr/0010-hidpi-output-scaling.md#recovering-a-previous-built-in-display-override) if an older version affected native scaling.

<p align="center">
  <a href="docs/assets/macremote-hidpi-scales.png"><img src="docs/assets/macremote-hidpi-scales.png" width="380" alt="MacRemote's 8-level HiDPI scaling menu"></a>
</p>
<p align="center"><sub>Eight non-linear scaling levels, showing the actual resolved HiDPI sizes</sub></p>

### High Bandwidth & Low Bandwidth modes

MacRemote uses hardware-accelerated **VideoToolbox H.264** on both ends with unified, live-switchable **High Bandwidth** and **Low Bandwidth** modes:

| Side & Mode | Video | Audio | Flow / Resolution Control |
| --- | --- | --- | --- |
| **Server · High Bandwidth** *(default)* | Up to **60 fps** · **100 Mbps** ceiling (no `DataRateLimits`) | **Lossless 48 kHz 16-bit PCM** (192 KB/s) | 8 frames in flight, uncapped pacer |
| **Server · Low Bandwidth** | Up to **30 fps** · **3.5 Mbps** encoder target | **48 kbps Opus** (6 KB/s) / **64 kbps AAC-LC** (8 KB/s) | **165 KB/s** video pacer with a 1.2 MB burst budget, up to 4 frames in flight |
| **Client · High Bandwidth** *(default)* | `AVC444v2` + `AVC420` · VideoToolbox hardware decode | Low-latency CoreAudio (`15 ms` buffer) | RDPEUDP + TCP fallback, HiDPI up to `3840 × 2160` |
| **Client · Low Bandwidth** | `AVC420` · broadband-low visual tuning | CoreAudio (`35 ms` buffer) | RDPEUDP + TCP fallback, `1920 × 1080` cap |

ACK latency is reported for diagnostics. The selected bandwidth profile sets the bitrate and frame rate limits. Video pacing excludes audio and protocol overhead. Clients negotiating `<32-bit` color automatically fall back to legacy RDP `BitmapUpdate`. See [streaming architecture](docs/ARCHITECTURE.md#live-streaming-preferences).

## Under the hood

- **Share this Mac (Server):** `Windows mstsc → RDP over TLS → FreeRDP 3.35.0 Shadow → ScreenCaptureKit / VideoToolbox → your logged-in Mac desktop`
- **Connect (Client):** `MacRemoteClient.app (Metal / CoreAudio) → isolated upstream FreeRDP 3.35.0 Client → RDPEUDP / TLS → Windows or MacRemote host`

Server and client binaries run in **separate processes** and link against **separate, isolated FreeRDP 3.35.0 build trees** inside `MacRemote.app/Contents/Frameworks/` and `MacRemote.app/Contents/Helpers/MacRemoteClient.app/Contents/Frameworks/`, ensuring zero regression on `macremote-server` and complete fault isolation.

Read the [architecture](docs/ARCHITECTURE.md), [technical decisions](docs/adr/), [test matrix](docs/TESTING.md), and [release checklist](docs/RELEASE_CHECKLIST.md).

## Headless desktop (development build)

The menu-bar server uses an automatic virtual-screen fallback **only when macOS has no online display**. Existing physical monitors and BetterDisplay-created virtual monitors are reused and never recreated or disconnected. For command-line use, add `--headless` to `macremote serve`; the default fallback size is `1920x1080`, or your saved RDP output size.

## Build from source

**v0.8.2 updates:** Added UI localization in 11 languages, native text editing shortcuts, saved-computer editing and confirmed deletion, opt-in connection saving, duplicate detection, and credential-safe `.rdp` imports with IPv6 endpoint formatting.

**v0.8.1 fix:** Correct bundled OpenSSL legacy provider dependencies to restore Windows NLA authentication, including FRP-forwarded connections ([#2](https://github.com/ahang39/MacRemote/issues/2)). Added MD4/RC4 runtime self-tests and release signing checks.

**v0.8.0 updates:** Added a standalone native macOS RDP client (`MacRemoteClient.app` helper isolated from `macremote-server`) with VideoToolbox H.264/AVC444v2 decoding, RDPEUDP multitransport with automatic reconnect & TCP fallback, dynamic `disp` resolution with 4K H.264-safe HiDPI scaling, CoreAudio playback, bidirectional clipboard, Mac-to-Windows shortcut mapping, Game Input Lock (`⌃⌥G`), dark floating HUD with toggleable corner telemetry (`⌃⌥I` / `⌃⌥H`), unified **High Bandwidth / Low Bandwidth** modes, and opt-in `.rdp` / `rdp://` default handler switching.

On macOS 14+ with Xcode Command Line Tools, CMake, Ninja, pkg-config, Perl and Python 3:

```bash
git clone https://github.com/ahang39/MacRemote.git
cd MacRemote
./tools/build-dev-app.sh
```

The standalone app is generated under `.build/output/`. The build pins FreeRDP and builds private dependencies. See the [build guide](docs/m2/README.md).

## Project

This is an actively developed **preview**, built with real Windows RDP compatibility and reproducible testing as priorities. Contributions and clear bug reports are welcome: [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Issues](https://github.com/ahang39/MacRemote/issues).

**License:** [PolyForm Noncommercial 1.0.0](LICENSE) for MacRemote; bundled dependencies retain their [respective licenses](THIRD_PARTY_NOTICES.md).

## Friends

[LINUX DO — 新的理想型社区](https://linux.do/)
