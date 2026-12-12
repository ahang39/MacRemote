#define __STDC_WANT_LIB_EXT1__ 1
#include "rdp_client_session.h"
#include "rdp_client_audio.h"
#include "rdp_client_clipboard.h"
#include "rdp_client_input.h"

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
#include <winpr/ssl.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

typedef struct {
    rdpClientContext common;
    MRClientSession *session;
} MRFreeRDPContext;

struct MRClientSession {
    pthread_mutex_t lock;
    pthread_t thread;
    bool threadStarted;
    atomic_bool stopRequested;
    atomic_bool reconnectRequested;
    atomic_bool workerExited;
    atomic_bool resetUdpFallback;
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

    MRClientCallbacks callbacks;
    void *userData;

    MRClientGfxBuffer *gfx;
    MRClientClipboard *clipboard;
    MRClientKeyState keyState;

    /* Guarded by lock while active on worker thread. */
    freerdp *instance;
    DispClientContext *disp;
    RdpgfxClientContext *rdpgfx;
    bool connected;

    /* Telemetry accumulators (guarded by lock). */
    uint64_t lastSampleNs;
    uint64_t framesInWindow;
    uint64_t lastGfxBytes;
    bool hasLastGfxBytes;
    uint32_t measuredFps;
    int64_t measuredBytesPerSec;
    uint64_t measuredUnackedFrames;
    char activeCodecLabel[32];
};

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

static void sleep_interruptible_ms(MRClientSession *s, uint32_t totalMs) {
    uint32_t waited = 0;
    while (waited < totalMs && !atomic_load(&s->stopRequested)) {
        uint32_t chunk = (totalMs - waited) > 50 ? 50 : (totalMs - waited);
        usleep(chunk * 1000u);
        waited += chunk;
    }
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

static UINT send_monitor_layout_locked(MRClientSession *s, DispClientContext *disp) {
    if (!s || !disp || !disp->SendMonitorLayout) {
        return CHANNEL_RC_NOT_CONNECTED;
    }
    MRClientBandwidthMode mode = (MRClientBandwidthMode)atomic_load(&s->targetMode);
    uint32_t w = 0, h = 0;
    mr_client_compute_target_size(mode, s->requestedWidth, s->requestedHeight, &w, &h);
    uint32_t effectiveScale = mr_client_compute_effective_scale(
        mode, s->requestedWidth, s->requestedHeight, s->requestedScalePercent);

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
    s->pendingResize = false;
    return disp->SendMonitorLayout(disp, 1, &layout);
}

static void emit_state(MRClientSession *s, MRClientState state, const char *msg) {
    if (s && s->callbacks.onStateChanged) {
        s->callbacks.onStateChanged(state, msg ? msg : "", s->userData);
    }
}

static void update_gfx_stats_locked(MRClientSession *s, uint64_t nowNs) {
    if (!s->rdpgfx) return;

    const size_t maxIdx = rdpgfx_stats_max_index();
    uint64_t totalBytes = 0;
    uint64_t avc444v2Count = 0;
    uint64_t avc444Count = 0;
    uint64_t avc420Count = 0;
    uint64_t clearCount = 0;
    uint64_t rfxCount = 0;

    for (size_t i = 0; i < maxIdx; i++) {
        const char *name = rdpgfx_stats_name_for_index(i);
        if (!name) continue;
        size_t len = strlen(name);
        if (len > 6 && strcmp(name + len - 6, "_BYTES") == 0) {
            totalBytes += rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_CODECID_AVC444v2") == 0) {
            avc444v2Count = rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_CODECID_AVC444") == 0) {
            avc444Count = rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_CODECID_AVC420") == 0) {
            avc420Count = rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_CODECID_CLEARCODEC") == 0) {
            clearCount = rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_CODECID_CAPROGRESSIVE") == 0 ||
                   strcmp(name, "RDPGFX_CODECID_CAPROGRESSIVE_V2") == 0) {
            rfxCount += rdpgfx_stats_value_for_index(s->rdpgfx, i);
        } else if (strcmp(name, "RDPGFX_FRAMES_UNACKNOWLEDGED") == 0) {
            s->measuredUnackedFrames = rdpgfx_stats_value_for_index(s->rdpgfx, i);
        }
    }

    if (avc444v2Count > 0) {
        snprintf(s->activeCodecLabel, sizeof(s->activeCodecLabel), "AVC444v2");
    } else if (avc444Count > 0) {
        snprintf(s->activeCodecLabel, sizeof(s->activeCodecLabel), "AVC444");
    } else if (avc420Count > 0) {
        snprintf(s->activeCodecLabel, sizeof(s->activeCodecLabel), "AVC420");
    } else if (clearCount > 0 || rfxCount > 0) {
        snprintf(s->activeCodecLabel, sizeof(s->activeCodecLabel), "Clear/RFX");
    }

    if (s->lastSampleNs == 0) {
        s->lastSampleNs = nowNs;
        s->lastGfxBytes = totalBytes;
        s->hasLastGfxBytes = true;
        return;
    }

    uint64_t elapsedNs = nowNs - s->lastSampleNs;
    if (elapsedNs >= 500000000ULL) { /* 500 ms window */
        double elapsedSec = (double)elapsedNs / 1e9;
        s->measuredFps = (uint32_t)((double)s->framesInWindow / elapsedSec + 0.5);
        if (s->hasLastGfxBytes && totalBytes >= s->lastGfxBytes) {
            s->measuredBytesPerSec =
                (int64_t)((double)(totalBytes - s->lastGfxBytes) / elapsedSec);
        }
        s->lastSampleNs = nowNs;
        s->framesInWindow = 0;
        s->lastGfxBytes = totalBytes;
        s->hasLastGfxBytes = true;
    }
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
    if (hwnd->ninvalid > 0 && hwnd->cinvalid) {
        if ((size_t)hwnd->ninvalid <= MR_CLIENT_GFX_MAX_DIRTY_RECTS) {
            for (INT32 i = 0; i < hwnd->ninvalid; i++) {
                stackRects[count].x = hwnd->cinvalid[i].x;
                stackRects[count].y = hwnd->cinvalid[i].y;
                stackRects[count].width = hwnd->cinvalid[i].w;
                stackRects[count].height = hwnd->cinvalid[i].h;
                count++;
            }
        } else {
            stackRects[0].x = hwnd->invalid->x;
            stackRects[0].y = hwnd->invalid->y;
            stackRects[0].width = hwnd->invalid->w;
            stackRects[0].height = hwnd->invalid->h;
            count = 1;
        }
    } else {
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

    if (committed) {
        pthread_mutex_lock(&s->lock);
        s->framesInWindow++;
        update_gfx_stats_locked(s, monotonic_ns());
        pthread_mutex_unlock(&s->lock);

        if (s->callbacks.onFrameReady) {
            s->callbacks.onFrameReady(s->userData);
        }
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
        if (mctx->common.context.gdi && gfx) {
            gdi_graphics_pipeline_init(mctx->common.context.gdi, gfx);
        }
        pthread_mutex_lock(&s->lock);
        s->rdpgfx = gfx;
        pthread_mutex_unlock(&s->lock);
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        DispClientContext *disp = (DispClientContext *)e->pInterface;
        pthread_mutex_lock(&s->lock);
        s->disp = disp;
        if (s->connected && s->pendingResize && disp) {
            (void)send_monitor_layout_locked(s, disp);
        }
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
        }
        pthread_mutex_unlock(&s->lock);
        if (mctx->common.context.gdi && gfx) {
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

    pthread_mutex_lock(&s->lock);
    s->connected = true;
    s->lastSampleNs = 0;
    s->framesInWindow = 0;
    s->hasLastGfxBytes = false;
    s->measuredFps = 0;
    s->measuredBytesPerSec = -1;
    s->activeCodecLabel[0] = '\0';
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
    s->disp = NULL;
    s->rdpgfx = NULL;
    mr_client_input_state_reset(&s->keyState);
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
    mr_client_compute_target_size(mode, s->requestedWidth, s->requestedHeight, &w, &h);
    scale = mr_client_compute_effective_scale(mode, s->requestedWidth, s->requestedHeight,
                                              s->requestedScalePercent);
    s->pendingResize = false;
    pthread_mutex_unlock(&s->lock);

    client_diag_log("target display size=%ux%u scale=%u%% (requested=%ux%u)",
                    w, h, scale, s->requestedWidth, s->requestedHeight);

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

static void *session_worker_main(void *arg) {
    MRClientSession *s = (MRClientSession *)arg;
    pthread_once(&g_wlog_once, configure_freerdp_wlog_once);
    freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0);

    bool firstAttempt = true;
    bool udpDisabled = false;
    int autoReconnectAttempts = 0;
    const int maxAutoReconnects = 3;
    char statusBuf[96];

    while (!atomic_load(&s->stopRequested)) {
        bool userReconnect = atomic_exchange(&s->reconnectRequested, false);
        if (atomic_exchange(&s->resetUdpFallback, false)) {
            udpDisabled = false;
            autoReconnectAttempts = 0;
        }
        MRClientBandwidthMode mode = (MRClientBandwidthMode)atomic_load(&s->targetMode);
        if (firstAttempt) {
            emit_state(s, MR_CLIENT_STATE_CONNECTING, "Connecting…");
        } else if (userReconnect) {
            emit_state(
                s,
                MR_CLIENT_STATE_RECONNECTING,
                mode == MR_CLIENT_BANDWIDTH_LOW ? "Switching to Low Bandwidth…" : "Switching to High Bandwidth…");
        } else {
            snprintf(statusBuf, sizeof(statusBuf),
                     udpDisabled ? "Reconnecting over TCP (%d/%d)…" : "Reconnecting (%d/%d)…",
                     autoReconnectAttempts, maxAutoReconnects);
            emit_state(s, MR_CLIENT_STATE_RECONNECTING, statusBuf);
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
                sleep_interruptible_ms(s, 1000u * (uint32_t)autoReconnectAttempts);
                continue;
            }
            emit_state(s, MR_CLIENT_STATE_FAILED,
                s->gatewayCredentialsSource == 5
                    ? "Portal connection failed. Reopen the connection from the portal."
                    : (errStr ? errStr : "Connection failed"));
            break;
        }

        uint64_t connectedAtNs = monotonic_ns();
        bool sawUdpReady = false;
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
            if (!sawUdpReady && !udpDisabled &&
                freerdp_multitransport_get_tunnel_state(
                    instance->context, TUNNELTYPE_UDPFECR) == FREERDP_MULTITRANSPORT_TUNNEL_READY) {
                sawUdpReady = true;
                client_diag_log("rdpeudp tunnel ready");
            }
            HANDLE handles[64];
            DWORD count = freerdp_get_event_handles(instance->context, handles, 64);
            if (count == 0) {
                exitReason = "handles_zero";
                break;
            }
            DWORD waitRc = WaitForMultipleObjects(count, handles, FALSE, 100);
            if (waitRc == WAIT_FAILED) {
                exitReason = "wait_failed";
                break;
            }
            if (!freerdp_check_event_handles(instance->context)) {
                exitReason = "check_event_failed";
                break;
            }
        }

        uint64_t uptimeSec = (monotonic_ns() - connectedAtNs) / 1000000000ULL;
        UINT32 discErr = freerdp_get_last_error(instance->context);
        UINT32 errInfo = freerdp_error_info(instance);
        const char *discName = freerdp_get_last_error_name(discErr);
        const char *discStr = freerdp_get_last_error_string(discErr);

        (void)freerdp_disconnect(instance);

        pthread_mutex_lock(&s->lock);
        s->instance = NULL;
        s->connected = false;
        s->disp = NULL;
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
            sleep_interruptible_ms(s, autoReconnectAttempts == 1 ? 400u : 1200u);
            continue;
        }

        emit_state(s, MR_CLIENT_STATE_FAILED,
            s->gatewayCredentialsSource == 5
                ? "Portal connection failed. Reopen the connection from the portal."
                : (discStr ? discStr : "Session disconnected"));
        break;
    }

    atomic_store(&s->workerExited, true);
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
    s->gfx = mr_client_gfx_create();
    s->clipboard = mr_client_clipboard_create();
    if (!s->gfx || !s->clipboard) {
        mr_client_gfx_destroy(s->gfx);
        mr_client_clipboard_destroy(s->clipboard);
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

bool mr_client_session_reconnect(MRClientSession *session) {
    if (!session) return false;
    atomic_store(&session->resetUdpFallback, true);

    pthread_mutex_lock(&session->lock);
    if (session->threadStarted && !atomic_load(&session->workerExited)) {
        atomic_store(&session->reconnectRequested, true);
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

void mr_client_session_disconnect(MRClientSession *session) {
    if (!session) return;
    atomic_store(&session->stopRequested, true);
    atomic_store(&session->reconnectRequested, false);

    pthread_mutex_lock(&session->lock);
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

    mr_client_gfx_destroy(session->gfx);
    mr_client_clipboard_destroy(session->clipboard);
    pthread_mutex_destroy(&session->lock);
    free(session);
}

bool mr_client_session_switch_mode(MRClientSession *session, MRClientBandwidthMode nextMode) {
    if (!session) return false;
    int prev = atomic_exchange(&session->targetMode, (int)nextMode);
    if (prev == (int)nextMode) {
        return true;
    }
    if (atomic_load(&session->workerExited)) {
        return mr_client_session_reconnect(session);
    }
    atomic_store(&session->reconnectRequested, true);
    pthread_mutex_lock(&session->lock);
    if (session->instance && session->instance->context) {
        freerdp_abort_connect_context(session->instance->context);
    }
    pthread_mutex_unlock(&session->lock);
    return true;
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
    DispClientContext *disp = session->connected ? session->disp : NULL;
    if (!disp || !disp->SendMonitorLayout) {
        session->pendingResize = true;
        pthread_mutex_unlock(&session->lock);
        return false;
    }
    UINT rc = send_monitor_layout_locked(session, disp);
    pthread_mutex_unlock(&session->lock);
    return rc == CHANNEL_RC_OK;
}

bool mr_client_session_consume_frame(
    MRClientSession *session,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *consumerUserData) {
    if (!session) return false;
    return mr_client_gfx_consume(session->gfx, lastRenderedGeneration, consumer, consumerUserData);
}

static bool send_scancode_locked(void *ctx, uint8_t scancode, bool extended, bool isDown) {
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

bool mr_client_session_send_key(MRClientSession *session, uint16_t macKeyCode, bool isDown) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
    bool ok = mr_client_input_handle_key(&session->keyState, macKeyCode, isDown,
                                         send_scancode_locked, session);
    pthread_mutex_unlock(&session->lock);
    return ok;
}

void mr_client_session_release_all_keys(MRClientSession *session) {
    if (!session) return;
    pthread_mutex_lock(&session->lock);
    (void)mr_client_input_release_all(&session->keyState, send_scancode_locked, session);
    pthread_mutex_unlock(&session->lock);
}

bool mr_client_session_send_mouse_move(MRClientSession *session, uint16_t x, uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
    bool ok = false;
    if (session->connected && session->instance && session->instance->context &&
        session->instance->context->input) {
        ok = freerdp_input_send_mouse_event(
            session->instance->context->input, PTR_FLAGS_MOVE, x, y) ? true : false;
    }
    pthread_mutex_unlock(&session->lock);
    return ok;
}

bool mr_client_session_send_mouse_button(
    MRClientSession *session,
    uint8_t button,
    bool isDown,
    uint16_t x,
    uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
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
    }
    pthread_mutex_unlock(&session->lock);
    return ok;
}

bool mr_client_session_send_wheel(
    MRClientSession *session,
    int32_t deltaY,
    int32_t deltaX,
    uint16_t x,
    uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->lock);
    bool ok = true;
    if (session->connected && session->instance && session->instance->context &&
        session->instance->context->input) {
        rdpInput *input = session->instance->context->input;
        if (deltaY != 0) {
            int32_t mag = deltaY < 0 ? -deltaY : deltaY;
            if (mag > 0xFF) mag = 0xFF;
            UINT16 flags = PTR_FLAGS_WHEEL | (UINT16)(mag & WheelRotationMask);
            if (deltaY < 0) flags |= PTR_FLAGS_WHEEL_NEGATIVE;
            ok = freerdp_input_send_mouse_event(input, flags, x, y) ? ok : false;
        }
        if (deltaX != 0) {
            int32_t mag = deltaX < 0 ? -deltaX : deltaX;
            if (mag > 0xFF) mag = 0xFF;
            UINT16 flags = PTR_FLAGS_HWHEEL | (UINT16)(mag & WheelRotationMask);
            if (deltaX < 0) flags |= PTR_FLAGS_WHEEL_NEGATIVE;
            ok = freerdp_input_send_mouse_event(input, flags, x, y) ? ok : false;
        }
    } else {
        ok = false;
    }
    pthread_mutex_unlock(&session->lock);
    return ok;
}

void mr_client_session_poll_clipboard(MRClientSession *session) {
    if (!session || !session->clipboard) return;
    mr_client_clipboard_sync_local(session->clipboard);
}

void mr_client_session_get_telemetry(MRClientSession *session, MRClientTelemetry *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->bytesPerSec = -1;
    out->rttMs = -1;
    out->presentP95Ms = -1;
    if (!session) return;

    uint32_t w = 0, h = 0;
    mr_client_gfx_get_state(session->gfx, &w, &h, NULL, NULL);
    out->width = w;
    out->height = h;
    out->presentP95Ms = mr_client_gfx_p95_present_ms(session->gfx);
    out->mode = (MRClientBandwidthMode)atomic_load(&session->targetMode);

    pthread_mutex_lock(&session->lock);
    if (session->connected) {
        update_gfx_stats_locked(session, monotonic_ns());
        out->fps = session->measuredFps;
        out->bytesPerSec = session->measuredBytesPerSec;
        out->unackedFrames = session->measuredUnackedFrames;
        snprintf(out->codecLabel, sizeof(out->codecLabel), "%s", session->activeCodecLabel);
        if (session->instance && session->instance->context) {
            out->transportUdpReady =
                (freerdp_multitransport_get_tunnel_state(
                     session->instance->context, TUNNELTYPE_UDPFECR) ==
                 FREERDP_MULTITRANSPORT_TUNNEL_READY);
        }
    }
    pthread_mutex_unlock(&session->lock);
}
