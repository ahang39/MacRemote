#include "stream_profile.h"
#include <string.h>

/* Single source of truth for MacRemote's server stream profiles.
 *
 * High (LAN): unrestricted 60 fps, 100 Mbps H.264 ceiling (no DataRateLimits,
 *   no byte pacer, 8 frames in flight), lossless 48 kHz 16-bit stereo PCM audio.
 * Low (WAN): long-term average bounded under 200 KB/s (200,000 B/s) on the wire
 *   with burst headroom (~1.2 MB token bucket, 3.5 Mbps / 30 fps encoder).
 * Ultra (LAN 120 Hz): 120 fps, 180 Mbps H.264 ceiling, 12 frames in flight,
 *   lossless 48 kHz 16-bit stereo PCM audio for ProMotion / gaming LAN sessions.
 */
static const MRStreamProfile kProfiles[] = {
    [MR_BANDWIDTH_HIGH] = {
        .mode = MR_BANDWIDTH_HIGH,
        .name = "high",
        .h264Bitrate = 100000000u,
        .maxFps = 60u,
        .maxInFlight = 8u,
        .pacerBytesPerSec = 0u,
        .pacerBurstBytes = 0u,
        .refineDelayMs = 400u,
        .refineFrames = 1u,
        .audioBitrate = 128000u,
        .audioPreferLossless = true,
        .wireBudgetBytesPerSec = 0u,
    },
    [MR_BANDWIDTH_LOW] = {
        .mode = MR_BANDWIDTH_LOW,
        .name = "low",
        .h264Bitrate = 3500000u,
        .maxFps = 30u,
        .maxInFlight = 4u,
        .pacerBytesPerSec = 165000u,
        .pacerBurstBytes = 1200000u,
        .refineDelayMs = 300u,
        .refineFrames = 1u,
        .audioBitrate = 48000u,
        .audioPreferLossless = false,
        .wireBudgetBytesPerSec = 200000u,
    },
    [MR_BANDWIDTH_ULTRA] = {
        .mode = MR_BANDWIDTH_ULTRA,
        .name = "ultra",
        .h264Bitrate = 180000000u,
        .maxFps = 120u,
        .maxInFlight = 12u,
        .pacerBytesPerSec = 0u,
        .pacerBurstBytes = 0u,
        .refineDelayMs = 250u,
        .refineFrames = 1u,
        .audioBitrate = 128000u,
        .audioPreferLossless = true,
        .wireBudgetBytesPerSec = 0u,
    },
};

const MRStreamProfile *mr_stream_profile_get(MRBandwidthMode mode)
{
    if (mode == MR_BANDWIDTH_LOW)
        return &kProfiles[MR_BANDWIDTH_LOW];
    if (mode == MR_BANDWIDTH_ULTRA)
        return &kProfiles[MR_BANDWIDTH_ULTRA];
    return &kProfiles[MR_BANDWIDTH_HIGH];
}

const char *mr_bandwidth_name(MRBandwidthMode mode)
{
    return mr_stream_profile_get(mode)->name;
}

bool mr_bandwidth_parse(const char *text, MRBandwidthMode *out)
{
    if (!text || !out)
        return false;
    if (strcmp(text, "high") == 0) {
        *out = MR_BANDWIDTH_HIGH;
        return true;
    }
    if (strcmp(text, "low") == 0) {
        *out = MR_BANDWIDTH_LOW;
        return true;
    }
    if (strcmp(text, "ultra") == 0) {
        *out = MR_BANDWIDTH_ULTRA;
        return true;
    }
    return false;
}

void mr_flow_control_init(MRThreeLayerFlowControl *fc, MRBandwidthMode mode)
{
    if (!fc)
        return;
    const MRStreamProfile *p = mr_stream_profile_get(mode);
    memset(fc, 0, sizeof(*fc));
    fc->mode = p->mode;
    fc->baseBitrate = p->h264Bitrate;
    fc->minBitrate = (uint32_t)(((uint64_t)p->h264Bitrate * 4ULL) / 10ULL);
    if (fc->minBitrate < 500000u)
        fc->minBitrate = 500000u;
    fc->currentBitrate = p->h264Bitrate;
    fc->baseFps = p->maxFps;
    fc->minFps = p->maxFps >= 60u ? 30u : 15u;
    fc->currentFps = p->maxFps;
    fc->currentInFlightCap = p->maxInFlight;
    fc->baselineRttMs = 0u;
    fc->stableWindows = 0u;
}

bool mr_flow_control_should_skip_capture(
    bool encoderBusy,
    uint32_t inFlightFrames,
    uint32_t inFlightCap)
{
    if (encoderBusy)
        return true;
    if (inFlightCap > 0u && inFlightFrames >= inFlightCap)
        return true;
    return false;
}

void mr_flow_control_adapt(
    MRThreeLayerFlowControl *fc,
    uint32_t p95RttMs,
    uint32_t encoderBacklogFrames)
{
    if (!fc)
        return;

    if (p95RttMs > 0u) {
        if (fc->baselineRttMs == 0u || p95RttMs < fc->baselineRttMs) {
            fc->baselineRttMs = p95RttMs;
        }
    }

    const uint32_t baseRtt = fc->baselineRttMs > 0u ? fc->baselineRttMs : 10u;
    const bool rttInflated = (uint64_t)p95RttMs > (uint64_t)baseRtt * 18u / 10u + 8u;
    const bool congested = rttInflated || (encoderBacklogFrames >= 2u);

    if (congested) {
        fc->stableWindows = 0u;
        uint32_t nextRate = (uint32_t)(((uint64_t)fc->currentBitrate * 75ULL) / 100ULL);
        if (nextRate < fc->minBitrate)
            nextRate = fc->minBitrate;
        fc->currentBitrate = nextRate;

        if (fc->currentFps > fc->minFps) {
            uint32_t step = fc->baseFps >= 120u ? 30u : 10u;
            fc->currentFps = (fc->currentFps > fc->minFps + step)
                ? (fc->currentFps - step)
                : fc->minFps;
        }
    } else {
        fc->stableWindows++;
        if (fc->stableWindows >= 3u) {
            uint32_t nextRate = (uint32_t)(((uint64_t)fc->currentBitrate * 115ULL) / 100ULL);
            if (nextRate > fc->baseBitrate)
                nextRate = fc->baseBitrate;
            fc->currentBitrate = nextRate;

            if (fc->currentFps < fc->baseFps) {
                uint32_t step = fc->baseFps >= 120u ? 15u : 5u;
                fc->currentFps = (fc->currentFps + step < fc->baseFps)
                    ? (fc->currentFps + step)
                    : fc->baseFps;
            }
        }
    }

    /* Throughput-preserving in-flight window sized by target FPS * base RTT. */
    uint64_t bdpFrames = ((uint64_t)fc->currentFps * baseRtt + 999u) / 1000u;
    if (bdpFrames < 4u)
        bdpFrames = 4u;
    const MRStreamProfile *p = mr_stream_profile_get(fc->mode);
    if (bdpFrames > p->maxInFlight)
        bdpFrames = p->maxInFlight;
    fc->currentInFlightCap = (uint32_t)bdpFrames;
}
