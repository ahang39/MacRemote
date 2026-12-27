#include "../src/stream/stream_profile.h"
#include "shadow_stream_control.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static void test_profiles_and_budget(void)
{
    MRBandwidthMode mode = MR_BANDWIDTH_LOW;
    assert(mr_bandwidth_parse("high", &mode) && mode == MR_BANDWIDTH_HIGH);
    assert(mr_bandwidth_parse("low", &mode) && mode == MR_BANDWIDTH_LOW);
    assert(!mr_bandwidth_parse("medium", &mode));
    assert(!mr_bandwidth_parse("", &mode));
    assert(!mr_bandwidth_parse(NULL, &mode));
    assert(!mr_bandwidth_parse("high", NULL));

    const MRStreamProfile *high = mr_stream_profile_get(MR_BANDWIDTH_HIGH);
    const MRStreamProfile *low = mr_stream_profile_get(MR_BANDWIDTH_LOW);
    assert(strcmp(high->name, "high") == 0);
    assert(strcmp(low->name, "low") == 0);

    /* High mode: LAN-optimized 60 fps, 100 Mbps ceiling, uncapped pacer, lossless PCM audio. */
    assert(high->maxFps == 60);
    assert(high->h264Bitrate == 100000000);
    assert(high->maxInFlight == 8);
    assert(high->pacerBytesPerSec == 0);
    assert(high->audioBitrate == 128000);
    assert(high->audioPreferLossless);
    assert(high->refineFrames == 1);

    /* Low mode: avg < 200 KB/s wire budget (with >=15% framing/TLS/TCP margin) and >=1 MB burst. */
    assert(low->maxFps == 30);
    assert(low->h264Bitrate == 3500000);
    assert(low->maxInFlight == 4);
    assert(low->pacerBytesPerSec == 165000);
    assert(low->pacerBurstBytes >= 1000000);
    assert(!low->audioPreferLossless);
    assert(low->wireBudgetBytesPerSec == 200000);
    /* Account for AAC-LC minimum 64 kbps (8,000 B/s) as worst-case compressed audio. */
    const uint64_t worstAudioBps = low->audioBitrate >= 64000u ? (low->audioBitrate / 8u) : 8000u;
    const uint64_t worstPayloadBps = (uint64_t)low->pacerBytesPerSec + worstAudioBps;
    const uint64_t worstWireEstimate = (worstPayloadBps * 115u) / 100u;
    assert(worstWireEstimate < low->wireBudgetBytesPerSec);
}

static void test_token_bucket_pacer(void)
{
    ShadowStreamPacer pacer = { 0 };
    const MRStreamProfile *low = mr_stream_profile_get(MR_BANDWIDTH_LOW);
    uint64_t now = 1000;
    shadow_pacer_configure(&pacer, low->pacerBytesPerSec, low->pacerBurstBytes, now);

    /* Large burst (e.g. 5 x 200 KB window-switch/scroll frames = 1 MB) passes with 0 ms stall. */
    for (int i = 0; i < 5; i++) {
        assert(shadow_pacer_wait_ms(&pacer, now) == 0);
        shadow_pacer_consume(&pacer, 200000, now);
    }
    assert(shadow_pacer_wait_ms(&pacer, now) == 0);

    /* Once the burst bucket is exhausted by an oversize frame, debt is capped to <=500 ms. */
    shadow_pacer_consume(&pacer, 600000, now);
    const uint32_t waitAfterBurst = shadow_pacer_wait_ms(&pacer, now);
    assert(waitAfterBurst > 400 && waitAfterBurst <= 505);

    /* Simulate 30 seconds of sustained heavy load: long-term average converges to pacer rate. */
    now += 10000; /* full refill after idle */
    assert(shadow_pacer_wait_ms(&pacer, now) == 0);
    uint64_t sentBytes = 0;
    const uint64_t start = now;
    const uint64_t end = start + 30000;
    while (now < end) {
        const uint32_t w = shadow_pacer_wait_ms(&pacer, now);
        if (w == 0) {
            shadow_pacer_consume(&pacer, 25000, now);
            sentBytes += 25000;
            now += 16; /* 60 fps incoming pressure */
        } else {
            now += w;
        }
    }
    const double avgBps = (double)sentBytes / 30.0;
    /* Initial burst amortizes over 30s (burstBytes/30s) on top of steady-state 165 KB/s. */
    assert(avgBps <= (double)low->pacerBytesPerSec + (double)low->pacerBurstBytes / 30.0 + 3000.0);
    assert(avgBps >= (double)low->pacerBytesPerSec * 0.90);

    /* Switching back to High disables pacing immediately. */
    shadow_pacer_configure(&pacer, 0, 0, now);
    assert(shadow_pacer_wait_ms(&pacer, now) == 0);
}

static void test_fps_gate_and_rtt(void)
{
    /* High (60 fps) never introduces artificial FPS gating delay. */
    assert(shadow_fps_wait_ms(1000, 60, 1005) == 0);

    /* Low (30 fps -> 33 ms interval): immediate after idle, gated during motion. */
    assert(shadow_fps_wait_ms(0, 30, 1000) == 0);
    assert(shadow_fps_wait_ms(1000, 30, 1033) == 0);
    assert(shadow_fps_wait_ms(1000, 30, 1016) == 17);

    /* RTT ring & p50/p95 calculation. */
    ShadowRttTracker rtt = { 0 };
    uint32_t p50 = 999, p95 = 999;
    assert(!shadow_rtt_summarize(&rtt, &p50, &p95));

    const uint32_t delays[20] = {
        12, 14, 15, 16, 18, 20, 22, 24, 25, 26,
        28, 30, 32, 35, 40, 45, 50, 60, 80, 120
    };
    for (uint32_t i = 0; i < 20; i++) {
        const uint32_t fid = i + 1;
        shadow_rtt_record_send(&rtt, fid, 10000 + i * 100);
        shadow_rtt_record_ack(&rtt, fid, 10000 + i * 100 + delays[i]);
        /* Duplicate ACK for same frame ID must be ignored. */
        shadow_rtt_record_ack(&rtt, fid, 10000 + i * 100 + 999);
    }
    assert(shadow_rtt_summarize(&rtt, &p50, &p95));
    assert(p50 == 26);
    assert(p95 == 80);
    assert(!shadow_rtt_summarize(&rtt, &p50, &p95)); /* window reset */

    /* A single outlier stays visible in the P95 of small samples. */
    for (uint32_t n = 1; n < 20; ++n) {
        for (uint32_t i = 0; i < n; ++i) {
            shadow_rtt_record_send(&rtt, i + 1, 1000);
            shadow_rtt_record_ack(&rtt, i + 1, i == 0 ? 1200 : 1010);
        }
        assert(shadow_rtt_summarize(&rtt, &p50, &p95));
        assert(p95 == 200);
    }
}

int main(void)
{
    test_profiles_and_budget();
    test_token_bucket_pacer();
    test_fps_gate_and_rtt();
    puts("PASS: stream profiles, <=200 KB/s budget, byte pacer, FPS gate and ACK RTT");
    return 0;
}
