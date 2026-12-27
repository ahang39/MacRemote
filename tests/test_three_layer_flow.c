#include "../src/stream/stream_profile.h"
#include "../src/client/rdp_client_gfx.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            exit(1);                                                              \
        }                                                                         \
    } while (0)

static void test_ultra_120fps_and_three_layer_flow(void) {
    MRBandwidthMode mode = MR_BANDWIDTH_HIGH;
    CHECK(mr_bandwidth_parse("ultra", &mode) && mode == MR_BANDWIDTH_ULTRA);

    const MRStreamProfile *ultra = mr_stream_profile_get(MR_BANDWIDTH_ULTRA);
    CHECK(strcmp(ultra->name, "ultra") == 0);
    CHECK(ultra->maxFps == 120u);
    CHECK(ultra->h264Bitrate >= 150000000u && ultra->h264Bitrate <= 200000000u);
    CHECK(ultra->maxInFlight == 12u);
    CHECK(ultra->audioPreferLossless == true);

    /* Capture layer: skip unencoded frame when encoder busy or in-flight cap reached. */
    CHECK(mr_flow_control_should_skip_capture(true, 0, 12) == true);
    CHECK(mr_flow_control_should_skip_capture(false, 12, 12) == true);
    CHECK(mr_flow_control_should_skip_capture(false, 5, 12) == false);

    /* Protocol layer: never drops frames; reduces bitrate & FPS on RTT inflation, recovers smoothly. */
    MRThreeLayerFlowControl fc;
    mr_flow_control_init(&fc, MR_BANDWIDTH_ULTRA);
    CHECK(fc.currentFps == 120u && fc.currentBitrate == 180000000u);

    /* Establish 10 ms baseline RTT. */
    mr_flow_control_adapt(&fc, 10, 0);
    CHECK(fc.baselineRttMs == 10u);
    CHECK(fc.currentBitrate == 180000000u && fc.currentFps == 120u);

    /* Inject severe RTT inflation (60 ms) -> bitrate and FPS back off smoothly. */
    mr_flow_control_adapt(&fc, 60, 0);
    CHECK(fc.currentBitrate < 180000000u);
    CHECK(fc.currentFps < 120u);
    uint32_t throttledBitrate = fc.currentBitrate;
    uint32_t throttledFps = fc.currentFps;

    /* 3 stable windows -> gradual recovery without oscillating above ceiling. */
    mr_flow_control_adapt(&fc, 11, 0);
    mr_flow_control_adapt(&fc, 11, 0);
    mr_flow_control_adapt(&fc, 11, 0);
    CHECK(fc.currentBitrate > throttledBitrate && fc.currentBitrate <= 180000000u);
    CHECK(fc.currentFps > throttledFps && fc.currentFps <= 120u);
}

static void noop_consumer(
    const uint8_t *bgraPixels,
    uint32_t width,
    uint32_t height,
    uint32_t strideBytes,
    uint64_t generation,
    uint64_t commitUptimeNs,
    bool fullRedraw,
    const MRClientDirtyRect *rects,
    size_t rectCount,
    void *userData) {
    CHECK(commitUptimeNs > 0);
    (void)bgraPixels; (void)width; (void)height; (void)strideBytes;
    (void)generation; (void)fullRedraw; (void)rects; (void)rectCount; (void)userData;
}

static void test_client_frame_snapshot(void) {
    MRClientGfxBuffer *gfx = mr_client_gfx_create();
    CHECK(gfx != NULL);
    MRClientGfxSnapshot snapshot;
    CHECK(mr_client_gfx_try_snapshot(gfx, &snapshot));
    CHECK(snapshot.framesCommitted == 0);

    uint8_t src[8 * 8 * 4];
    memset(src, 0x55, sizeof(src));
    MRClientDirtyRect r = { 0, 0, 8, 8 };
    CHECK(mr_client_gfx_commit_dirty(gfx, src, 8, 8, 32, &r, 1));
    CHECK(mr_client_gfx_try_consume(gfx, 0, noop_consumer, NULL) == MR_GFX_CONSUMED);
    CHECK(mr_client_gfx_try_snapshot(gfx, &snapshot));
    CHECK(snapshot.width == 8 && snapshot.height == 8 && snapshot.framesCommitted == 1);

    mr_client_gfx_destroy(gfx);
}

int main(void) {
    test_ultra_120fps_and_three_layer_flow();
    test_client_frame_snapshot();
    printf("test_three_layer_flow: PASS\n");
    return 0;
}
