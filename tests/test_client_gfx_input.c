#include "rdp_client_gfx.h"
#include "rdp_client_input.h"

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

typedef struct {
    uint64_t lastGen;
    bool sawFullRedraw;
    size_t rectCount;
    MRClientDirtyRect rects[MR_CLIENT_GFX_MAX_DIRTY_RECTS];
    uint8_t samplePixel[4];
} ConsumeCapture;

static void capture_consumer(
    const uint8_t *bgraPixels,
    uint32_t width,
    uint32_t height,
    uint32_t strideBytes,
    uint64_t generation,
    bool fullRedraw,
    const MRClientDirtyRect *rects,
    size_t rectCount,
    void *userData) {
    ConsumeCapture *cap = (ConsumeCapture *)userData;
    CHECK(bgraPixels != NULL);
    CHECK(strideBytes == width * 4u);
    CHECK(height > 0);
    cap->lastGen = generation;
    cap->sawFullRedraw = fullRedraw;
    cap->rectCount = rectCount;
    for (size_t i = 0; i < rectCount && i < MR_CLIENT_GFX_MAX_DIRTY_RECTS; i++) {
        cap->rects[i] = rects[i];
    }
    memcpy(cap->samplePixel, bgraPixels + (size_t)2 * strideBytes + (size_t)3 * 4u, 4);
}

typedef struct {
    uint8_t scancodes[16];
    bool extended[16];
    bool down[16];
    size_t count;
} KeyCapture;

static bool capture_key(void *ctx, uint8_t scancode, bool extended, bool isDown) {
    KeyCapture *kc = (KeyCapture *)ctx;
    if (kc->count < 16) {
        kc->scancodes[kc->count] = scancode;
        kc->extended[kc->count] = extended;
        kc->down[kc->count] = isDown;
        kc->count++;
    }
    return true;
}

static void test_gfx_dirty_and_generation(void) {
    MRClientGfxBuffer *gfx = mr_client_gfx_create();
    CHECK(gfx != NULL);

    CHECK(mr_client_gfx_resize(gfx, 16, 16));
    uint32_t w = 0, h = 0;
    uint64_t gen1 = 0, frames = 0;
    mr_client_gfx_get_state(gfx, &w, &h, &gen1, &frames);
    CHECK(w == 16 && h == 16 && gen1 == 1 && frames == 0);

    uint8_t src[16 * 16 * 4];
    memset(src, 0x11, sizeof(src));
    src[(2 * 16 + 3) * 4 + 0] = 0xAA;
    src[(2 * 16 + 3) * 4 + 1] = 0xBB;
    src[(2 * 16 + 3) * 4 + 2] = 0xCC;
    src[(2 * 16 + 3) * 4 + 3] = 0xFF;

    MRClientDirtyRect r1 = { 2, 1, 4, 4 };
    CHECK(mr_client_gfx_commit_dirty(gfx, src, 16, 16, 16 * 4, &r1, 1));

    /* First consume sees full redraw because generation changed (0 -> 1). */
    ConsumeCapture cap;
    memset(&cap, 0, sizeof(cap));
    CHECK(mr_client_gfx_consume(gfx, 0, capture_consumer, &cap));
    CHECK(cap.lastGen == gen1);
    CHECK(cap.sawFullRedraw == true);
    CHECK(cap.samplePixel[0] == 0xAA && cap.samplePixel[2] == 0xCC);

    /* Nothing dirty -> second consume returns false. */
    CHECK(!mr_client_gfx_consume(gfx, gen1, capture_consumer, &cap));

    /* Partial dirty update with same generation -> partial redraw, overlapping rects merged. */
    MRClientDirtyRect overlapping[2] = {
        { 1, 1, 4, 4 },
        { 3, 2, 5, 3 },
    };
    CHECK(mr_client_gfx_commit_dirty(gfx, src, 16, 16, 16 * 4, overlapping, 2));
    memset(&cap, 0, sizeof(cap));
    CHECK(mr_client_gfx_consume(gfx, gen1, capture_consumer, &cap));
    CHECK(cap.sawFullRedraw == false);
    CHECK(cap.rectCount == 1);
    CHECK(cap.rects[0].x == 1 && cap.rects[0].y == 1 &&
          cap.rects[0].width == 7 && cap.rects[0].height == 4);

    /* Resize bumps generation and triggers full redraw on next commit. */
    CHECK(mr_client_gfx_resize(gfx, 32, 24));
    uint64_t gen2 = 0;
    mr_client_gfx_get_state(gfx, &w, &h, &gen2, &frames);
    CHECK(w == 32 && h == 24 && gen2 == gen1 + 1);

    mr_client_gfx_destroy(gfx);
}

static void test_input_mapping_and_release_all(void) {
    MRClientScancode a = mr_client_input_map_keycode(0x00);
    CHECK(a.valid && a.scancode == 0x1E && !a.extended);

    MRClientScancode leftCmd = mr_client_input_map_keycode(0x37);
    CHECK(leftCmd.valid && leftCmd.scancode == 0x5B && leftCmd.extended);

    MRClientScancode leftArrow = mr_client_input_map_keycode(0x7B);
    CHECK(leftArrow.valid && leftArrow.scancode == 0x4B && leftArrow.extended);

    MRClientScancode invalid = mr_client_input_map_keycode(0xFFFF);
    CHECK(!invalid.valid);

    MRClientKeyState st;
    mr_client_input_state_reset(&st);
    KeyCapture kc;
    memset(&kc, 0, sizeof(kc));

    CHECK(mr_client_input_handle_key(&st, 0x38, true, capture_key, &kc)); /* LShift down */
    CHECK(mr_client_input_handle_key(&st, 0x00, true, capture_key, &kc)); /* A down */
    CHECK(mr_client_input_handle_key(&st, 0x37, true, capture_key, &kc)); /* LWin down */
    CHECK(kc.count == 3);

    /* Simulate focus loss -> all 3 held keys must emit key-up. */
    kc.count = 0;
    size_t released = mr_client_input_release_all(&st, capture_key, &kc);
    CHECK(released == 3 && kc.count == 3);
    for (size_t i = 0; i < kc.count; i++) {
        CHECK(kc.down[i] == false);
    }
    /* Second release emits 0. */
    CHECK(mr_client_input_release_all(&st, capture_key, &kc) == 0);
}

int main(void) {
    test_gfx_dirty_and_generation();
    test_input_mapping_and_release_all();
    printf("test_client_gfx_input: PASS\n");
    return 0;
}
