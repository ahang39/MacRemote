# Phase 0 Baseline & Dependency Audit — 2026-12-06

Status: **PASS (Technical Gates Complete) — Clean upstream FreeRDP 3.33.1 headless client tree & SDL3 baseline built, statically audited, and live-validated against a real Windows host over both TCP and RDPEUDP; real `.rdp` sample sanitized and audited. Interactive game feel benchmarking remains a hands-on user check.**

## 1. Environment & Isolation

- Host: macOS `27.2.1` (`26B131`), Apple Silicon `arm64`.
- Pinned upstream source: FreeRDP `3.33.1`, commit `65bcca1913a28cbdd7eb913599f692bd2b707991`, cloned clean (zero patches) to `.build/sources/FreeRDP-3.33.1-clean`.
- Private runtime dependencies built via `tools/bootstrap-deps.py` into `.build/arm64/prefix`: OpenSSL `3.5.9`, Opus `1.6.1`, json-c `0.19` (`MACOSX_DEPLOYMENT_TARGET=14.0`).
- Server isolation: `src/`, `patches/` (all 16 server patches), `CMakeLists.txt`, and `tools/build-dev-app.sh` were **not modified**.
- No system packages were installed; `SDL3_ttf 3.2.2` for the SDL3 spike binary was built privately into `.build/arm64/spike-prefix`.

## 2. Clean Headless Client Build Audit (Phase 1 Target Tree)

Built in `.build/arm64/build/freerdp-client-headless-audit` with `-DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"`, `-DWITH_SERVER=OFF`, `-DWITH_CLIENT=ON`, `-DWITH_CLIENT_CHANNELS=ON`, `-DWITH_CLIENT_MAC=OFF`, `-DWITH_CLIENT_SDL=OFF`, `-DWITH_APPLE_VIDEOTOOLBOX=ON`, `-DWITH_OPUS=ON`, `-DWITH_OPENSSL=ON`, `-DWITH_RDPEUDP=ON`, `-DCHANNEL_URBDRC=OFF`.

### 2.1 `BUILTIN_CHANNELS` & Bundled Artifact Verdict

| Question | Verified Finding |
| --- | --- |
| Does `BUILTIN_CHANNELS=ON` exist in FreeRDP `3.33.1`? | **No.** Removed in FreeRDP 3.x. `add_channel_client_library` in `channels/CMakeLists.txt` unconditionally builds enabled client channels as `OBJECT` libraries (`STATIC ON`) and links them directly into `libfreerdp-client3.dylib`. |
| Are any external channel plugin `.dylib` files produced? | **Zero.** Only 3 FreeRDP Mach-O libraries are produced: `libfreerdp-client3.3.33.1.dylib`, `libfreerdp3.3.33.1.dylib`, `libwinpr3.3.33.1.dylib`. |
| Which client channels are compiled into `CLIENT_STATIC_ADDIN_TABLE`? | `drdynvc`, `rdpgfx`, `rdpsnd` (SVC + DVC, with built-in `mac` & `fake` subsystems), `cliprdr`, `disp`, `rail`, `rdpdr`, `drive`, `echo`, `ainput`, `video`, `geometry`, `audin` (`mac`), `rdpei`, `remdesk`, `encomsp`, `location`, `smartcard`. |
| External Homebrew / `/usr/local` linkage? | **Zero** (`otool -L` audited on all 3 `.dylib` files). |
| Minimum macOS deployment target (`vtool -show-build`)? | **`14.0`** on all 3 `.dylib` files. |
| Private third-party dylibs required by client tree? | `libssl.3.dylib`, `libcrypto.3.dylib`, `libopus.0.dylib`, `libjson-c.5.dylib` (linked by `libwinpr3`), plus `ossl-modules/legacy.dylib` (dlopen'd by WinPR). |

### 2.2 Key Architecture Findings Feeding Back into Phase 1–3

1. **`WITH_RDPEUDP` defaults to `OFF` in FreeRDP `3.33.1` (`cmake/ConfigOptions.cmake:145`)**:
   - Without `-DWITH_RDPEUDP=ON`, `libfreerdp/core/multitransport.c:395` logs `declining UDP, built without -DWITH_RDPEUDP=ON` and silently declines server UDP multitransport requests.
   - Verified that enabling `-DWITH_RDPEUDP=ON` compiles cleanly against the private OpenSSL `3.5.9` with **zero additional dependencies** and exports `_rdpemt_*` / UDP tunnel symbols.
   - Runtime flags observed in `client/common/cmdline.c:1351`: `/multitransport:tcp-only` (baseline TCP), `/multitransport:udp` (`TRANSPORT_TYPE_UDP_FECR | SOFTSYNC_TCP_TO_UDP`), `/multitransport:udp-preferred` (tunnels static channels too).
2. **Apple VideoToolbox H.264 decoder & NEON SIMD verified in clean upstream `libfreerdp3.dylib`**:
   - `_videotoolbox_decompress` (`VTDecompressionSessionCreate` with `kVTDecompressionPropertyKey_RealTime = true`) is compiled in and explicitly notes AVC444 main/auxiliary pictures share the decompression session.
   - ARM64 NEON primitives (`_neon_YUV420ToRGB_8u_P3AC4R`, `_neon_YUV444ToRGB_8u_P3AC4R`, `_neon_YUV420CombineToYUV444`, `_neon_ChromaV2ToYUV444`, `_rfx_dwt_2d_decode_NEON`) are compiled in despite benign CMake x86/neon probe messages during configure.
3. **Useful built-in client APIs already exported by `libfreerdp-client3.dylib`**:
   - `freerdp_client_parse_rdp_file_ex` & `freerdp_client_parse_rdp_file_buffer_ex` (allows Phase 2 `rdp://` URI -> in-memory `.rdp` parsing without writing temp files).
   - `rdpgfx_stats_max_index`, `rdpgfx_stats_name_for_index`, `rdpgfx_stats_value_for_index`, and `freerdp_multitransport_get_tunnel_state` (usable for Phase 3 telemetry HUD).
   - Built-in `rdpsnd` `mac` subsystem (`channels/rdpsnd/client/mac/rdpsnd_mac.m`) uses `AVAudioPlayerNode` (not `AudioUnit`); Phase 1 can either validate its latency first or implement the custom CoreAudio `AudioUnit` ring buffer directly.
4. **Why dual FreeRDP build trees remain mandatory**:
   - Verified `patches/freerdp-3.33.1-h264-streaming.patch` modifies shared library files `include/freerdp/codec/h264.h`, `libfreerdp/codec/h264.c`, and `libfreerdp/codec/h264_videotoolbox.m`. Keeping the client tree on clean upstream `3.33.1` isolates client decoding completely from server-side encoder patches.
5. **Upstream `sdl-freerdp` + SDL `3.4.22` header mismatch (spike-only)**:
   - `client/SDL/SDL3/sdl_utils.cpp:295` guards unreleased SDL 3.5 events behind `#if SDL_VERSION_ATLEAST(3, 4, 22)`, causing compile errors against Homebrew SDL `3.4.22`.
   - Building against the locally installed Homebrew Cellar SDL `3.4.20` (`SDL3_DIR=/opt/homebrew/Cellar/sdl3/3.4.20/lib/cmake/SDL3`) compiles cleanly with zero upstream source modifications.
   - This does **not** affect Phase 1 (`WITH_CLIENT_SDL=OFF`).
6. **Signing & Keychain sharing note for Phase 1**:
   - Per `AGENTS.md`, current dev builds use ad-hoc signing (`-`), where macOS Keychain Access Groups cannot be shared between `MacRemote.app` and nested `MacRemoteClient.app`. Phase 1 should plan both Developer ID shared Keychain Access Group and an ad-hoc development fallback (or explicit handoff).

## 3. Clean `sdl-freerdp` Baseline Verification

- Binary: `.build/arm64/build/freerdp-client-sdl3-spike/client/SDL/SDL3/sdl-freerdp`
- `/version`: `This is FreeRDP version 3.33.1 (65bcca1)`
- `/buildconfig` highlights:
  - `WITH_CLIENT=ON`, `WITH_CLIENT_CHANNELS=ON`, `WITH_CLIENT_SDL3=ON`
  - `WITH_APPLE_VIDEOTOOLBOX=ON`, `WITH_GFX_H264=ON`, `WITH_SIMD=ON`
  - `WITH_OPENSSL=ON`, `WITH_OPUS=ON`, `WITH_MACAUDIO=ON`, `WITH_CLIPRDR_FILE_APPLE=ON`
  - `WITH_RDPEUDP=ON`

## 4. Live Windows Target & Real `.rdp` Sample Findings (Sanitized)

### 4.1 Real `.rdp` Sample Audit — PASS (RAIL Not Required)

- Sample source: Windows App exported `.rdp` (71 keys, sanitized via `sanitize-rdp-sample.py`).
- **`remoteapplicationmode: 0`** -> **Confirmed: Phase 1 does NOT require RemoteApp (RAIL).**
- **RD Gateway**: `gatewayhostname` is empty with `gatewayusagemethod: 2` (auto-detect) -> no RD Gateway configured.
- **Security / Redirection**: `enablecredsspsupport: 1` (NLA), `authentication level: 2`, `enablerdsaadauth: 0`, `redirectclipboard: 1`, `audiomode: 0`, `drivestoredirect` empty, `allowrelativemousemode: 0`.
- **Display**: `3440x1440`, `screen mode id: 2`, `smart sizing: 1`, `dynamic resolution: 0`.
- **New Phase 1/2 Design Constraint Discovered**: FreeRDP `3.33.1` treats `SmartSizing` (`smart sizing:i:1`) and `SupportDisplayControl` (`+dynamic-resolution`) as **mutually exclusive** and aborts parsing (`-1002`). When MacRemote's native client imports a `.rdp` file and enables `disp` dynamic resizing, it must explicitly clear `FreeRDP_SmartSizing = FALSE` first.
- **New Phase 1 Release Build Flag Discovered**: Default FreeRDP configure leaves `WITH_VERBOSE_WINPR_ASSERT=ON`, which emits a runtime performance warning. Phase 1 release client builds should pass `-DWITH_VERBOSE_WINPR_ASSERT=OFF`.

### 4.2 Live Windows Session Verification (TCP vs RDPEUDP) — PASS

Validated against a real LAN Windows host (NLA / `MicrosoftAccount` auth via `FREERDP_ASKPASS`; zero credentials stored or logged):

1. **TCP + AVC444v2 (`/multitransport:tcp-only`) — PASS**:
   - Completed TLS + CredSSP v6 (`PROTOCOL_HYBRID_EX`) + channel activation in **~248 ms**.
   - Loaded `rdpgfx` (DVC), `disp` (DVC), `rdpsnd` (static + dynamic `mac` backend), and `cliprdr`.
   - Observed server initiating `Initiate Multitransport Request (protocol 0x0001)` and client declining cleanly under `tcp-only`.
2. **RDPEUDP (`/multitransport:udp` & `/multitransport:udp-preferred`) — PASS**:
   - Reliable UDP handshake (`RDP-UDP protocol version 0x0101`, MTU `1232`) established in **1 ms**; DTLS/TLS 1.3 (`TLS_AES_256_GCM_SHA384`) tunnel ready in **~34 ms**.
   - `Soft-Sync Request (flags 0x0003)` migrated `Microsoft::Windows::RDS::Graphics` (channel 7) onto UDP tunnel `0x00000001`.
   - Under `/multitransport:udp-preferred`, static channel `cliprdr` also migrated into dynamic UDP tunnel channel 15 (`dynamic channel 15 carries the data of static channel cliprdr`).
   - Session stayed stable until clean `SIGINT` teardown; `/mouse:relative:on,grab:on +grab-keyboard` launched cleanly with `udp-preferred`.
3. **RDPGFX Negotiation & Live Codec Distribution — Critical Architectural Confirmation**:
   - Negotiated **`RDPGFX_CAPVERSION_107` (`0x000A0701`)**, confirmed flags **`0x00000082`** (`SMALL_CACHE | SCALEDMAP_DISABLE`; `AVC_DISABLED` is **not** set).
   - Over an 8-second live session, decoded **70 `RecvEndFramePdu` frames** on `1920x1080` `surfaceId 0` (`pixelFormat 0x21`).
   - Observed server-selected wire codecs on default Windows desktop: **`RDPGFX_CODECID_CLEARCODEC` (160)** and **`RDPGFX_CODECID_CAPROGRESSIVE` (17)**, with zero H.264/AVC frames sent while idle/non-video under default Windows Group Policy.
   - **Design confirmation**: Validates Design Doc Section 3.4 — the Phase 1 client **must** consume FreeRDP's full GDI/GFX compositing pipeline (ClearCodec, RFX Progressive, Planar, AVC420/AVC444v2) rather than an H.264-only bypass; and for Phase 3 Windows AVC444v2 / high-FPS benchmarking, Windows Group Policy (*Prioritize H.264/AVC 444 graphics mode* + *H.264/AVC hardware encoding*) should be enabled and documented.

| Gate | Command / Tool | Status |
| --- | --- | --- |
| Sanitized `.rdp` sample audit (RAIL decision) | `python3 ./sanitize-rdp-sample.py --file <sample.rdp>` | **PASS** (`rail_required: False`, no Gateway) |
| Clean headless client tree & `BUILTIN_CHANNELS` audit | `./build.sh --headless-only` | **PASS** (3 dylibs, 0 external plugins, 0 Homebrew deps, `minos 14.0`) |
| Windows NLA + TCP + RDPGFX 10.7 + `rdpsnd:mac` + `disp` + `cliprdr` | `sdl-freerdp` `/multitransport:tcp-only` | **PASS** (~248 ms connect) |
| Windows RDPEUDP (`0x0101` + TLS 1.3 + Soft-Sync) | `sdl-freerdp` `/multitransport:udp` & `udp-preferred` | **PASS** (~34 ms UDP tunnel ready, GFX & cliprdr migrated) |
| Live RDPGFX frame decoding & codec profile | `sdl-freerdp` 8 s trace | **PASS** (70 frames; ClearCodec + CAProgressive under default Windows GP) |
| Interactive game mouse/keyboard feel | `./run-baseline.sh game-relative ...` | **READY** (CLI flags verified; hands-on gaming test up to user) |
