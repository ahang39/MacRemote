# Testing and Benchmark Specification

Status: **M1/M2 measurements available; native Windows MSTSC TLS/PAM login and core input/display regression observed on 2026-11-16**. Open issues and coverage are recorded in [the current full regression](qa/2026-11-16-full-regression.md).

## 1. Test principles

- Test **true end-to-end behavior**, not just screenshots or nominal encoder FPS.
- Use the same Windows client, Mac host, resolution, display content, and network conditions for every candidate.
- Historical evaluation compared NuoRDS, FreeRDP Shadow, macrdp and MacRemote without modifying the previous production setup. Run alternative servers on distinct ports, one at a time.
- Capture actual data with reproducible scripts or device counters. All numerical targets in [PRD.md](PRD.md) are **hypotheses**, not results.
- No raw keystrokes, passwords, screen recordings, user identifiers or network secrets in published logs.

## 2. Required functional test matrix

| Category | Cases |
| --- | --- |
| Connection | New connection, reconnect, wrong credentials, unauthorized session |
| mstsc compatibility | TLS+PAM Mac account login, display reconnect, clipboard/channel capability negotiation |
| Display | First RDP connection preserves current mode, user-selected HiDPI mode is recorded per machine, correct logical/backing sizes, mouse coordinates, reconnect, UU/local coexistence, sleep/wake (ADR-0009) |
| Graphics & bandwidth | On the same `mstsc` client, connect with 16-bit then 32-bit color (legacy BitmapUpdate vs H.264/AVC420). Switch live between High (60 fps, 100 Mbps, PCM preferred) and Low (30 fps, 3.5 Mbps, 165 KB/s video pacer, compressed audio preferred). Verify 1 Hz telemetry and final-frame stability (`MACREMOTE_AVC_REFINE_FRAMES=0` vs `1`). Measure the 200 KB/s Low wire target under 80 ms RTT shaping, reporting the initial burst, steady state, negotiated audio and protocol overhead separately. |
| RDP output/scaling | Editable 16:9 output width/height, two baseline choices plus custom WxH, eight nonlinear scale choices, hidden fixed 3% existing-HiDPI reuse threshold, near-16:9 checks and draft-only selection, explicit creation/restart-required/unsupported/apply mode states, independent transport pixels, 2x backing capture, cursor/mouse/drag/resize, existing display override preservation (ADR-0010) |
| Remote audio | Drag 100% → 25% → 0% during playback, mute/unmute at 25%, reconnect two devices with different preferences, disconnect the primary while both are connected, check local Mac playback throughout |
| Audio backlog | Stall one Shadow sound consumer for 500 ms during continuous capture. Check that its queue stops accepting samples at eight messages, another listener keeps receiving audio, and recovery skips expired blocks and resumes fresh audio. Check PCM, Opus and AAC separately. |
| Input | Mouse buttons, drag, long press, wheel, keyboard left/right modifiers, Command/Option, IME, Caps Lock, release on disconnect |
| Karabiner parity | Absent/present; physical vs remote; global and device-specific rules; Fn/Globe, Alt+Tab, Ctrl+Arrow, Ctrl+Insert, F11; no extra adapter |
| Extended keys | Bare Insert/Help, Ctrl+Insert, Shift+Insert, Print Screen vs numpad `*`, Home/End | Preserve extended scan codes, no unintended Help or duplicate transformations |
| Clipboard & IME | Windows↔macOS CRLF/LF/CR, intentional blank lines, Unicode, WeChat IME, clipboard manager, disconnect | Exactly one paste, no extra blank line, no sync loop; ADR-0004 |
| Office workloads | VS Code or equivalent typing, terminal scrolling, browser scrolling, text selection, copy/paste |
| Stability | Repeated connects/disconnects, permission revocation, unplugged display, long-running session |
| Security | Listener bind defaults, denied remote access, certificate validation, log redaction |

### Saved credentials on Windows

Use an approved Windows test client with its existing security policies. Keep the same
account, certificate trust and target when comparing builds. Use the native credential
dialog once with the current Mac password and save it if Windows offers the option.
Record the negotiated security protocol, whether Windows prompted and whether the desktop
opened, without recording credentials. Run each case independently:

1. Interrupt the active connection briefly and observe whether it reconnects.
2. Close the `mstsc` process completely and make a new connection without forcing a prompt.
3. Restart the isolated MacRemote server, then make a new connection with a fresh `mstsc` process.

Cases 2 and 3 must both open the desktop without a new prompt to pass saved-credential
reuse. Case 1 can use RDP automatic reconnection. Separately check rejection of missing or
invalid credentials before desktop channels start. An NLA-required client should fail
negotiation with the TLS/PAM build. See the [NLA experiment](qa/2026-11-20-native-nla-rollout.md#credential-reuse-regression-primary-evidence-and-decision).

### Initial Windows login without saved credentials

Use a clean mstsc profile and a dedicated test target with no stored TERMSRV
credential. Verify the first connection with the host only and with `/prompt`.
For missing credentials and wrong credentials, inspect only field presence and
the logon failure notification; the connection must close before desktop,
input, clipboard or audio access. The client must not claim insufficient
privileges merely because credentials were absent. Check whether mstsc offers
native credential re-entry; this behavior is client-dependent and a server-side
logon error is not proof of a native retry dialog. Verify a correct saved
credential still connects and reconnects. If host-only login still cannot obtain
credentials, use the documented Windows credential prompt or Credential Manager
workaround and treat zero-configuration login as open.

### Clipboard and IME verification

Distinguish **one paste with extra blank lines** from **two paste actions**. Test synthetic CRLF/LF/CR fixtures bidirectionally, including blank lines, repeated update events, rich/plain format precedence, clipboard manager, and 微信输入法 clipboard enabled/disabled in a test environment. Trace only **metadata** (format IDs, event generations, request counts), never user clipboard content. See [ADR-0004](adr/0004-clipboard-interoperability.md).

### Native input verification

Use actual application behavior and Karabiner EventViewer/raw event capture to establish whether remote inputs traverse its real manipulation path. Compare the same physical and RDP key sequences, record device identity differences, and test without Karabiner installed. Do not silently enable CGEventTap fallback or change user settings. No synthetic keystroke injection during the documentation phase; see [ADR-0003](adr/0003-native-input-karabiner.md).

## 3. Network profiles

| ID | Link | Purpose |
| --- | --- | --- |
| L0 | LAN, near-zero shaping | Baseline / codec capability |
| W1 | 40 ms RTT, 5 Mbps, 0.1% loss | Normal remote office |
| W2 | 80 ms RTT, 2 Mbps, 0.5% loss | Lower-bandwidth office |
| W3 | 120 ms RTT, 1 Mbps, 1% loss | Degraded-link recovery |
| H1 | Existing private HY2 path | Verify tunnel compatibility and real-world results |

Record directionality, packet loss injection method, tunnel/transport mode, and whether bitrates include encapsulation overhead. Do not compare HY2 and LAN results as though the network conditions match.

## 4. Workload definitions

1. **Idle:** cursor stationary; 60 seconds after the desktop settles; report avg and p95 bytes/sec.
2. **Text:** type 1,000 characters using a deterministic test input (never secrets), scroll terminal logs, select text.
3. **Web:** load a local static test page; sustained smooth scrolling; capture frame-time distribution.
4. **Motion:** move windows and animate a controlled, local video sample for comparison.
5. **Recovery:** interrupt network briefly and restore; measure reconnection time and key-release correctness.

For each workload, use 1920×1080 baseline; later add HiDPI and different client sizes.

## 5. Metrics and provenance

| Metric | Unit | Measurement / caveat |
| --- | --- | --- |
| Encoded and transmitted rate | FPS | Separate from client-presented FPS unless instrumented there |
| Capture and encode time | ms p50/p95 | Monotonic timestamps at stage boundaries |
| TX data rate | Kbps and Mbps | Show application vs interface rate separately |
| Frames dropped / queued | count | Bounded queue; distinguish intentional dropping |
| RTT / frame-ack latency | ms | Only when protocol/OS exposes an actual value |
| CPU, memory, energy | %, MiB, observable power | Capture during identical windows |
| Image quality | reference screenshots/SSIM if meaningful | Inspect text edges, UI artifacts and chroma distortion |
| Interactive input response | ms | External camera/high-speed capture or instrumented endpoint, explicitly describe method |

An unavailable metric must display as `N/A`. A UI **must not** fabricate a measured client FPS or end-to-end latency from server-side counters.

### Native client and host pacing checks

- With two AVC420 viewers, increase ACK delay on one connection. Confirm
  the measured ACK latency changes without ratcheting down the selected
  bitrate, FPS or in-flight limit. Verify the second viewer stays responsive
  and that a manual bandwidth mode change still applies.
- With `MACREMOTE_AVC_REFINE_FRAMES=10`, check that Low mode drains each
  refinement when budget permits. Hold ACKs with only one slot left. Verify
  there is no 50 ms refinement poll, new damage uses the reserved slot,
  and the next ACK lets pending work resume without mouse input.
- In the client graphics regression, 64 isolated pixels in two opposite
  corners of a 4K desktop must stay covered by at most 32 uploads totaling
  at most 256 pixels. On a live client, compare the texture with the GDI
  framebuffer after bursty updates and after shrinking the window.
- In Connect, copy a local folder and switch back to the session. Verify the
  format announcement starts on focus without waiting for the next timer.
  Repeat with a TIFF-only image and immediately copy text. Check that the
  newer text wins, only one paste occurs, and scrolling stays responsive.
  Repeat across reconnect. The offline client-clipboard test uses a private
  pasteboard, synthetic content and a mock channel.
- During a slow folder copy on the host, paste from another viewer and
  disconnect the first viewer. Repeat with a newer local copy and with a
  newer remote offer. Check that the stale folder is never announced. The
  server clipboard regression pauses a synthetic provider and checks that
  another thread can acquire the session lock during the read.
- With a static desktop, restore a minimized client and connect a second
  viewer. Both should see the current image without needing a mouse move.
  Repeat after display sleep. Check that idle capture does not keep publishing.
- Run `tools/bench-scaled-dirty.c` against the matching patched headers on
  arm64 and x86_64. Report diff and merge p95 separately from encode latency.
  The 2304-pixel horizontal band spans 18 adjacent tiles in one copy run.
  The full-screen case should still take the bounded full-copy fallback.
- Interrupt a connected session and request a manual reconnect or bandwidth
  change during retry backoff. Verify the request wakes the retry immediately,
  only one connection attempt remains active, and the HUD reports the correct
  operation. Verify a manual retry during the final failure callback with the
  offline invalid-gateway test in `test_client_profile_spec.c`.
- Close a connecting window while its certificate decision is queued. No trust
  decision should be saved, and a second session must remain interactive.
  Repeat with multiple windows and Quit. Observe worker cleanup and check that
  Quit replies once, with a five-second fallback for stuck transport shutdown.
- With Command held, switch from C to E, release Command and type normally.
  Check that neither Ctrl nor Win sticks. Hold both Shift keys and release them
  separately. Repeat with pointer lock and raw modifiers. On an upper monitor,
  check that pointer lock warps to the session window on that monitor.
- Compare small positive and negative trackpad movements on each axis. Check
  direction changes, momentum, fast swipes and a discrete wheel. A movement of
  one negative RDP unit must decode as -1, with no jump of several lines.
  With a queued backlog, verify same-axis fractions add up to the original
  distance. Reverse direction, scroll diagonally, move the pointer or press
  a modifier and check that each boundary remains visible to the receiver.
  During sustained slow writes, check that inbound processing runs between
  input batches and that the last queued release needs no further user input.
- Cover the entire session window briefly, then minimize it for several
  seconds during motion. Verify short occlusions do not pause the peer.
  Compare incoming graphics bytes with a peer supporting Suppress Output.
  Confirm audio continues, a second session remains live, and a static
  desktop changed while hidden refreshes on restore. Repeat across reconnect
  and with a peer lacking suppression support. Minimize during a pending
  resize, change the display scale and restore. Check the final pixel size
  and scale reach the peer without another manual resize.
- Hold the staging lock during a large desktop update and resize the window.
  Check that AppKit still handles input. Stop publishing new frames, release
  the lock and verify the last paint appears even on an idle desktop. Repeat
  while minimizing and restoring the window and while reconnecting.
- Stall outbound input writes while moving the pointer rapidly. Verify AppKit
  can still open the toolbar, that hover updates collapse only up to the next
  key or click, and that game recenter pairs keep their order. At the last
  available movement slot, check a recenter and target enter together. When
  the next pair is refused, click and check the previous accepted position.
  Reconnect during the stall and check that no old click or keystroke reaches
  the new session. Measure input-to-display time during downloads and at idle.
- Drag with a modifier held, then switch windows, minimize, toggle pointer lock
  or reconnect. Verify the button releases at the last remote position before
  the modifier, with no stuck drag or duplicate click on return. Repeat with
  both side buttons and check that a new session inherits no held input.
- In Connect, switch from AVC444v2 to AVC420 on the same graphics channel.
  Check that the codec label follows the largest encoded payload by codec
  in the latest nonempty interval and resets on channel replacement. Compare
  KB/s against graphics surface command bytes over elapsed time. Audio,
  clipboard and transport overhead are excluded. Verify that an idle
  desktop shows zero throughput while retaining its last observed codec.
- In Connect, FPS counts new remote updates with a nonzero Metal presentation
  timestamp in the preceding second. Redrawing the same texture does not count.
  Metal P95 measures the interval from the latest staging commit to presentation
  over that window (up to 256 samples). Check for N/A before the first sample
  and zero FPS with N/A delay after one second of inactivity. A surface resize
  starts a fresh history. The expanded badge shows GDI commits per second.
  Coalescing can hide
  the age of earlier updates. Measure actual input-to-display separately with
  a high-speed camera capturing both the input and the resulting visible change.
- Compare the same scroll, typing and window-drag sequence at 60 Hz and, where
  available, 120 Hz. Record displayed frame intervals and missed refreshes.
  Release the resize handle and verify the last layout is queued immediately.
  Repeat during reconnect and switch between 1x and HiDPI at the same pixel
  dimensions. Verify that identical effective sizes and scales coalesce, that
  a failed send can be retried, and that the final remote size matches.
  With Metal validation enabled in a separate run, check for concurrent texture
  access. Resize during motion, minimize and restore, then stop on a known image.
  Fully cover the window during scrolling. Verify that texture uploads stop
  and uncovering the window presents the latest image without a new input.
  Close a covered window to check shutdown with pending frame notifications.
  Check that the last partial update appears without further input.
  Hold the drawable unavailable on a static desktop. Check the automatic
  retries stop after 16, 32, 64, 128 and 256 ms delays. Restore the drawable
  and trigger a window repaint or a new remote update to confirm recovery. Reconnect at the same dimensions and verify the last
  image stays visible with a waiting indicator until the new desktop is shown.
  Cover and uncover the window during first paint and verify a late callback
  from the previous connection cannot dismiss the indicator.
  A clean remote disconnect offers Close and Reconnect. An initialization
  failure without a native session offers Close only.
- On the WAN profile, hold output blocked past the idle refinement deadline
  while new damage is pending. Check CPU and wait traces for repeated zero-time
  waits. After writes resume, verify that the latest damage reaches the client
  before idle refinement and that key releases still arrive.

## 6. Reporting template

For each run: date; git commit / upstream version; macOS & Windows versions; Apple Silicon model; client name/version; exact RDP negotiated codec; display mode/resolution; port; network profile; workload; 3+ repeated runs; median/p95; failure notes; artifacts and sanitized logs.

## 7. Gates

- **M0:** all Markdown links resolve within the repository; ADR statuses and feature scope are consistent; no runtime code or build claims.
- **M1:** real mstsc secure connection demonstrated, tests reproducible, protocol ADR accepted; native input/Insert compatibility (ADR-0003) and clipboard/IME protocol validation (ADR-0004) documented.
- **M2/M3:** functional/security matrices pass; controlled performance targets measured, failed targets tracked as issues rather than hidden.

Do not reuse historical NuoRDS performance data as a live comparison; it is no longer installed.

## 8. Prior M2 (historical): NLA/SAM demo

The earlier private Alpha used independently paired test SAM credentials and
NLA. A real headless RDP client completed TLS/NLA and GDI bitmaps on loopback.
These were historical tests only; this implementation was removed after owner
review. See [ADR-0007](adr/0007-native-macos-login.md).

## 9. Current Alpha: native macOS account password

- CTest covers CLI contracts, native input, display geometry and preferences,
  codecs, and CLIPRDR. Clipboard callback tests cover overlapping format
  announcements and a new local copy during an outstanding remote request.
- The native remote audio test drives the production capture callback with
  synthetic stereo samples and decodes the Opus packets submitted to
  `rdpsnd`. It checks live PCM ↔ Opus and PCM ↔ AAC switches, rejection of a
  held packet after a mode change or a 150 ms stall, fresh packet recovery,
  0 bytes during mute and stale packet rejection on unmute. It also holds
  the preferences lock during stream lookups, delays the session writer
  across two telemetry samples, and checks for stale state after disconnect.
  Native H.264 tests verify SPS VUI low-latency rewriting
  (`max_num_reorder_frames=0`, `max_dec_frame_buffering=1`), real VideoToolbox
  1080p/1296p roundtrip decoding, and the Low-mode ≤200 KB/s wire budget and
  token-bucket pacer. Swift tests cover `BandwidthMode`, `SessionStatus`, legacy
  profile preservation, and display settings. Client playback, format negotiation
  and end-to-end timing require real RDP sessions.
- The [real TLS/PAM loopback test](../tests/test_loopback.py) starts MacRemote
  with an explicit 127.0.0.1 test bind and an ephemeral port; the headless
  FreeRDP client negotiates TLS, supplies a *nonexistent* username, reaches
  the macOS Shadow authentication callback, and is refused before desktop
  pixels or clipboard exchange.
  It also checks startup with a synthetic leftover verifier from the NLA experiment.
  This avoids supplying the user's actual password or risking lockouts.
- The actual Windows mstsc login happy path **was verified on 2026-11-16**
  using the Windows interactive console session and an already-saved system
  credential; no password was read or exported. Display, pointer and
  bidirectional text/partial image clipboard regression results are recorded in
  [the full report](qa/2026-11-16-full-regression.md).
- The standalone App build executes CTest and Swift regressions before signing.
  The process lifecycle test uses a helper that exits without opening a port
  and verifies that Stop cancels scheduled recovery. Live crash recovery was
  exercised separately in the [Windows regression](qa/2026-11-16-full-regression.md).
- Packaging audits every executable, bundled dylib and the OpenSSL provider.
  The provider must resolve to the same libcrypto that the server bundles.
- Other release gates: H.264/AVC444, clipboard/IME, Karabiner-native input,
  correct certificate trust for Mac login credentials, signing/notarization,
  installer, real LAN load and long-running stability.


## Client RD Gateway validation

The client accepts the always-use RD Gateway route from standard RDP links
and files, including FreeRDP's native PAA portal authentication and explicit
same-credential gateway authentication. Unimplemented default-policy,
automatic/bypass and separate-credential modes fail closed. Gateway TLS
uses the system CA bundle when the bundled OpenSSL has no configured CA file;
the remote desktop's saved certificate is never a gateway trust decision.

The Swift launch-router regression and the bundled client self-test cover
synthetic inputs, explicit/default target and gateway ports, duplicate routing
fields, trusted route matching, missing portal authorization, native settings
mapping and the separation of runtime credentials from Codable launch data.
The client parses external files before confirmation; it does not pass the
original file to FreeRDP after authorization. Unsupported external file
settings are not applied, including device redirection and RemoteApp.
Portal credentials are grouped separately from saved computers. They retain
the existing profile UUID and Keychain password, and match by target, gateway
configuration and account, not by portal URL, file path or session token.
The next portal launch uses its own authorization. Ambiguous accounts require
confirmation, changing the account clears the prefilled password, and forgetting
a credential removes only that record and its Keychain password. A saved portal
credential cannot launch a session directly. The one-shot host-password handoff
is unchanged.

Before release, validate with an authorized RD Gateway and test host:

| Check | Expected |
|---|---|
| Portal launch | User-approved route, normal gateway TLS, target authentication, desktop frame |
| Gateway certificate rejection | No target trust or direct-connection fallback |
| Changed gateway route | Fresh confirmation, no implicit reuse of saved credentials |
| Credential lifetime | No portal token in MacRemote-managed JSON, Keychain or logs |
| Remembered portal login | A fresh authorized launch reuses the matching Keychain password; no direct launch button |
| Forget or change account | Next portal launch prompts for credentials; ordinary favorites and other accounts are unchanged |
| Gateway reconnect and bandwidth switch | Real outcome reported; reopen portal if authorization is no longer valid |
| Existing direct RDP and file import | Correct target/ports, existing display modes, clipboard/audio settings, no regression |

Do not commit portal URLs, session credentials, private host names or raw
authentication logs. A successful offline settings self-test is not an
end-to-end gateway compatibility result.


## Pinned client in the Dock

1. During a client session, choose Options → Keep in Dock for the session app.
   Minimize the session and verify a Dock click restores it.
2. Close the last session. With MacRemote still running, click the pinned
   client. Verify the menu bar popover opens, no standalone connection form
   appears, and the idle client exits. Dismiss the popover and repeat.
3. Quit MacRemote and repeat the Dock click. Verify the same popover opens
   on cold launch. Normal login startup should remain silent.
4. With the client closed, open an untrusted test `.rdp` file and then an
   untrusted `rdp://` URL separately. Each should show only the connection
   confirmation. Cancel each without connecting.

## Application update acceptance

- Both signed release DMGs contain the pinned Sparkle framework, its helpers,
  the matching architecture feed URL, public EdDSA key, required signed-feed
  policy and verification before extraction. The bundled --update-self-test
  must start the actual Sparkle updater successfully (not merely load its framework).
- Stable publication requires both signed feeds; manual builds and previews
  never publish appcasts. Validate feed version, download URL, length and EdDSA signature.
- On an installed build, Check for Updates opens Sparkle's native UI. A valid
  newer signed release installs only after user approval, relaunches the full
  bundle, and retains preferences, Keychain credentials and default-handler identity.
- Reject altered feed or DMG. Verify the server restores the last explicitly selected enabled state
  on ordinary launch, DMG replacement and in-app update. Explicit Stop
  clears the preference; application termination and helper failure do not. Close active remote sessions before installation.
- Test on Apple Silicon and Intel where available; a successful CI package is
  not by itself an end-to-end in-app upgrade test.

## Login item acceptance

- First launch of the installed app registers the main application with macOS
  Service Management. Check System Settings → General → Login Items.
- After logging out and back in, MacRemote opens and starts RDP only if the
  saved server-enabled preference is on. Turning off login launch in either
  the app or System Settings must survive reopening the app.
- If macOS requires approval, the Server settings page exposes the native
  Login Items settings. Verify this with the fixed self-signed release DMG.
