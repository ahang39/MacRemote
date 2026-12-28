# Architecture — MacRemote

Status: **private Alpha: native Mac TLS+PAM account login, standard network/input behavior and SwiftUI menu bar**
See [PRD](PRD.md) for product requirements and [ADR-0001](adr/0001-protocol-stack.md) for the selected FreeRDP foundation (also see [ADR-0005](adr/0005-freerdp-integration.md)).

## 1. Constraints

- Mac host: **Apple Silicon (arm64) or Intel (x86_64), macOS 14+**.
- Standard RDP clients, especially Windows `mstsc`.
- Supported Release baseline attaches to the **existing, already-logged-in macOS graphical session and physical display**. The development source adds an opt-in native-server virtual display fallback if there are zero registered online displays; this still needs actual no-monitor Windows mstsc acceptance.
- Core capture, RDP, input and clipboard work without private macOS APIs or a proprietary relay. Optional manual display re-detection is isolated in a helper that uses an OS-private symbol.
- Networking is plain IP: HY2, WireGuard, Tailscale and SSH forwarding are **external deployment choices**.
- Prefer existing OSS protocol libraries, not a new RDP protocol implementation.

## 2. Conceptual data flow

```text
Windows mstsc / other standard RDP client
             |
    LAN / private TCP forwarding / HY2
             |
    FreeRDP Shadow protocol and graphics layer
       |           |                |
  authentication  virtual channels  graphics transport
       |           |                ^
 session policy   clipboard etc.    |
       |           |       adaptive output / frame acknowledgements
       |           |                ^
       v           v                |
   macOS session adapter ---- capture / encode pipeline
       |                               ^
       v                               |
 authenticated logged-in user    ScreenCaptureKit
       |                         VideoToolbox (if supported)
       v
  physical display + input events
```

The diagram shows **responsibility boundaries**, not a promise of process separation.

## 3. Implemented process and ownership boundaries

Two processes are deliberately retained: the SwiftUI menu-bar application
manages a child RDP server; FreeRDP Shadow, capture, authentication, clipboard
and input remain in the C/Objective-C server. No daemon or IPC framework is
needed.

| Module | Ownership |
| --- | --- |
| SwiftUI app / menu delegate | Native status item, grouped popover cards, live session telemetry and user interaction |
| ServerController | Child-process lifecycle, default bandwidth mode, terminal failures and bounded restart policy |
| DisplayOutputSettings | User choices, effective scale state and visible status |
| DisplayModeService / DisplayModeOperations | CoreGraphics mode discovery and explicitly authorized helper execution |
| DisplayConfigurationStore | Output selection and capture-geometry file persistence |
| ClientDevicePreferences | Per-device output, HiDPI mode, bandwidth mode (`high`/`low`), volume, mute and `rdp-session.json` telemetry |
| src/macremote.c | CLI, server bootstrap, stream hooks and FreeRDP input hooks |
| src/stream/stream_profile.c | Single source of truth for High (LAN) and Low (≤200 KB/s WAN) video/audio/pacing budgets |
| src/device/client_preferences.m | Primary client ownership, remembered profile loading, live stream/audio profile updates and 1 Hz telemetry |
| src/display/device_display.m | Restores remembered display modes and publishes capture geometry |
| src/audio/remote_audio.c | Remote gain, dynamic 128/48 kbps stereo Opus encoding, mute enforcement and byte accounting |
| src/input/mac_clipboard.m | CLIPRDR sessions, advertised snapshots and one in-flight format request per client |
| src/input/clipboard_formats.m | UTF-16/CRLF text and PNG/DIB codec boundary |
| src/graphics/rdp_graphics.c | Standard 32-bit RDPGFX + H.264/AVC420 session configuration |
| patches/freerdp-3.35.0-h264-streaming.patch | Low-latency SPS VUI rewrite, VideoToolbox DataRateLimits, byte pacer, FPS gate and ACK RTT telemetry |
| patches/freerdp-3.35.0-ack-pacing.patch | Idle refinement batches and separate telemetry and diagnostic in-flight peaks |
| patches/freerdp-3.35.0-shadow-output-geometry.patch | Version-controlled FreeRDP 3.35.0 display geometry integration |
| patches/freerdp-3.35.0-first-frame-geometry.patch | Negotiate desktop size from the first captured frame |

Server startup selects the idle surface. The first authenticated client
restores its output profile before waking capture. The capture thread reads
the restored geometry before starting ScreenCaptureKit. Shadow checks the
desktop size on frame updates and confirms outstanding resize requests on
reactivation. A 1920×1080 client with a saved 1920×1080 output should see
no resize even when the idle surface was 2304×1296.

CoreGraphics logical desktop changes alone rebuild capture without changing
the RDP output size. The common
surface viewport maps video, pointer input and cursor feedback, including
letterbox/pillarbox offsets.

### Live streaming preferences

Profile changes and connection transitions publish a separate lookup table of
per-connection profiles and a cached capture FPS limit. Per-frame lookups do
not take the preferences lock or scan connected clients. The 1 Hz telemetry
observer hands a detached snapshot to a serial writer. While a write runs,
only the latest pending sample is retained. Primary changes drain old writes
before removing the session file, and profile changes publish synchronously.

Frame ACK time includes client processing. P50 and P95 are diagnostic
measurements. The selected profile sets bitrate, FPS and in-flight limits.
The byte pacer and startup ACK limits remain independent.

Idle refinement reserves one in-flight slot for new damage and splits larger
batches to fit. Paced streams account for one picture at a time. When there
is no slot, channel activity or the regular telemetry wake rechecks capacity
without a dedicated polling timer. The one-second in-flight peak is tracked
separately from the five-second diagnostic peak.

### Remote volume

When a client authenticates, the server loads its profile using the existing
normalized hostname hash and IP fallback. Additional clients share the
first client's audio setting. When that primary disconnects, the oldest
remaining client becomes primary and its audio setting takes effect while
the current display mode stays in use. On the final disconnect the server
clears effective audio and retains the last key for the display preferences.

The client marker includes the server PID while connected. The popover
uses the marker for its own server process to select the current profile
and disables the audio controls while disconnected. Slider and mute edits
merge into that profile and atomically replace the JSON. Missing audio
fields default to 100% and unmuted. A muted slider edit updates the level
that will be restored on unmute.

The server watches the configuration directory for atomic replacements and
applies effective audio and bandwidth settings live. ScreenCaptureKit supplies
48 kHz stereo PCM. The audio module ramps gain over 5 ms, queues shared 20 ms
PCM blocks and suppresses packets after 200 ms of silence. Each listener's
sound thread selects a negotiated format. High prefers 16-bit PCM. Low prefers
48 kbps Opus or AAC-MS on Wave2 clients, with PCM as a fallback.

Shadow skips new sample broadcasts to a listener with eight or more queued
sound messages. Other listeners and control messages continue independently.
The sender detects skipped blocks by sequence number and resets that listener's
codec after a gap. It checks block age before encoding and again before submission.
At 100 ms or older, it skips that listener's block and resets codec state on
the next fresh block. This trades brief gaps for less catch-up playback after
stalls. These limits do not cover downstream buffering. A mode change
invalidates queued blocks and partial capture input together.
See [ADR-0012](adr/0012-bandwidth-profiles-and-low-latency-h264.md)
for the unified High/Low streaming architecture and low-latency SPS VUI rewrite.

Each audio send rechecks volume and generation after encoding and releases
the settings lock before calling FreeRDP. Mute and 0% invalidate queued
packets. A submission per listener that already passed the final check can
still proceed while mute takes effect. On resume the module resets the encoder and starts at a new PCM
frame with a brief fade-in. Data already handed off to FreeRDP or the network
can drain, and RDP channel control messages can still be exchanged.

## 4. Security boundary

FreeRDP's macOS Shadow PAM callback validates the process owner's Mac
account over TLS, with NLA disabled (ADR-0007). Shadow initializes the
desktop channels only after PAM succeeds. The server attaches to the
existing logged-in desktop, uses macOS TCC grants for capture, and injects
input through Quartz. Default listener binding is all interfaces on TCP 3389;
the CLI and GUI allow a custom port, and the CLI supports an explicit bind IP.
The listener must be protected by a private network/VPN, with certificate
verification before password entry.

## 5. Performance model and diagnostics

Treat capture -> encode -> queue -> RDP transport -> client decode/display as separate stages. Avoid conflating server-side sent FPS with client-presented FPS.

Candidate counters: TX bytes/s, encode codec and pixel mode, captured/encoded/sent FPS, encode p50/p95, capture-to-queue latency p50/p95, queued and dropped frames, transport mode, available client-ack RTT, reconnect count.

Not all counters will be available under every candidate protocol stack. UI must report missing fields as **N/A**, never estimate them without labeling the estimate. Avoid permanent raw keystroke or screen collection.

Input events and key-release handling must not be stalled by long video encoding queues. Bounded queues and cancellation are required.

### Mac client frame delivery

The graphics channel counts encoded surface command bytes by codec before
forwarding each command to GDI. The HUD drains those atomic counters once
per successful sample, dividing by actual elapsed time. Its codec label
follows the largest payload in the last nonempty interval. The connection
worker samples UDP readiness so the HUD avoids the FreeRDP tunnel lock.
Each timer tick publishes at most one changed telemetry snapshot to SwiftUI.

AppKit records the latest requested desktop size and wakes the connection
worker. The worker sends the monitor layout outside the session lock.
A successful request call means the size was accepted locally. The peer
may decline dynamic resolution or lack the display control channel.

When AppKit reports full occlusion the client suspends local frame notifications.
After 500 ms of continuous occlusion the connection worker asks a peer that
negotiated RDP Suppress Output to pause display updates. Restoring the window
wakes the worker and requests output for the current desktop rectangle. GDI
continues accepting in-flight updates, including from peers that ignore the
request. Audio and clipboard channels stay connected. Reconnects preserve
window visibility and reset the peer's suppression state.

The Metal view tries to acquire the staging lock without waiting for a paint
or resize. On contention it preserves pending damage and schedules one retry,
backing off from 1 to 8 ms. New frame notifications can trigger an earlier
draw. A successful read or an idle buffer cancels the fallback. Telemetry
uses a separate nonblocking snapshot and skips busy samples.

A single staging allocation stays locked during the synchronous Metal
texture upload. The producer can wait for that copy. A failed presentation
gets at most five automatic retries before waiting for fresh damage or a
window redraw. Window restoration resets the retry budget.

### Native input and Karabiner

The Mac client enqueues keyboard, mouse and wheel events on the UI thread.
The connection worker wakes on a manual-reset event and checks inbound traffic
after at most 32 queued events. A nonempty queue keeps the wake event
signaled. Input writes run
outside the session mutex. Adjacent absolute hover updates replace one another.
Adjacent wheel fractions at the same point can share one packet up to 120
units on a single axis in one direction. No timer delays the first movement.
Drag and pointer-lock movements retain their order. A pointer-lock recenter
and its target occupy a single queue entry. If admission fails, the anchor
keeps its previous coordinates for the next click. Fractional deltas accumulate
until the rounded position changes. The 256-entry queue reserves
32 slots for key and button transitions. If even that reserve runs out, the last
slot releases held input. Connection changes discard queued events. Enqueue
success does not confirm delivery to the peer.

Keep RDP **physical scancodes** separate from **Unicode text input**. Normalize modifiers/key transitions once, then select a verified macOS backend. ADR-0008 selects an in-process Karabiner basic-rule filter over native FreeRDP CGEvents, preserving original Quartz behavior when the configuration is absent. This is current-rule compatibility, not HID injection or Karabiner engine reuse. Do not install a separate key remapper, alter Karabiner configuration, or silently enable CGEventTap fallback. See [ADR-0003](adr/0003-native-input-karabiner.md).

### Clipboard and IME boundaries

Windows `CF_UNICODETEXT` uses CRLF; macOS plain text typically uses LF. Normalize only **plain text at the format boundary**, and track clipboard update source/generation to prevent loops. Never synthesize paste on clipboard update. Extra blank lines and duplicated user paste actions are separate failure classes. See [ADR-0004](adr/0004-clipboard-interoperability.md).

## 6. Platform limitations / risks

- ScreenCaptureKit and TCC require interaction with the logged-in user session; a root service does not bypass this design issue.
- FileVault pre-boot, system login screen, and independent terminal-server sessions are out of MVP scope.
- Physical display mode is first. Headless or virtual display behavior requires separate validation and will not rely on private APIs for core availability.
- VideoToolbox availability does not guarantee that the chosen RDP stack can negotiate AVC444; validate client and server capabilities end to end.

## 7. Current verification boundary

The native tests exercise geometry, remote audio, clipboard, Karabiner
input, graphics and the CLI. The audio test injects synthetic stereo samples
through the production capture callback and decodes the outgoing Opus packets.
Swift tests cover display and audio preferences and drive the menu controller against
an isolated helper process to verify error reporting and retry cancellation.
The Windows mstsc Classic login/display path has been verified, while rapid
typing, Windows image clipboard exchange, audio and all HiDPI interactions
still require real-client regression.

The pinned FreeRDP patch series is applied with explicit compatibility checks
and requires the exact upstream commit. Native and Swift build checks are automated; source
checks do not substitute for a real Windows RDP session.
