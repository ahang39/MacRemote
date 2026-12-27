#ifndef MACREMOTE_RDP_CLIENT_SESSION_H
#define MACREMOTE_RDP_CLIENT_SESSION_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#include "rdp_client_gfx.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    MR_CLIENT_BANDWIDTH_HIGH = 0, /* High Bandwidth: AVC444v2 + RDPEUDP + 15 ms PCM audio + HiDPI */
    MR_CLIENT_BANDWIDTH_LOW = 1   /* Low Bandwidth: AVC420 + RDPEUDP + broadband-low tuning + 1080p cap */
} MRClientBandwidthMode;

typedef enum {
    MR_CLIENT_STATE_IDLE = 0,
    MR_CLIENT_STATE_CONNECTING = 1,
    MR_CLIENT_STATE_CONNECTED = 2,
    MR_CLIENT_STATE_RECONNECTING = 3,
    MR_CLIENT_STATE_DISCONNECTED = 4,
    MR_CLIENT_STATE_FAILED = 5
} MRClientState;

typedef struct {
    MRClientBandwidthMode mode;
    bool enableAvc444;
    bool enableAvc420;
    bool enableUdpMultitransport;
    bool disableWallpaper;
    bool disableFullWindowDrag;
    bool disableMenuAnims;
    bool networkAutoDetect;
    uint32_t connectionType;
    uint32_t maxDisplayWidth;  /* 0 = uncapped */
    uint32_t maxDisplayHeight; /* 0 = uncapped */
} MRClientProfileSpec;

typedef struct {
    const char *host;
    uint16_t port;
    const char *username;
    const char *domain;
    const char *password;
    /* Only resolved, user-authorized routing settings cross this boundary. */
    const char *gatewayHostname;
    uint16_t gatewayPort;
    uint32_t gatewayUsageMethod;       /* 0=direct, 1=always gateway */
    int32_t gatewayCredentialsSource;  /* -1=unspecified */
    bool gatewayUseSameCredentials;
    const char *gatewayAccessToken;    /* Session-only credential */
    bool disableClipboard;
    bool disableAudioPlayback;
    const char *trustedCertFingerprint; /* Optional pre-trusted SHA-256 fingerprint */
    uint32_t initialWidth;
    uint32_t initialHeight;
    uint32_t scalePercent;              /* 100..200 */
    MRClientBandwidthMode bandwidthMode;
} MRClientConfig;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    int64_t bytesPerSec;       /* Encoded graphics payload only, -1 if unavailable */
    bool transportUdpReady;
    MRClientBandwidthMode mode;
    char codecLabel[32];       /* Dominant codec by payload in last nonempty interval */
} MRClientTelemetry;

typedef enum {
    MR_CERT_REJECT = 0,
    MR_CERT_ACCEPT_PERMANENT = 1,
    MR_CERT_ACCEPT_TEMPORARY = 2
} MRCertDecision;

typedef struct {
    void (*onStateChanged)(MRClientState state, const char *message, void *userData);
    void (*onFrameReady)(void *userData);
    void (*onDesktopResized)(uint32_t width, uint32_t height, void *userData);
    MRCertDecision (*onVerifyCertificate)(
        const char *host,
        uint16_t port,
        const char *commonName,
        const char *fingerprint,
        bool isChanged,
        void *userData);
} MRClientCallbacks;

typedef struct MRClientSession MRClientSession;

/* Verify the bundled authentication crypto without starting a session. */
bool mr_client_crypto_self_test(void);
/* Exercise native RD Gateway settings with synthetic, offline fixtures. */
bool mr_client_gateway_self_test(void);

/* Pure spec helper for both runtime configuration and unit tests. */
MRClientProfileSpec mr_client_profile_spec(MRClientBandwidthMode mode);

/* Returns true if a mid-session disconnect error should trigger automatic reconnect. */
bool mr_client_is_recoverable_disconnect(uint32_t lastError, uint32_t errorInfo);

/* Compute target pixel dimensions for disp / initial connection respecting mode caps. */
void mr_client_compute_target_size(
    MRClientBandwidthMode mode,
    uint32_t requestedWidth,
    uint32_t requestedHeight,
    uint32_t *outWidth,
    uint32_t *outHeight);

/* Scale Windows DesktopScaleFactor proportionally when target resolution is capped. */
uint32_t mr_client_compute_effective_scale(
    MRClientBandwidthMode mode,
    uint32_t requestedWidth,
    uint32_t requestedHeight,
    uint32_t requestedScalePercent);

MRClientSession *mr_client_session_create(
    const MRClientConfig *config,
    const MRClientCallbacks *callbacks,
    void *userData);

void mr_client_session_destroy(MRClientSession *session);

bool mr_client_session_start(MRClientSession *session);
void mr_client_session_disconnect(MRClientSession *session);

/* Worker requests display suppression only after sustained occlusion. */
void mr_client_session_set_visible(MRClientSession *session, bool visible);

/* Reconnect after a drop or failure (re-enables UDP transport probe). */
bool mr_client_session_reconnect(MRClientSession *session);

/* Live switch between High Bandwidth and Low Bandwidth modes via fast reconnect. */
bool mr_client_session_switch_mode(MRClientSession *session, MRClientBandwidthMode nextMode);

/* True accepts the latest size for negotiation or a worker DISP write, not delivery. */
bool mr_client_session_request_resize(
    MRClientSession *session,
    uint32_t pixelWidth,
    uint32_t pixelHeight,
    uint32_t scalePercent);

/* Retry MR_GFX_BUSY on a later UI turn, even if no new paint arrives. */
MRClientGfxResult mr_client_session_try_consume_frame(
    MRClientSession *session,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *consumerUserData);

/* Thread-safe. Success means accepted for the current connection's worker.
 * Only consecutive absolute hover events may replace one another. */
bool mr_client_session_send_key(MRClientSession *session, uint16_t macKeyCode, bool isDown);
void mr_client_session_release_all_keys(MRClientSession *session);
void mr_client_session_release_input(MRClientSession *session);
bool mr_client_session_send_hover(MRClientSession *session, uint16_t x, uint16_t y);
bool mr_client_session_send_mouse_move(MRClientSession *session, uint16_t x, uint16_t y);
/* Accept the pointer-lock center and target together or reject both. */
bool mr_client_session_send_recentered_move(MRClientSession *session, uint16_t centerX,
                                            uint16_t centerY, uint16_t x, uint16_t y);
bool mr_client_session_send_mouse_button(
    MRClientSession *session,
    uint8_t button, /* 0=left, 1=right, 2=middle, 3=x1, 4=x2 */
    bool isDown,
    uint16_t x,
    uint16_t y);
bool mr_client_session_send_wheel(
    MRClientSession *session,
    int32_t deltaY,
    int32_t deltaX,
    uint16_t x,
    uint16_t y);

/* Poll local macOS clipboard changes (safe to call on a periodic timer or window focus). */
void mr_client_session_poll_clipboard(MRClientSession *session);

/* False when busy. Keep the prior sample until the next timer tick. */
bool mr_client_session_try_get_telemetry(MRClientSession *session, MRClientTelemetry *out);

#ifdef __cplusplus
}
#endif

#endif /* MACREMOTE_RDP_CLIENT_SESSION_H */
