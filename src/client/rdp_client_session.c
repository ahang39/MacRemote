#define __STDC_WANT_LIB_EXT1__ 1
#include "rdp_client_session.h"
#include "rdp_client_audio.h"
#include "rdp_client_clipboard.h"
#include "rdp_client_input.h"
#include "rdp_client_traffic.h"
#include "rdp_client_visibility.h"

#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <freerdp/addin.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/error.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/input.h>
#include <freerdp/multitransport.h>
#include <freerdp/settings.h>
#include <winpr/custom-crypto.h>
#include <winpr/handle.h>
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

typedef struct {
    rdpClientContext common;
    MRClientSession *session;
    pcRdpgfxSurfaceCommand surfaceCommand;
} MRFreeRDPContext;

struct MRClientSession {
    pthread_mutex_t lock;
    pthread_cond_t retryWake;
    pthread_t thread;
    bool threadStarted;
    atomic_bool stopRequested;
    atomic_bool reconnectRequested;
    atomic_bool workerExited;
    atomic_bool resetUdpFallback;
    atomic_bool udpReady;
    atomic_int targetMode;

    char *host;
    uint16_t port;
    char *username;
    char *domain;
    char *password;
    char *gatewayHostname;
    uint16_t gatewayPort;
    uint32_t gatewayUsageMethod;
    int32_t gatewayCredentialsSource;
    bool gatewayUseSameCredentials;
    char *gatewayAccessToken;
    bool disableClipboard;
    bool disableAudioPlayback;
    char *trustedCertFingerprint;

    uint32_t requestedWidth;
    uint32_t requestedHeight;
    uint32_t requestedScalePercent;
    bool pendingResize;

    DispClientContext *disp;
    uint32_t sentWidth, sentHeight, sentScale;
    uint64_t lastLayoutNs;

    MRClientCallbacks callbacks;
    void *userData;

    MRClientGfxBuffer *gfx;
    MRClientClipboard *clipboard;
    HANDLE workerWake;
    uint64_t hiddenSinceNs;
    bool displayChanged;
    MRInputQueue inputQueue;
    /* Only the connection worker tracks successfully transmitted input. */
    MRClientKeyState keyState;
    uint8_t heldButtons;
    uint16_t pointerX, pointerY;

    /* Guarded by lock while active on worker thread. */
    freerdp *instance;
    RdpgfxClientContext *rdpgfx;
    bool connected;

    /* Telemetry accumulators (guarded by lock). */
    uint64_t lastSampleNs;
    uint64_t lastCommittedFrames;
    MRClientTraffic traffic;
    uint64_t trafficStartNs;
    uint32_t measuredFps;
    int64_t measuredBytesPerSec;
    const char *activeCodecLabel;
};

static bool drain_input(MRClientSession *s, uint64_t *hiddenSinceNs);
static void release_on_worker(MRClientSession *s);

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

/* Exercise the same WinPR/OpenSSL runtime used for Windows NLA.
 * Fixed public test vectors; no network or user credentials. */
bool mr_client_crypto_self_test(void) {
    static const uint8_t md4Expected[] = {
        0xa4, 0x48, 0x01, 0x7a, 0xaf, 0x21, 0xd8, 0x52,
        0x5f, 0xc1, 0x0a, 0xe8, 0x7a, 0xa6, 0x72, 0x9d
    };
    static const uint8_t rc4Expected[] = {
        0xbb, 0xf3, 0x16, 0xe8, 0xd9, 0x40, 0xaf, 0x0a, 0xd3
    };
    uint8_t md4[sizeof(md4Expected)] = {0};
    uint8_t rc4[sizeof(rc4Expected)] = {0};

    if (!winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT)) return false;
    if (!winpr_Digest(WINPR_MD_MD4, "abc", 3, md4, sizeof(md4)) ||
        memcmp(md4, md4Expected, sizeof(md4)) != 0) {
        fprintf(stderr, "MacRemote crypto self-test: MD4 failed\n");
        return false;
    }
    WINPR_RC4_CTX *ctx = winpr_RC4_New("Key", 3);
    if (!ctx) {
        fprintf(stderr, "MacRemote crypto self-test: RC4 initialization failed\n");
        return false;
    }
    BOOL ok = winpr_RC4_Update(ctx, sizeof(rc4), "Plaintext", rc4);
    winpr_RC4_Free(ctx);
    if (!ok || memcmp(rc4, rc4Expected, sizeof(rc4)) != 0) {
        fprintf(stderr, "MacRemote crypto self-test: RC4 failed\n");
        return false;
    }
    puts("MACREMOTE_CLIENT_CRYPTO_SELF_TEST=PASS (MD4, RC4)");
    return true;
}

static pthread_once_t g_wlog_once = PTHREAD_ONCE_INIT;

static void configure_freerdp_wlog_once(void) {
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') return;

    char dirPath[1024];
    int dn = snprintf(dirPath, sizeof(dirPath), "%s/Library/Logs/MacRemote", home);
    if (dn <= 0 || (size_t)dn >= sizeof(dirPath)) return;
    (void)mkdir(dirPath, 0700);

    wLog *root = WLog_GetRoot();
    if (!root) return;
    WLog_SetLogLevel(root, WLOG_WARN);
    if (WLog_SetLogAppenderType(root, WLOG_APPENDER_FILE)) {
        wLogAppender *appender = WLog_GetLogAppender(root);
        if (appender) {
            WLog_ConfigureAppender(appender, "outputfilename", (void *)"freerdp.log");
            WLog_ConfigureAppender(appender, "outputfilepath", (void *)dirPath);
        }
    }
}

static void client_diag_log(const char *fmt, ...) {
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') return;

    char dirPath[1024];
    char logPath[1024];
    int dn = snprintf(dirPath, sizeof(dirPath), "%s/Library/Logs/MacRemote", home);
    int ln = snprintf(logPath, sizeof(logPath), "%s/Library/Logs/MacRemote/client.log", home);
    if (dn <= 0 || (size_t)dn >= sizeof(dirPath) || ln <= 0 || (size_t)ln >= sizeof(logPath)) {
        return;
    }

    (void)mkdir(dirPath, 0700);
    struct stat st;
    const char *mode = "a";
    if (stat(logPath, &st) == 0 && st.st_size > 512 * 1024) {
        mode = "w";
    }
    FILE *fp = fopen(logPath, mode);
    if (!fp) return;

    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    struct tm tmNow;
    localtime_r(&now.tv_sec, &tmNow);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmNow);
    fprintf(fp, "[%s] ", ts);

    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fputc('\n', fp);
    fclose(fp);
}

bool mr_client_is_recoverable_disconnect(uint32_t lastError, uint32_t errorInfo) {
    if (errorInfo == ERRINFO_GRAPHICS_SUBSYSTEM_FAILED) {
        return true;
    }
    if (errorInfo != 0) {
        return false;
    }
    if (lastError == FREERDP_ERROR_CONNECT_TRANSPORT_FAILED ||
        lastError == FREERDP_ERROR_CONNECT_FAILED) {
        return true;
    }
    return false;
}

static void emit_state(MRClientSession *s, MRClientState state, const char *msg) {
    if (s && s->callbacks.onStateChanged) {
        s->callbacks.onStateChanged(state, msg ? msg : "", s->userData);
    }
}

static void wait_for_retry(MRClientSession *s, uint32_t totalMs, bool tcpOnly,
                           int attempt, int maxAttempts) {
    char status[96];
    snprintf(status, sizeof(status),
             tcpOnly ? "Reconnecting over TCP (%d/%d)…" : "Reconnecting (%d/%d)…",
             attempt, maxAttempts);
    emit_state(s, MR_CLIENT_STATE_RECONNECTING, status);
    const uint64_t deadline = monotonic_ns() + (uint64_t)totalMs * 1000000ULL;
    pthread_mutex_lock(&s->lock);
    while (!atomic_load(&s->stopRequested) && !atomic_load(&s->reconnectRequested)) {
        const uint64_t now = monotonic_ns();
        if (now >= deadline) break;
        const uint64_t remaining = deadline - now;
        const struct timespec delay = {
            .tv_sec = (time_t)(remaining / 1000000000ULL),
            .tv_nsec = (long)(remaining % 1000000000ULL)
        };
        if (pthread_cond_timedwait_relative_np(&s->retryWake, &s->lock, &delay) != 0) break;
    }
    pthread_mutex_unlock(&s->lock);
}

static char *dup_str(const char *s) {
    if (!s || s[0] == '\0') return NULL;
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

MRClientProfileSpec mr_client_profile_spec(MRClientBandwidthMode mode) {
    MRClientProfileSpec spec;
    memset(&spec, 0, sizeof(spec));
    spec.mode = mode;
    spec.enableAvc420 = true;
    spec.enableUdpMultitransport = true;

    if (mode == MR_CLIENT_BANDWIDTH_LOW) {
        spec.enableAvc444 = false;
        spec.disableWallpaper = true;
        spec.disableFullWindowDrag = true;
        spec.disableMenuAnims = true;
        spec.networkAutoDetect = true;
        spec.connectionType = CONNECTION_TYPE_BROADBAND_LOW;
        spec.maxDisplayWidth = 1920;
        spec.maxDisplayHeight = 1080;
    } else {
        spec.enableAvc444 = true;
        spec.disableWallpaper = false;
        spec.disableFullWindowDrag = false;
        spec.disableMenuAnims = false;
        spec.networkAutoDetect = false;
        spec.connectionType = CONNECTION_TYPE_LAN;
        /* Keep within H.264/AVC444 hardware encoder 4K limit (<= 3840x2160) while preserving aspect ratio. */
        spec.maxDisplayWidth = 3840;
        spec.maxDisplayHeight = 2160;
    }
    return spec;
}

void mr_client_compute_target_size(
    MRClientBandwidthMode mode,
    uint32_t requestedWidth,
    uint32_t requestedHeight,
    uint32_t *outWidth,
    uint32_t *outHeight) {
    uint32_t w = requestedWidth >= 200 ? requestedWidth : 1280;
    uint32_t h = requestedHeight >= 200 ? requestedHeight : 800;

    MRClientProfileSpec spec = mr_client_profile_spec(mode);
    if (spec.maxDisplayWidth > 0 && spec.maxDisplayHeight > 0) {
        if (w > spec.maxDisplayWidth || h > spec.maxDisplayHeight) {
            double scaleW = (double)spec.maxDisplayWidth / (double)w;
            double scaleH = (double)spec.maxDisplayHeight / (double)h;
            double s = scaleW < scaleH ? scaleW : scaleH;
            w = (uint32_t)((double)w * s);
            h = (uint32_t)((double)h * s);
        }
    }

    if (w > DISPLAY_CONTROL_MAX_MONITOR_WIDTH) w = DISPLAY_CONTROL_MAX_MONITOR_WIDTH;
    if (h > DISPLAY_CONTROL_MAX_MONITOR_HEIGHT) h = DISPLAY_CONTROL_MAX_MONITOR_HEIGHT;
    if (w < DISPLAY_CONTROL_MIN_MONITOR_WIDTH) w = DISPLAY_CONTROL_MIN_MONITOR_WIDTH;
    if (h < DISPLAY_CONTROL_MIN_MONITOR_HEIGHT) h = DISPLAY_CONTROL_MIN_MONITOR_HEIGHT;

    /* RDPGFX H.264 requires even dimensions. */
    w &= ~1u;
    h &= ~1u;

    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
}

uint32_t mr_client_compute_effective_scale(
    MRClientBandwidthMode mode,
    uint32_t requestedWidth,
    uint32_t requestedHeight,
    uint32_t requestedScalePercent) {
    uint32_t baseScale = requestedScalePercent < 100 ? 100
                       : (requestedScalePercent > 500 ? 500 : requestedScalePercent);
    if (baseScale <= 100 || requestedWidth < 200 || requestedHeight < 200) {
        return baseScale;
    }

    uint32_t targetW = 0, targetH = 0;
    mr_client_compute_target_size(mode, requestedWidth, requestedHeight, &targetW, &targetH);
    if (targetW >= requestedWidth && targetH >= requestedHeight) {
        return baseScale;
    }

    double ratioW = (double)targetW / (double)requestedWidth;
    double ratioH = (double)targetH / (double)requestedHeight;
    double ratio = ratioW < ratioH ? ratioW : ratioH;
    double scaled = (double)baseScale * ratio;
    /* Snap to Windows RDP 25% DPI step (100, 125, 150, 175, 200, ...). */
    uint32_t snapped = ((uint32_t)(scaled + 12.5) / 25u) * 25u;
    if (snapped < 100) snapped = 100;
    if (snapped > 500) snapped = 500;
    return snapped;
}

static void wake_display_locked(MRClientSession *s) {
    s->displayChanged = true;
    if (s->connected) (void)SetEvent(s->workerWake);
}

static void flush_resize(MRClientSession *s) {
    pthread_mutex_lock(&s->lock);
    DispClientContext *disp = s->disp;
    if (!s->pendingResize || !disp || !disp->SendMonitorLayout) {
        pthread_mutex_unlock(&s->lock);
        return;
    }
    const uint32_t width = s->requestedWidth, height = s->requestedHeight;
    const uint32_t scale = s->requestedScalePercent;
    MRClientBandwidthMode mode = (MRClientBandwidthMode)atomic_load(&s->targetMode);
    uint32_t w = 0, h = 0;
    mr_client_compute_target_size(mode, width, height, &w, &h);
    uint32_t effectiveScale = mr_client_compute_effective_scale(
        mode, width, height, scale);

    /* AppKit can report the final drawable size again after live resize.
     * Only suppress recent successful duplicates, never a failed send. */
    const uint64_t now = monotonic_ns();
    s->pendingResize = false;
    if (s->lastLayoutNs && now - s->lastLayoutNs < 500000000ULL &&
        s->sentWidth == w && s->sentHeight == h && s->sentScale == effectiveScale) {
        pthread_mutex_unlock(&s->lock);
        return;
    }
    pthread_mutex_unlock(&s->lock);

    DISPLAY_CONTROL_MONITOR_LAYOUT layout;
    memset(&layout, 0, sizeof(layout));
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Left = 0;
    layout.Top = 0;
    layout.Width = w;
    layout.Height = h;
    layout.PhysicalWidth = (w * 254u) / 960u;
    layout.PhysicalHeight = (h * 254u) / 960u;
    if (layout.PhysicalWidth < DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_WIDTH) {
        layout.PhysicalWidth = DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_WIDTH;
    }
    if (layout.PhysicalHeight < DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_HEIGHT) {
        layout.PhysicalHeight = DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_HEIGHT;
    }
    layout.Orientation = ORIENTATION_LANDSCAPE;
    layout.DesktopScaleFactor = effectiveScale;
    layout.DeviceScaleFactor = effectiveScale >= 180 ? 180 : (effectiveScale >= 140 ? 140 : 100);
    /* FreeRDP serializes DISP close with writes. Only this worker tears down
     * the plugin. A request arriving during the write stays pending. */
    UINT rc = disp->SendMonitorLayout(disp, 1, &layout);
    pthread_mutex_lock(&s->lock);
    if (rc == CHANNEL_RC_OK && s->disp == disp) {
        s->sentWidth = w;
        s->sentHeight = h;
        s->sentScale = effectiveScale;
        s->lastLayoutNs = now;
    } else {
        s->lastLayoutNs = 0;
        s->pendingResize = true;
    }
    pthread_mutex_unlock(&s->lock);
}

/* FreeRDP updates its plain counters on the dynamic channel thread. Never
 * read them from the AppKit timer or hold the session mutex through decode. */
static UINT observe_surface(RdpgfxClientContext *gfx, const RDPGFX_SURFACE_COMMAND *cmd) {
    rdpGdi *gdi = (rdpGdi *)gfx->custom;
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)gdi->context;
    MRClientTraffic *traffic = &mctx->session->traffic;
    mr_traffic_record(traffic, cmd->codecId, cmd->length);
    return mctx->surfaceCommand(gfx, cmd);
}

static void update_gfx_stats_locked(MRClientSession *s, uint64_t nowNs, uint64_t frames) {
    if (nowNs <= s->lastSampleNs || frames < s->lastCommittedFrames) return;
    const double elapsedSec = (double)(nowNs - s->lastSampleNs) / 1e9;
    s->measuredFps = (uint32_t)((double)(frames - s->lastCommittedFrames) / elapsedSec + 0.5);
    s->measuredBytesPerSec = -1;
    if (s->rdpgfx) {
        const uint64_t bytes = mr_traffic_sample(&s->traffic, &s->activeCodecLabel);
        if (nowNs > s->trafficStartNs)
            s->measuredBytesPerSec = (int64_t)((double)bytes * 1e9 / (double)(nowNs - s->trafficStartNs));
        s->trafficStartNs = nowNs;
    }
    s->lastSampleNs = nowNs;
    s->lastCommittedFrames = frames;
}

static BOOL on_end_paint(rdpContext *context) {
    if (!context || !context->gdi || !context->gdi->primary || !context->gdi->primary->hdc) {
        return TRUE;
    }
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)context;
    MRClientSession *s = mctx->session;
    rdpGdi *gdi = context->gdi;
    HGDI_WND hwnd = gdi->primary->hdc->hwnd;
    if (!hwnd || !hwnd->invalid || hwnd->invalid->null || gdi->suppressOutput) {
        return TRUE;
    }

    MRClientDirtyRect stackRects[MR_CLIENT_GFX_MAX_DIRTY_RECTS];
    size_t count = 0;
    /* Compact fragmented paints before taking the staging lock. Keep the
     * GDI bounding box fallback for pathological lists to bound CPU time. */
    if (hwnd->ninvalid > 0 && hwnd->ninvalid <= 1024 && hwnd->cinvalid) {
        for (INT32 i = 0; i < hwnd->ninvalid; ++i) {
            MRClientDirtyRect r = { hwnd->cinvalid[i].x, hwnd->cinvalid[i].y,
                                    hwnd->cinvalid[i].w, hwnd->cinvalid[i].h };
            if (hwnd->ninvalid <= MR_CLIENT_GFX_MAX_DIRTY_RECTS) {
                stackRects[count++] = r;
            } else {
                bool full = false;
                count = mr_client_gfx_merge_dirty_rects(
                    stackRects, count, MR_CLIENT_GFX_MAX_DIRTY_RECTS, &r, 1,
                    (uint32_t)gdi->width, (uint32_t)gdi->height, &full);
                if (full) break;
            }
        }
    }
    if (count > 0 && hwnd->ninvalid > MR_CLIENT_GFX_MAX_DIRTY_RECTS) {
        /* Dense or overlapping damage can be cheaper as one contiguous copy. */
        int64_t pixels = 0;
        for (size_t i = 0; i < count; ++i)
            pixels += (int64_t)stackRects[i].width * stackRects[i].height;
        if (pixels >= (int64_t)hwnd->invalid->w * hwnd->invalid->h)
            count = 0;
    }
    if (count == 0) {
        stackRects[0].x = hwnd->invalid->x;
        stackRects[0].y = hwnd->invalid->y;
        stackRects[0].width = hwnd->invalid->w;
        stackRects[0].height = hwnd->invalid->h;
        count = 1;
    }

    bool committed = mr_client_gfx_commit_dirty(
        s->gfx,
        gdi->primary_buffer,
        (uint32_t)gdi->width,
        (uint32_t)gdi->height,
        (uint32_t)gdi->stride,
        stackRects,
        count);

    hwnd->invalid->null = TRUE;
    hwnd->ninvalid = 0;

    if (committed && s->callbacks.onFrameReady) {
        s->callbacks.onFrameReady(s->userData);
    }
    return TRUE;
}

static BOOL on_desktop_resize(rdpContext *context) {
    if (!context || !context->gdi || !context->settings) {
        return FALSE;
    }
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)context;
    MRClientSession *s = mctx->session;

    UINT32 w = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
    if (!gdi_resize(context->gdi, w, h)) {
        return FALSE;
    }
    if (!mr_client_gfx_resize(s->gfx, w, h)) {
        return FALSE;
    }
    if (s->callbacks.onDesktopResized) {
        s->callbacks.onDesktopResized(w, h, s->userData);
    }
    return TRUE;
}

static void on_channel_connected(void *context, const ChannelConnectedEventArgs *e) {
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)context;
    MRClientSession *s = mctx->session;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        RdpgfxClientContext *gfx = (RdpgfxClientContext *)e->pInterface;
        if (mctx->common.context.gdi && gfx &&
            gdi_graphics_pipeline_init(mctx->common.context.gdi, gfx) && gfx->SurfaceCommand) {
            mctx->surfaceCommand = gfx->SurfaceCommand;
            gfx->SurfaceCommand = observe_surface;
        }
        pthread_mutex_lock(&s->lock);
        s->rdpgfx = gfx && gfx->SurfaceCommand == observe_surface ? gfx : NULL;
        (void)mr_traffic_sample(&s->traffic, &s->activeCodecLabel);
        s->trafficStartNs = monotonic_ns();
        s->activeCodecLabel = "";
        pthread_mutex_unlock(&s->lock);
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        pthread_mutex_lock(&s->lock);
        s->disp = (DispClientContext *)e->pInterface;
        s->lastLayoutNs = 0;
        wake_display_locked(s);
        pthread_mutex_unlock(&s->lock);
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        mr_client_clipboard_attach(s->clipboard, (CliprdrClientContext *)e->pInterface);
    }
}

static void on_channel_disconnected(void *context, const ChannelDisconnectedEventArgs *e) {
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)context;
    MRClientSession *s = mctx->session;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        RdpgfxClientContext *gfx = (RdpgfxClientContext *)e->pInterface;
        pthread_mutex_lock(&s->lock);
        if (s->rdpgfx == gfx) {
            s->rdpgfx = NULL;
            s->activeCodecLabel = "";
            s->measuredBytesPerSec = -1;
        }
        pthread_mutex_unlock(&s->lock);
        if (mctx->common.context.gdi && gfx) {
            if (gfx->SurfaceCommand == observe_surface) gfx->SurfaceCommand = mctx->surfaceCommand;
            gdi_graphics_pipeline_uninit(mctx->common.context.gdi, gfx);
        }
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        pthread_mutex_lock(&s->lock);
        if (s->disp == (DispClientContext *)e->pInterface) {
            s->disp = NULL;
        }
        pthread_mutex_unlock(&s->lock);
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        mr_client_clipboard_detach(s->clipboard, (CliprdrClientContext *)e->pInterface);
    }
}

static BOOL on_load_channels(freerdp *instance) {
    if (!instance || !instance->context || !instance->context->channels || !instance->context->settings) {
        return FALSE;
    }
    return freerdp_client_load_addins(instance->context->channels, instance->context->settings);
}

static BOOL on_pre_connect(freerdp *instance) {
    if (!instance || !instance->context || !instance->context->settings) {
        return FALSE;
    }
    if (PubSub_SubscribeChannelConnected(instance->context->pubSub, on_channel_connected) < 0) {
        return FALSE;
    }
    if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub, on_channel_disconnected) < 0) {
        return FALSE;
    }
    return TRUE;
}

static void reset_input_locked(MRClientSession *s) {
    s->inputQueue.head = s->inputQueue.count = 0;
    (void)ResetEvent(s->workerWake);
    s->displayChanged = false;
    mr_client_input_state_reset(&s->keyState);
    s->heldButtons = 0;
    s->pointerX = s->pointerY = 0;
}

static BOOL on_post_connect(freerdp *instance) {
    if (!instance || !instance->context) {
        return FALSE;
    }
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)instance->context;
    MRClientSession *s = mctx->session;

    if (!gdi_init(instance, PIXEL_FORMAT_BGRA32)) {
        return FALSE;
    }
    instance->context->update->EndPaint = on_end_paint;
    instance->context->update->DesktopResize = on_desktop_resize;

    UINT32 w = freerdp_settings_get_uint32(instance->context->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(instance->context->settings, FreeRDP_DesktopHeight);
    if (!mr_client_gfx_resize(s->gfx, w, h)) {
        return FALSE;
    }

    uint64_t committed = 0;
    mr_client_gfx_get_state(s->gfx, NULL, NULL, NULL, &committed);
    pthread_mutex_lock(&s->lock);
    reset_input_locked(s);
    atomic_store(&s->udpReady, false);
    s->connected = true;
    s->lastSampleNs = monotonic_ns();
    s->lastCommittedFrames = committed;
    s->measuredFps = 0;
    s->measuredBytesPerSec = -1;
    s->activeCodecLabel = "";
    if (s->pendingResize) wake_display_locked(s);
    pthread_mutex_unlock(&s->lock);

    if (s->callbacks.onDesktopResized) {
        s->callbacks.onDesktopResized(w, h, s->userData);
    }
    emit_state(s, MR_CLIENT_STATE_CONNECTED, "Connected");
    return TRUE;
}

static void on_post_disconnect(freerdp *instance) {
    if (!instance || !instance->context) return;
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)instance->context;
    MRClientSession *s = mctx->session;

    PubSub_UnsubscribeChannelConnected(instance->context->pubSub, on_channel_connected);
    PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, on_channel_disconnected);

    pthread_mutex_lock(&s->lock);
    s->connected = false;
    s->rdpgfx = NULL;
    reset_input_locked(s);
    s->disp = NULL;
    pthread_mutex_unlock(&s->lock);
    gdi_free(instance);
}

static DWORD verify_cert_common(
    freerdp *instance,
    const char *host,
    UINT16 port,
    const char *commonName,
    const char *fingerprint,
    bool isChanged,
    DWORD flags) {
    if (!instance || !instance->context) return 0;
    // Gateway trust is provided by normal TLS CA/hostname validation. Never
    // accept an untrusted gateway using the target's saved TOFU fingerprint.
    if (flags & VERIFY_CERT_FLAG_GATEWAY) {
        client_diag_log("gateway certificate verification rejected changed=%d", isChanged);
        return 0;
    }
    MRFreeRDPContext *mctx = (MRFreeRDPContext *)instance->context;
    MRClientSession *s = mctx->session;

    pthread_mutex_lock(&s->lock);
    bool matchesTrusted = (s->trustedCertFingerprint && fingerprint &&
                           strcasecmp(s->trustedCertFingerprint, fingerprint) == 0);
    pthread_mutex_unlock(&s->lock);
    if (matchesTrusted) {
        return 1;
    }
    if (s->callbacks.onVerifyCertificate) {
        MRCertDecision d = s->callbacks.onVerifyCertificate(
            host ? host : "",
            port,
            commonName ? commonName : "",
            fingerprint ? fingerprint : "",
            isChanged,
            s->userData);
        if (d == MR_CERT_ACCEPT_PERMANENT && fingerprint) {
            pthread_mutex_lock(&s->lock);
            free(s->trustedCertFingerprint);
            s->trustedCertFingerprint = dup_str(fingerprint);
            pthread_mutex_unlock(&s->lock);
            return 1;
        }
        if (d == MR_CERT_ACCEPT_TEMPORARY) {
            return 2;
        }
        return 0;
    }
    return 0;
}

static DWORD on_verify_certificate_ex(
    freerdp *instance,
    const char *host,
    UINT16 port,
    const char *commonName,
    const char *subject,
    const char *issuer,
    const char *fingerprint,
    DWORD flags) {
    (void)subject;
    (void)issuer;
    return verify_cert_common(instance, host, port, commonName, fingerprint, false, flags);
}

static DWORD on_verify_changed_certificate_ex(
    freerdp *instance,
    const char *host,
    UINT16 port,
    const char *commonName,
    const char *subject,
    const char *issuer,
    const char *newFingerprint,
    const char *oldSubject,
    const char *oldIssuer,
    const char *oldFingerprint,
    DWORD flags) {
    (void)subject;
    (void)issuer;
    (void)oldSubject;
    (void)oldIssuer;
    (void)oldFingerprint;
    return verify_cert_common(instance, host, port, commonName, newFingerprint, true, flags);
}

static bool configure_gateway_settings(const MRClientSession *s, rdpSettings *settings) {
    /* The original external file is intentionally never read here. */
    if (s->gatewayHostname && s->gatewayHostname[0]) {
        if (s->gatewayUsageMethod != 1 || s->gatewayPort == 0) return false;
        const bool portal = s->gatewayCredentialsSource == 5;
        const bool hasToken = s->gatewayAccessToken && s->gatewayAccessToken[0];
        if (portal != hasToken || (portal && s->gatewayUseSameCredentials)) return false;
        if (!portal && (!s->gatewayUseSameCredentials ||
            (s->gatewayCredentialsSource != -1 && s->gatewayCredentialsSource != 0 &&
             s->gatewayCredentialsSource != 4))) return false;
        if (!freerdp_settings_set_string(settings, FreeRDP_GatewayHostname, s->gatewayHostname) ||
            !freerdp_settings_set_uint32(settings, FreeRDP_GatewayPort, s->gatewayPort) ||
            !freerdp_set_gateway_usage_method(settings, s->gatewayUsageMethod) ||
            !freerdp_settings_get_bool(settings, FreeRDP_GatewayEnabled) ||
            !freerdp_settings_set_bool(settings, FreeRDP_GatewayUseSameCredentials, s->gatewayUseSameCredentials)) return false;
        if (s->gatewayCredentialsSource >= 0 &&
            !freerdp_settings_set_uint32(settings, FreeRDP_GatewayCredentialsSource,
                                         (UINT32)s->gatewayCredentialsSource)) return false;
        if (portal) {
            // PAA uses the HTTP gateway transport. Do not fall back to RPC
            // or send the desktop password as a gateway credential.
            if (!freerdp_settings_set_string(settings, FreeRDP_GatewayAccessToken, s->gatewayAccessToken) ||
                !freerdp_settings_set_bool(settings, FreeRDP_GatewayHttpTransport, TRUE) ||
                !freerdp_settings_set_bool(settings, FreeRDP_GatewayRpcTransport, FALSE) ||
                !freerdp_settings_set_bool(settings, FreeRDP_GatewayArmTransport, FALSE)) return false;
        }
        client_diag_log("gateway enabled=1 port=%u credential_source=%d portal_authorized=%d",
                        (unsigned)s->gatewayPort, s->gatewayCredentialsSource, hasToken);
    } else if (s->gatewayUsageMethod != 0 || s->gatewayAccessToken) {
        return false;
    }

    return true;
}

bool mr_client_gateway_self_test(void) {
    // No network, filesystem handoff, actual portal credential or user password.
    rdpSettings *settings = freerdp_settings_new(0);
    if (!settings) return false;
    MRClientSession session = {0};
    session.gatewayCredentialsSource = -1;
    bool ok = configure_gateway_settings(&session, settings) &&
              !freerdp_settings_get_bool(settings, FreeRDP_GatewayEnabled);
    freerdp_settings_free(settings);

    settings = freerdp_settings_new(0);
    if (!settings) return false;
    session.gatewayHostname = "gateway.example.com";
    session.gatewayPort = 443;
    session.gatewayUsageMethod = 1;
    session.gatewayCredentialsSource = 5;
    ok = ok && !configure_gateway_settings(&session, settings); // missing authorization
    session.gatewayAccessToken = "synthetic-fixture";
    ok = ok && configure_gateway_settings(&session, settings) &&
        freerdp_settings_get_bool(settings, FreeRDP_GatewayEnabled) &&
        !freerdp_settings_get_bool(settings, FreeRDP_GatewayBypassLocal) &&
        freerdp_settings_get_bool(settings, FreeRDP_GatewayHttpTransport) &&
        !freerdp_settings_get_bool(settings, FreeRDP_GatewayRpcTransport) &&
        !freerdp_settings_get_bool(settings, FreeRDP_GatewayUseSameCredentials) &&
        freerdp_settings_get_uint32(settings, FreeRDP_GatewayCredentialsSource) == 5 &&
        freerdp_settings_get_uint32(settings, FreeRDP_GatewayPort) == 443;
    session.gatewayUsageMethod = 3;
    ok = ok && !configure_gateway_settings(&session, settings);
    session.gatewayUsageMethod = 1;
    session.gatewayUseSameCredentials = true;
    ok = ok && !configure_gateway_settings(&session, settings);
    freerdp_settings_free(settings);
    if (ok) puts("MACREMOTE_CLIENT_GATEWAY_SELF_TEST=PASS");
    return ok;
}

static bool configure_instance_settings(
    MRClientSession *s,
    freerdp *instance,
    MRClientBandwidthMode mode,
    bool disableUdp) {
    rdpSettings *settings = instance->context->settings;
    MRClientProfileSpec spec = mr_client_profile_spec(mode);

    if (!configure_gateway_settings(s, settings)) return false;

    if (s->host) {
        if (!freerdp_settings_set_string(settings, FreeRDP_ServerHostname, s->host)) return false;
    }
    if (s->port > 0) {
        if (!freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, s->port)) return false;
    }
    if (s->username) {
        if (!freerdp_settings_set_string(settings, FreeRDP_Username, s->username)) return false;
    }
    if (s->domain) {
        if (!freerdp_settings_set_string(settings, FreeRDP_Domain, s->domain)) return false;
    }
    if (s->password) {
        if (!freerdp_settings_set_string(settings, FreeRDP_Password, s->password)) return false;
    }

    /* Security & Phase 1 safety boundaries: never allow silent drive redirection or RAIL. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_RemoteApplicationMode, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RedirectDrives, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RedirectHomeDrive, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_NegotiateSecurityLayer, TRUE)) return false;

    /* Display & Phase 0 critical fix: clear SmartSizing before enabling disp dynamic resolution. */
    uint32_t w = 1280, h = 800;
    uint32_t scale = 100;
    pthread_mutex_lock(&s->lock);
    const uint32_t requestedWidth = s->requestedWidth;
    const uint32_t requestedHeight = s->requestedHeight;
    mr_client_compute_target_size(mode, requestedWidth, requestedHeight, &w, &h);
    scale = mr_client_compute_effective_scale(mode, requestedWidth, requestedHeight,
                                              s->requestedScalePercent);
    s->pendingResize = false;
    pthread_mutex_unlock(&s->lock);

    client_diag_log("target display size=%ux%u scale=%u%% (requested=%ux%u)",
                    w, h, scale, requestedWidth, requestedHeight);

    if (!freerdp_settings_set_bool(settings, FreeRDP_SmartSizing, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, TRUE)) return false;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, w)) return false;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, h)) return false;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32)) return false;
    if (scale >= 100 && scale <= 500) {
        (void)freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, scale);
        (void)freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor,
                                          scale >= 180 ? 180 : (scale >= 140 ? 140 : 100));
    }

    /* Graphics pipeline & dual-mode codec/transport tuning. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_GfxSmallCache, FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_GfxSendQoeAck, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_GfxH264, spec.enableAvc420 ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, spec.enableAvc444 ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, spec.enableAvc444 ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE)) return false;

    if (!freerdp_settings_set_uint32(settings, FreeRDP_ConnectionType, spec.connectionType)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, spec.disableWallpaper ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, spec.disableFullWindowDrag ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, spec.disableMenuAnims ? TRUE : FALSE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, TRUE)) return false;
    if (!freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, TRUE)) return false;

    /* RDPEUDP reliable tunnel + Soft-Sync (automatically falls back to TCP if UDP drops). */
    if (spec.enableUdpMultitransport && !disableUdp) {
        if (!freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, TRUE)) return false;
        if (!freerdp_settings_set_uint32(
                settings,
                FreeRDP_MultitransportFlags,
                TRANSPORT_TYPE_UDP_FECR | SOFTSYNC_TCP_TO_UDP)) {
            return false;
        }
    } else {
        if (!freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, FALSE)) return false;
        if (!freerdp_settings_set_uint32(settings, FreeRDP_MultitransportFlags, 0)) return false;
    }
    (void)freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
    (void)freerdp_settings_set_uint32(settings, FreeRDP_AutoReconnectMaxRetries, 3);

    /* Clipboard + macOS low-latency audio playback. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, !s->disableClipboard)) return false;
    if (s->disableAudioPlayback) {
        if (!freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE) ||
            !freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, FALSE) ||
            !freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE)) return false;
    } else if (!mr_client_audio_configure(settings, mode == MR_CLIENT_BANDWIDTH_LOW)) return false;

    return true;
}

/* Send only the negotiated RDP request. Keep accepting paints in flight
 * and leave GDI enabled for peers that ignore suppression. */
static void sync_display_output(rdpContext *context, MRDisplayOutput *output, uint64_t hiddenSinceNs) {
    const bool suppress = hiddenSinceNs != 0;
    if (suppress == output->suppressed) return;
    const uint64_t now = monotonic_ns();
    if (!mr_display_change_due(output, hiddenSinceNs, now)) return;
    const UINT32 width = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    const UINT32 height = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
    if (!width || !height || width > UINT16_MAX || height > UINT16_MAX) return;
    const RECTANGLE_16 desktop = { 0, 0, (UINT16)width, (UINT16)height };
    BOOL sent = context->update->SuppressOutput(context, suppress ? 0 : 1, &desktop);
    mr_display_change_result(output, suppress, sent != FALSE, now);
}

static void *session_worker_main(void *arg) {
    MRClientSession *s = (MRClientSession *)arg;
    pthread_once(&g_wlog_once, configure_freerdp_wlog_once);
    freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0);

    bool firstAttempt = true;
    bool udpDisabled = false;
    int autoReconnectAttempts = 0;
    const int maxAutoReconnects = 3;

retry_requested:
    while (!atomic_load(&s->stopRequested)) {
        pthread_mutex_lock(&s->lock);
        bool userReconnect = atomic_exchange(&s->reconnectRequested, false);
        bool probeUdp = atomic_exchange(&s->resetUdpFallback, false);
        MRClientBandwidthMode mode = (MRClientBandwidthMode)atomic_load(&s->targetMode);
        pthread_mutex_unlock(&s->lock);
        if (probeUdp) {
            udpDisabled = false;
            autoReconnectAttempts = 0;
        }
        if (firstAttempt) {
            emit_state(s, MR_CLIENT_STATE_CONNECTING, "Connecting…");
        } else if (userReconnect && probeUdp) {
            emit_state(s, MR_CLIENT_STATE_RECONNECTING, "Reconnecting…");
        } else if (userReconnect) {
            emit_state(
                s,
                MR_CLIENT_STATE_RECONNECTING,
                mode == MR_CLIENT_BANDWIDTH_LOW ? "Switching to Low Bandwidth…" : "Switching to High Bandwidth…");
        }
        firstAttempt = false;

        client_diag_log("connect start mode=%s udp=%s attempt=%d",
                        mode == MR_CLIENT_BANDWIDTH_LOW ? "low" : "high",
                        udpDisabled ? "off(tcp-fallback)" : "on",
                        autoReconnectAttempts);

        freerdp *instance = freerdp_new();
        if (!instance) {
            emit_state(s, MR_CLIENT_STATE_FAILED, "Failed to allocate FreeRDP instance");
            break;
        }
        instance->ContextSize = sizeof(MRFreeRDPContext);
        instance->LoadChannels = on_load_channels;
        instance->PreConnect = on_pre_connect;
        instance->PostConnect = on_post_connect;
        instance->PostDisconnect = on_post_disconnect;
        instance->VerifyCertificateEx = on_verify_certificate_ex;
        instance->VerifyChangedCertificateEx = on_verify_changed_certificate_ex;

        if (!freerdp_context_new(instance)) {
            freerdp_free(instance);
            emit_state(s, MR_CLIENT_STATE_FAILED, "Failed to create FreeRDP context");
            break;
        }
        MRFreeRDPContext *mctx = (MRFreeRDPContext *)instance->context;
        mctx->session = s;

        if (!configure_instance_settings(s, instance, mode, udpDisabled)) {
            freerdp_context_free(instance);
            freerdp_free(instance);
            emit_state(s, MR_CLIENT_STATE_FAILED, "Invalid connection configuration");
            break;
        }

        pthread_mutex_lock(&s->lock);
        if (atomic_load(&s->stopRequested) || atomic_load(&s->reconnectRequested)) {
            pthread_mutex_unlock(&s->lock);
            freerdp_context_free(instance);
            freerdp_free(instance);
            continue;
        }
        s->instance = instance;
        pthread_mutex_unlock(&s->lock);

        BOOL ok = freerdp_connect(instance);
        if (!ok) {
            UINT32 err = freerdp_get_last_error(instance->context);
            UINT32 errInfo = freerdp_error_info(instance);
            const char *errName = freerdp_get_last_error_name(err);
            const char *errStr = freerdp_get_last_error_string(err);
            client_diag_log("connect failed err=0x%08x(%s) errInfo=0x%08x",
                            err, errName ? errName : "unknown", errInfo);

            pthread_mutex_lock(&s->lock);
            s->instance = NULL;
            s->connected = false;
            reset_input_locked(s);
            pthread_mutex_unlock(&s->lock);
            freerdp_context_free(instance);
            freerdp_free(instance);

            if (atomic_load(&s->stopRequested)) {
                emit_state(s, MR_CLIENT_STATE_DISCONNECTED, "Disconnected");
                break;
            }
            if (atomic_load(&s->reconnectRequested)) {
                continue;
            }
            if (autoReconnectAttempts > 0 && autoReconnectAttempts < maxAutoReconnects &&
                mr_client_is_recoverable_disconnect(err, errInfo)) {
                autoReconnectAttempts++;
                wait_for_retry(s, 1000u * (uint32_t)autoReconnectAttempts,
                               udpDisabled, autoReconnectAttempts, maxAutoReconnects);
                continue;
            }
            emit_state(s, MR_CLIENT_STATE_FAILED,
                s->gatewayCredentialsSource == 5
                    ? "Portal connection failed. Reopen the connection from the portal."
                    : (errStr ? errStr : "Connection failed"));
            break;
        }

        uint64_t connectedAtNs = monotonic_ns();
        MRDisplayOutput output = {0};
        const bool canSuppress = instance->context->update->SuppressOutput &&
            freerdp_settings_get_bool(instance->context->settings, FreeRDP_SuppressOutput);
        bool sawUdpReady = false;
        uint64_t nextTunnelSampleNs = 0;
        client_diag_log("session connected mode=%s udp_enabled=%d",
                        mode == MR_CLIENT_BANDWIDTH_LOW ? "low" : "high",
                        udpDisabled ? 0 : 1);

        const char *exitReason = "unknown";
        while (true) {
            if (atomic_load(&s->stopRequested)) {
                exitReason = "stop";
                break;
            }
            if (atomic_load(&s->reconnectRequested)) {
                exitReason = "reconnect";
                break;
            }
            if (freerdp_shall_disconnect_context(instance->context)) {
                exitReason = "shall_disconnect";
                break;
            }
            /* Preserve the initial fallback probe. Once ready, refresh the
             * HUD on the worker so AppKit never takes the tunnel lock. */
            if (!udpDisabled && (!sawUdpReady || monotonic_ns() >= nextTunnelSampleNs)) {
                const bool ready = freerdp_multitransport_get_tunnel_state(
                    instance->context, TUNNELTYPE_UDPFECR) == FREERDP_MULTITRANSPORT_TUNNEL_READY;
                if (ready && !sawUdpReady) {
                    sawUdpReady = true;
                    client_diag_log("rdpeudp tunnel ready");
                }
                if (sawUdpReady) {
                    atomic_store(&s->udpReady, ready);
                    nextTunnelSampleNs = monotonic_ns() + 250000000ULL;
                }
            }
            HANDLE handles[MAXIMUM_WAIT_OBJECTS];
            DWORD count = freerdp_get_event_handles(instance->context, handles, MAXIMUM_WAIT_OBJECTS);
            if (count == 0 || count > MAXIMUM_WAIT_OBJECTS) {
                exitReason = "invalid_handle_count";
                break;
            }
            const bool canWake = count < MAXIMUM_WAIT_OBJECTS;
            if (canWake) handles[count++] = s->workerWake;
            DWORD waitRc = WaitForMultipleObjects(count, handles, FALSE, canWake ? 100 : 8);
            if (waitRc == WAIT_FAILED) {
                exitReason = "wait_failed";
                break;
            }
            if (atomic_load(&s->stopRequested) || atomic_load(&s->reconnectRequested))
                continue;
            uint64_t hiddenSinceNs = 0;
            const bool resize = drain_input(s, &hiddenSinceNs);
            if (!atomic_load(&s->stopRequested) && !atomic_load(&s->reconnectRequested)) {
                if (resize) flush_resize(s);
                if (canSuppress) sync_display_output(instance->context, &output, hiddenSinceNs);
            }
            if (!freerdp_check_event_handles(instance->context)) {
                exitReason = "check_event_failed";
                break;
            }
        }

        if (atomic_load(&s->stopRequested) || atomic_load(&s->reconnectRequested))
            release_on_worker(s);
        uint64_t uptimeSec = (monotonic_ns() - connectedAtNs) / 1000000000ULL;
        UINT32 discErr = freerdp_get_last_error(instance->context);
        UINT32 errInfo = freerdp_error_info(instance);
        const char *discName = freerdp_get_last_error_name(discErr);
        const char *discStr = freerdp_get_last_error_string(discErr);

        (void)freerdp_disconnect(instance);

        pthread_mutex_lock(&s->lock);
        s->instance = NULL;
        s->connected = false;
        s->rdpgfx = NULL;
        pthread_mutex_unlock(&s->lock);

        freerdp_context_free(instance);
        freerdp_free(instance);

        client_diag_log("session ended reason=%s uptime=%llus err=0x%08x(%s) errInfo=0x%08x udpReady=%d",
                        exitReason,
                        (unsigned long long)uptimeSec,
                        discErr,
                        discName ? discName : "unknown",
                        errInfo,
                        sawUdpReady ? 1 : 0);

        if (atomic_load(&s->reconnectRequested) && !atomic_load(&s->stopRequested)) {
            autoReconnectAttempts = 0;
            continue;
        }
        if (atomic_load(&s->stopRequested)) {
            emit_state(s, MR_CLIENT_STATE_DISCONNECTED, "Disconnected");
            break;
        }

        bool abnormalZeroErr = (discErr == FREERDP_ERROR_NONE && errInfo == 0 &&
                                strcmp(exitReason, "check_event_failed") == 0);
        if (discErr == FREERDP_ERROR_NONE && errInfo == 0 && !abnormalZeroErr) {
            emit_state(s, MR_CLIENT_STATE_DISCONNECTED, "Disconnected");
            break;
        }

        /* Auto-reconnect on transient transport drops (especially RDPEUDP tunnel resets). */
        if (uptimeSec >= 30) {
            autoReconnectAttempts = 0;
        }
        if ((mr_client_is_recoverable_disconnect(discErr, errInfo) || abnormalZeroErr) &&
            autoReconnectAttempts < maxAutoReconnects) {
            autoReconnectAttempts++;
            if (sawUdpReady && discErr == FREERDP_ERROR_CONNECT_TRANSPORT_FAILED &&
                (uptimeSec < 120 || autoReconnectAttempts >= 2)) {
                udpDisabled = true;
                client_diag_log("udp tunnel dropped after %llus; falling back to TCP on reconnect",
                                (unsigned long long)uptimeSec);
            }
            wait_for_retry(s, autoReconnectAttempts == 1 ? 400u : 1200u,
                           udpDisabled, autoReconnectAttempts, maxAutoReconnects);
            continue;
        }

        emit_state(s, MR_CLIENT_STATE_FAILED,
            s->gatewayCredentialsSource == 5
                ? "Portal connection failed. Reopen the connection from the portal."
                : (discStr ? discStr : "Session disconnected"));
        break;
    }

    /* A retry can arrive between the last failure callback and worker exit.
     * Serialize that handoff with request_reconnect so it cannot be lost. */
    pthread_mutex_lock(&s->lock);
    if (!atomic_load(&s->stopRequested) && atomic_load(&s->reconnectRequested)) {
        pthread_mutex_unlock(&s->lock);
        goto retry_requested;
    }
    atomic_store(&s->workerExited, true);
    pthread_mutex_unlock(&s->lock);
    return NULL;
}

MRClientSession *mr_client_session_create(
    const MRClientConfig *config,
    const MRClientCallbacks *callbacks,
    void *userData) {
    if (!config) return NULL;
    MRClientSession *s = (MRClientSession *)calloc(1, sizeof(*s));
    if (!s) return NULL;

    if (pthread_mutex_init(&s->lock, NULL) != 0) {
        free(s);
        return NULL;
    }
    if (pthread_cond_init(&s->retryWake, NULL) != 0) {
        pthread_mutex_destroy(&s->lock);
        free(s);
        return NULL;
    }
    s->workerWake = CreateEvent(NULL, TRUE, FALSE, NULL);
    s->gfx = mr_client_gfx_create();
    if (!config->disableClipboard) s->clipboard = mr_client_clipboard_create();
    if (!s->workerWake || !s->gfx || (!config->disableClipboard && !s->clipboard)) {
        if (s->workerWake) (void)CloseHandle(s->workerWake);
        mr_client_gfx_destroy(s->gfx);
        mr_client_clipboard_destroy(s->clipboard);
        pthread_cond_destroy(&s->retryWake);
        pthread_mutex_destroy(&s->lock);
        free(s);
        return NULL;
    }

    s->host = dup_str(config->host);
    s->port = config->port > 0 ? config->port : 3389;
    s->username = dup_str(config->username);
    s->domain = dup_str(config->domain);
    s->password = dup_str(config->password);
    s->gatewayHostname = dup_str(config->gatewayHostname);
    s->gatewayPort = config->gatewayPort;
    s->gatewayUsageMethod = config->gatewayUsageMethod;
    s->gatewayCredentialsSource = config->gatewayCredentialsSource;
    s->gatewayUseSameCredentials = config->gatewayUseSameCredentials;
    s->gatewayAccessToken = dup_str(config->gatewayAccessToken);
    s->disableClipboard = config->disableClipboard;
    s->disableAudioPlayback = config->disableAudioPlayback;
    s->trustedCertFingerprint = dup_str(config->trustedCertFingerprint);
    s->requestedWidth = config->initialWidth > 0 ? config->initialWidth : 1280;
    s->requestedHeight = config->initialHeight > 0 ? config->initialHeight : 800;
    s->requestedScalePercent = config->scalePercent >= 100 ? config->scalePercent : 100;
    atomic_init(&s->targetMode, (int)config->bandwidthMode);
    atomic_init(&s->stopRequested, false);
    atomic_init(&s->reconnectRequested, false);
    atomic_init(&s->workerExited, false);
    atomic_init(&s->resetUdpFallback, false);
    atomic_init(&s->udpReady, false);
    mr_traffic_init(&s->traffic);
    s->measuredBytesPerSec = -1;
    if (callbacks) {
        s->callbacks = *callbacks;
    }
    s->userData = userData;
    mr_client_input_state_reset(&s->keyState);
    return s;
}

bool mr_client_session_start(MRClientSession *session) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
    if (session->threadStarted) {
        pthread_mutex_unlock(&session->lock);
        return false;
    }
    atomic_store(&session->stopRequested, false);
    atomic_store(&session->workerExited, false);
    int rc = pthread_create(&session->thread, NULL, session_worker_main, session);
    if (rc == 0) {
        session->threadStarted = true;
    }
    pthread_mutex_unlock(&session->lock);
    return rc == 0;
}

static bool request_reconnect(MRClientSession *session, bool probeUdp) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
    if (probeUdp) atomic_store(&session->resetUdpFallback, true);
    if (session->threadStarted && !atomic_load(&session->workerExited)) {
        atomic_store(&session->reconnectRequested, true);
        pthread_cond_signal(&session->retryWake);
        if (session->instance && session->instance->context) {
            freerdp_abort_connect_context(session->instance->context);
        }
        pthread_mutex_unlock(&session->lock);
        return true;
    }
    bool needJoin = session->threadStarted;
    pthread_t oldThread = session->thread;
    session->threadStarted = false;
    pthread_mutex_unlock(&session->lock);

    if (needJoin) {
        pthread_join(oldThread, NULL);
    }
    return mr_client_session_start(session);
}

bool mr_client_session_reconnect(MRClientSession *session) {
    return request_reconnect(session, true);
}

void mr_client_session_disconnect(MRClientSession *session) {
    if (!session) return;
    atomic_store(&session->stopRequested, true);
    atomic_store(&session->reconnectRequested, false);

    pthread_mutex_lock(&session->lock);
    pthread_cond_signal(&session->retryWake);
    if (session->instance && session->instance->context) {
        freerdp_abort_connect_context(session->instance->context);
    }
    bool join = session->threadStarted;
    session->threadStarted = false;
    pthread_mutex_unlock(&session->lock);

    if (join) {
        pthread_join(session->thread, NULL);
    }
}

void mr_client_session_destroy(MRClientSession *session) {
    if (!session) return;
    mr_client_session_disconnect(session);

    if (session->password) {
        memset(session->password, 0, strlen(session->password));
        free(session->password);
    }
    free(session->host);
    free(session->username);
    free(session->domain);
    free(session->gatewayHostname);
    if (session->gatewayAccessToken) {
        size_t len = strlen(session->gatewayAccessToken);
        (void)memset_s(session->gatewayAccessToken, len, 0, len);
        free(session->gatewayAccessToken);
    }
    free(session->trustedCertFingerprint);

    (void)CloseHandle(session->workerWake);
    mr_client_gfx_destroy(session->gfx);
    mr_client_clipboard_destroy(session->clipboard);
    pthread_cond_destroy(&session->retryWake);
    pthread_mutex_destroy(&session->lock);
    free(session);
}

bool mr_client_session_switch_mode(MRClientSession *session, MRClientBandwidthMode nextMode) {
    if (!session) return false;
    int prev = atomic_exchange(&session->targetMode, (int)nextMode);
    if (prev == (int)nextMode) {
        return true;
    }
    return request_reconnect(session, false);
}

bool mr_client_session_request_resize(
    MRClientSession *session,
    uint32_t pixelWidth,
    uint32_t pixelHeight,
    uint32_t scalePercent) {
    if (!session) return false;

    uint32_t clampedScale = scalePercent < 100 ? 100 : (scalePercent > 500 ? 500 : scalePercent);

    pthread_mutex_lock(&session->lock);
    session->requestedWidth = pixelWidth;
    session->requestedHeight = pixelHeight;
    session->requestedScalePercent = clampedScale;
    session->pendingResize = true;
    wake_display_locked(session);
    pthread_mutex_unlock(&session->lock);
    return true;
}

MRClientGfxResult mr_client_session_try_consume_frame(
    MRClientSession *session,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *consumerUserData) {
    if (!session) return MR_GFX_IDLE;
    return mr_client_gfx_try_consume(session->gfx, lastRenderedGeneration, consumer, consumerUserData);
}

static bool send_scancode_on_worker(void *ctx, uint8_t scancode, bool extended, bool isDown) {
    MRClientSession *s = (MRClientSession *)ctx;
    if (!s || !s->connected || !s->instance || !s->instance->context || !s->instance->context->input) {
        return false;
    }
    UINT16 flags = isDown ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE;
    if (extended) {
        flags |= KBD_FLAGS_EXTENDED;
    }
    return freerdp_input_send_keyboard_event(s->instance->context->input, flags, scancode) ? true : false;
}

static bool move_on_worker(MRClientSession *session, uint16_t x, uint16_t y) {
    if (!session) return false;
    bool ok = false;
    if (session->connected && session->instance && session->instance->context &&
        session->instance->context->input) {
        ok = freerdp_input_send_mouse_event(
            session->instance->context->input, PTR_FLAGS_MOVE, x, y) ? true : false;
        if (ok) {
            session->pointerX = x;
            session->pointerY = y;
        }
    }
    return ok;
}

static bool button_on_worker(
    MRClientSession *session,
    uint8_t button,
    bool isDown,
    uint16_t x,
    uint16_t y) {
    if (button > 4) return false;
    const uint8_t bit = (uint8_t)(1u << button);
    /* A physical up can arrive after focus loss already ended this drag. */
    if (!isDown && !(session->heldButtons & bit)) return true;
    bool ok = false;
    if (session->connected && session->instance && session->instance->context &&
        session->instance->context->input) {
        rdpInput *input = session->instance->context->input;
        if (button <= 2) {
            UINT16 flags = isDown ? PTR_FLAGS_DOWN : 0;
            if (button == 0) flags |= PTR_FLAGS_BUTTON1;
            else if (button == 1) flags |= PTR_FLAGS_BUTTON2;
            else flags |= PTR_FLAGS_BUTTON3;
            ok = freerdp_input_send_mouse_event(input, flags, x, y) ? true : false;
        } else {
            UINT16 flags = isDown ? PTR_XFLAGS_DOWN : 0;
            flags |= (button == 3) ? PTR_XFLAGS_BUTTON1 : PTR_XFLAGS_BUTTON2;
            ok = freerdp_input_send_extended_mouse_event(input, flags, x, y) ? true : false;
        }
        if (ok) {
            if (isDown) session->heldButtons |= bit;
            else session->heldButtons &= (uint8_t)~bit;
            session->pointerX = x;
            session->pointerY = y;
        }
    }
    return ok;
}

static void release_on_worker(MRClientSession *session) {
    if (!session) return;
    /* End drags at the last transmitted point while modifiers still apply. */
    for (uint8_t button = 0; button < 5 && session->heldButtons; button++) {
        (void)button_on_worker(session, button, false, session->pointerX, session->pointerY);
    }
    (void)mr_client_input_release_all(&session->keyState, send_scancode_on_worker, session);
}

static bool wheel_on_worker(
    MRClientSession *session,
    int32_t deltaY,
    int32_t deltaX,
    uint16_t x,
    uint16_t y) {
    if (!session) return false;
    bool ok = true;
    if (session->connected && session->instance && session->instance->context &&
        session->instance->context->input) {
        rdpInput *input = session->instance->context->input;
        const int32_t deltas[] = { deltaY, deltaX };
        const UINT16 axes[] = { PTR_FLAGS_WHEEL, PTR_FLAGS_HWHEEL };
        for (size_t axis = 0; axis < 2 && ok; axis++) {
            uint16_t rotations[MR_WHEEL_MAX_PACKETS];
            size_t count = mr_client_wheel_rotations(deltas[axis], rotations);
            for (size_t i = 0; i < count; i++) {
                if (!freerdp_input_send_mouse_event(input, axes[axis] | rotations[i], x, y)) {
                    ok = false;
                    break;
                }
            }
        }
    } else {
        ok = false;
    }
    return ok;
}

void mr_client_session_set_visible(MRClientSession *s, bool visible) {
    if (!s) return;
    pthread_mutex_lock(&s->lock);
    const bool wasVisible = s->hiddenSinceNs == 0;
    if (wasVisible != visible) {
        s->hiddenSinceNs = visible ? 0 : monotonic_ns();
        wake_display_locked(s);
    }
    pthread_mutex_unlock(&s->lock);
}

static bool drain_input(MRClientSession *s, uint64_t *hiddenSinceNs) {
    bool resize = false;
    /* A queued tail keeps workerWake signaled for the next batch. */
    for (unsigned i = 0; i < 32; ++i) {
        MRInputEvent event;
        pthread_mutex_lock(&s->lock);
        *hiddenSinceNs = s->hiddenSinceNs;
        const bool changed = s->displayChanged;
        if (changed && s->pendingResize) resize = true;
        s->displayChanged = false;
        const bool popped = s->connected && !atomic_load(&s->stopRequested) &&
            !atomic_load(&s->reconnectRequested) && mr_input_pop(&s->inputQueue, &event);
        const bool more = s->inputQueue.count != 0;
        if ((changed || popped) && !more) (void)ResetEvent(s->workerWake);
        pthread_mutex_unlock(&s->lock);
        if (!popped) break;

        switch (event.kind) {
            case MR_INPUT_HOVER:
            case MR_INPUT_MOVE:
                if (event.recenter && !move_on_worker(s, event.centerX, event.centerY)) break;
                (void)move_on_worker(s, event.x, event.y);
                break;
            case MR_INPUT_BUTTON:
                (void)button_on_worker(s, (uint8_t)event.code, event.down, event.x, event.y);
                break;
            case MR_INPUT_WHEEL:
                (void)wheel_on_worker(s, event.deltaY, event.deltaX, event.x, event.y);
                break;
            case MR_INPUT_KEY:
                (void)mr_client_input_handle_key(&s->keyState, event.code, event.down,
                                                  send_scancode_on_worker, s);
                break;
            case MR_INPUT_RELEASE_KEYS:
                (void)mr_client_input_release_all(&s->keyState, send_scancode_on_worker, s);
                break;
            case MR_INPUT_RELEASE_ALL:
                release_on_worker(s);
                break;
        }
        /* A producer that arrives after the last pop signals a fresh turn. */
        if (!more) break;
    }
    return resize;
}

static bool enqueue_input(MRClientSession *s, MRInputEvent event) {
    if (!s) return false;
    pthread_mutex_lock(&s->lock);
    bool ok = s->connected && !atomic_load(&s->stopRequested) &&
              !atomic_load(&s->reconnectRequested);
    /* Set and reset under the same mutex to avoid losing the last wakeup. */
    if (ok && !s->inputQueue.count) ok = SetEvent(s->workerWake) != FALSE;
    if (ok) ok = mr_input_push(&s->inputQueue, event);
    pthread_mutex_unlock(&s->lock);
    return ok;
}

bool mr_client_session_send_key(MRClientSession *s, uint16_t code, bool down) {
    if (!mr_client_input_map_keycode(code).valid) return false;
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_KEY, .code = code, .down = down });
}

void mr_client_session_release_all_keys(MRClientSession *s) {
    (void)enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_RELEASE_KEYS });
}

void mr_client_session_release_input(MRClientSession *s) {
    (void)enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_RELEASE_ALL });
}

bool mr_client_session_send_hover(MRClientSession *s, uint16_t x, uint16_t y) {
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_HOVER, .x = x, .y = y });
}

bool mr_client_session_send_mouse_move(MRClientSession *s, uint16_t x, uint16_t y) {
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_MOVE, .x = x, .y = y });
}

bool mr_client_session_send_recentered_move(MRClientSession *s, uint16_t centerX,
                                            uint16_t centerY, uint16_t x, uint16_t y) {
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_MOVE, .x = x, .y = y,
                                           .recenter = true, .centerX = centerX, .centerY = centerY });
}

bool mr_client_session_send_mouse_button(
    MRClientSession *s, uint8_t button, bool down, uint16_t x, uint16_t y) {
    if (button > 4) return false;
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_BUTTON, .code = button,
                                           .down = down, .x = x, .y = y });
}

bool mr_client_session_send_wheel(
    MRClientSession *s, int32_t dy, int32_t dx, uint16_t x, uint16_t y) {
    return enqueue_input(s, (MRInputEvent){ .kind = MR_INPUT_WHEEL, .deltaY = dy, .deltaX = dx,
                                           .x = x, .y = y });
}

void mr_client_session_poll_clipboard(MRClientSession *session) {
    if (!session || !session->clipboard) return;
    mr_client_clipboard_sync_local(session->clipboard);
}

bool mr_client_session_try_get_telemetry(MRClientSession *session, MRClientTelemetry *out) {
    MRClientGfxSnapshot snapshot;
    if (!session || !out || !mr_client_gfx_try_snapshot(session->gfx, &snapshot)) return false;
    if (pthread_mutex_trylock(&session->lock) != 0) return false;
    memset(out, 0, sizeof(*out));
    out->bytesPerSec = -1;
    uint64_t sampledAt = monotonic_ns();
    out->width = snapshot.width;
    out->height = snapshot.height;
    out->mode = (MRClientBandwidthMode)atomic_load(&session->targetMode);

    if (session->connected) {
        update_gfx_stats_locked(session, sampledAt, snapshot.framesCommitted);
        out->fps = session->measuredFps;
        out->bytesPerSec = session->measuredBytesPerSec;
        snprintf(out->codecLabel, sizeof(out->codecLabel), "%s", session->activeCodecLabel);
        out->transportUdpReady = atomic_load(&session->udpReady);
    }
    pthread_mutex_unlock(&session->lock);
    return true;
}
