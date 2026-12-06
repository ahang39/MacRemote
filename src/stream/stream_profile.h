#ifndef MACREMOTE_STREAM_PROFILE_H
#define MACREMOTE_STREAM_PROFILE_H

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    MR_BANDWIDTH_HIGH = 0,
    MR_BANDWIDTH_LOW = 1,
    MR_BANDWIDTH_ULTRA = 2
} MRBandwidthMode;

typedef struct {
    MRBandwidthMode mode;
    const char *name;
    uint32_t h264Bitrate;       /* VideoToolbox average bitrate (bps) */
    uint32_t maxFps;            /* Max video capture/encode FPS */
    uint32_t maxInFlight;       /* Max unacknowledged RDPGFX frames */
    uint32_t pacerBytesPerSec;  /* 0 = disabled; >0 = hard video payload cap (B/s) */
    uint32_t pacerBurstBytes;   /* Token bucket burst capacity (bytes) */
    uint32_t refineDelayMs;     /* Delay after last update before idle refine frame */
    uint32_t refineFrames;      /* Idle refine frames (default 1 with SPS VUI fix) */
    uint32_t audioBitrate;      /* Compressed audio target bitrate (bps: Opus 48k / AAC 64k) */
    bool audioPreferLossless;   /* High/Ultra (LAN): prefer 48 kHz 16-bit stereo PCM; Low: compressed */
    uint32_t wireBudgetBytesPerSec; /* 0 = uncapped; Low mode = 200000 B/s */
} MRStreamProfile;

/* Three-layer separated flow control state (Capture / Protocol / Render):
 * - Capture layer skips stale unencoded frames when encoder is busy.
 * - Protocol layer never drops in-flight protocol frames; scales bitrate/FPS on RTT inflation.
 * - Render layer merges dirty rects on client side and submits only latest composited surface.
 */
typedef struct {
    MRBandwidthMode mode;
    uint32_t baseBitrate;
    uint32_t minBitrate;
    uint32_t currentBitrate;
    uint32_t baseFps;
    uint32_t minFps;
    uint32_t currentFps;
    uint32_t currentInFlightCap;
    uint32_t baselineRttMs;
    uint32_t stableWindows;
} MRThreeLayerFlowControl;

const MRStreamProfile *mr_stream_profile_get(MRBandwidthMode mode);
const char *mr_bandwidth_name(MRBandwidthMode mode);
bool mr_bandwidth_parse(const char *text, MRBandwidthMode *out);

void mr_flow_control_init(MRThreeLayerFlowControl *fc, MRBandwidthMode mode);
bool mr_flow_control_should_skip_capture(bool encoderBusy, uint32_t inFlightFrames, uint32_t inFlightCap);
void mr_flow_control_adapt(
    MRThreeLayerFlowControl *fc,
    uint32_t p95RttMs,
    uint32_t encoderBacklogFrames);

#endif
