#include "rdp_client_gfx.h"
#include "rdp_client_input.h"
#include "rdp_client_visibility.h"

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
    MRClientGfxBuffer *probeBusy;
    uint64_t lastGen;
    bool sawFullRedraw;
    size_t rectCount;
    MRClientDirtyRect rects[MR_CLIENT_GFX_MAX_DIRTY_RECTS];
    uint8_t cornerPixel;
    uint8_t samplePixel[4];
} ConsumeCapture;

static void capture_consumer(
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
    ConsumeCapture *cap = (ConsumeCapture *)userData;
    if (cap->probeBusy) {
        /* This callback still owns the staging lock. A second draw must
         * defer without calling its consumer or modifying the active read. */
        ConsumeCapture nested = {0};
        CHECK(mr_client_gfx_try_consume(cap->probeBusy, 0, capture_consumer, &nested) == MR_GFX_BUSY);
        CHECK(nested.lastGen == 0);
        MRClientGfxSnapshot snapshot = { .width = 42 };
        CHECK(!mr_client_gfx_try_snapshot(cap->probeBusy, &snapshot));
        CHECK(snapshot.width == 42);
    }
    CHECK(bgraPixels != NULL);
    CHECK(commitUptimeNs > 0);
    CHECK(strideBytes == width * 4u);
    CHECK(height > 0);
    cap->lastGen = generation;
    cap->cornerPixel = bgraPixels[0];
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

static void test_fragmented_damage(void) {
    MRClientDirtyRect regions[MR_CLIENT_GFX_MAX_DIRTY_RECTS];
    MRClientDirtyRect points[64];
    for (int i = 0; i < 32; ++i) {
        points[i] = (MRClientDirtyRect){ 4 * i, 0, 1, 1 };
        points[32 + i] = (MRClientDirtyRect){ 3839 - 4 * i, 2159, 1, 1 };
    }
    for (size_t batch = 1; batch <= 64; batch *= 2) {
        size_t count = 0;
        for (size_t start = 0; start < 64; start += batch) {
            bool full = false;
            count = mr_client_gfx_merge_dirty_rects(regions, count, MR_CLIENT_GFX_MAX_DIRTY_RECTS,
                                                     points + start, batch, 3840, 2160, &full);
            CHECK(!full && count > 0 && count <= MR_CLIENT_GFX_MAX_DIRTY_RECTS);
        }
        int64_t pixels = 0;
        for (size_t j = 0; j < count; ++j)
            pixels += (int64_t)regions[j].width * regions[j].height;
        CHECK(pixels <= 256);
        for (size_t i = 0; i < 64; ++i) {
            bool covered = false;
            for (size_t j = 0; j < count; ++j) {
                MRClientDirtyRect r = regions[j];
                if (points[i].x >= r.x && points[i].x < r.x + r.width &&
                    points[i].y >= r.y && points[i].y < r.y + r.height)
                    covered = true;
            }
            CHECK(covered);
        }
    }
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
    cap.probeBusy = gfx;
    CHECK(mr_client_gfx_try_consume(gfx, 0, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(cap.lastGen == gen1);
    CHECK(cap.sawFullRedraw == true);
    CHECK(cap.samplePixel[0] == 0xAA && cap.samplePixel[2] == 0xCC);

    /* Nothing dirty -> second consume returns false. */
    CHECK(mr_client_gfx_try_consume(gfx, gen1, capture_consumer, &cap) == MR_GFX_IDLE);

    /* Partial dirty update with same generation -> partial redraw, overlapping rects merged. */
    MRClientDirtyRect overlapping[2] = {
        { 1, 1, 4, 4 },
        { 3, 2, 5, 3 },
    };
    CHECK(mr_client_gfx_commit_dirty(gfx, src, 16, 16, 16 * 4, overlapping, 2));
    memset(&cap, 0, sizeof(cap));
    CHECK(mr_client_gfx_try_consume(gfx, gen1, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(cap.sawFullRedraw == false);
    CHECK(cap.rectCount == 1);
    CHECK(cap.rects[0].x == 1 && cap.rects[0].y == 1 &&
          cap.rects[0].width == 7 && cap.rects[0].height == 4);

    /* Resize bumps generation and triggers full redraw on next commit. */
    CHECK(mr_client_gfx_resize(gfx, 32, 24));
    CHECK(mr_client_gfx_try_consume(gfx, gen1, capture_consumer, &cap) == MR_GFX_IDLE);
    MRClientGfxSnapshot snapshot;
    CHECK(mr_client_gfx_try_snapshot(gfx, &snapshot));
    CHECK(snapshot.width == 32 && snapshot.height == 24);
    uint64_t gen2 = 0;
    mr_client_gfx_get_state(gfx, &w, &h, &gen2, &frames);
    CHECK(w == 32 && h == 24 && gen2 == gen1 + 1);

    /* Seed the whole resized image, then queue partial paints before drawing.
     * Poison outside the declared damage to detect redundant full copies. */
    uint8_t resized[24 * 136];
    memset(resized, 0x42, sizeof(resized));
    MRClientDirtyRect corner = { 0, 0, 1, 1 };
    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, &corner, 1));
    memset(resized, 0x99, sizeof(resized));
    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, &corner, 1));
    CHECK(mr_client_gfx_try_consume(gfx, gen1, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(cap.sawFullRedraw && cap.lastGen == gen2 && cap.samplePixel[0] == 0x42);

    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, NULL, 0));
    MRClientDirtyRect sample = { 3, 2, 1, 1 };
    resized[2 * 136 + 3 * 4] = 0x73;
    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, &sample, 1));
    CHECK(mr_client_gfx_try_consume(gfx, gen2, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(cap.sawFullRedraw && cap.samplePixel[0] == 0x73);
    CHECK(mr_client_gfx_try_consume(gfx, gen2, capture_consumer, &cap) == MR_GFX_IDLE);

    /* A row crossing a column must not turn into a whole texture upload. */
    MRClientDirtyRect cross[] = { { 0, 2, 32, 1 }, { 3, 0, 1, 24 } };
    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, cross, 2));
    CHECK(mr_client_gfx_try_consume(gfx, gen2, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(!cap.sawFullRedraw && cap.rectCount == 2);
    CHECK(cap.rects[0].height == 1 && cap.rects[1].width == 1);

    /* The bounding box spans the desktop, but the gap must survive. */
    MRClientDirtyRect bands[] = { { 0, 0, 32, 2 }, { 0, 3, 32, 21 } };
    memset(resized, 0x55, sizeof(resized));
    CHECK(mr_client_gfx_commit_dirty(gfx, resized, 32, 24, 136, bands, 2));
    CHECK(mr_client_gfx_try_consume(gfx, gen2, capture_consumer, &cap) == MR_GFX_CONSUMED);
    CHECK(cap.cornerPixel == 0x55 && cap.samplePixel[0] == 0x73);

    mr_client_gfx_destroy(gfx);
}

static bool reject_key(void *ctx, uint8_t scancode, bool extended, bool isDown) {
    (void)ctx;
    (void)scancode;
    (void)extended;
    (void)isDown;
    return false;
}

static void test_display_visibility(void) {
    MRDisplayOutput output = {0};
    const uint64_t hidden = 1000000000ULL;
    const uint64_t deadline = hidden + 500000000ULL;
    CHECK(!mr_display_change_due(&output, 0, deadline));
    CHECK(!mr_display_change_due(&output, hidden, deadline - 1));
    CHECK(mr_display_change_due(&output, hidden, deadline));
    mr_display_change_result(&output, true, true, deadline);
    CHECK(!mr_display_change_due(&output, hidden, deadline + 1));
    CHECK(mr_display_change_due(&output, 0, deadline + 1));
    /* A failed resume must be retried even on an idle desktop. */
    mr_display_change_result(&output, false, false, deadline + 1);
    CHECK(!mr_display_change_due(&output, 0, deadline + 2));
    CHECK(mr_display_change_due(&output, 0, deadline + 250000001ULL));
    mr_display_change_result(&output, false, true, deadline + 250000001ULL);
    CHECK(!mr_display_change_due(&output, 0, deadline + 250000002ULL));
    /* Rapid show/hide starts a fresh occlusion interval. */
    CHECK(!mr_display_change_due(&output, deadline + 250000002ULL, deadline + 250000003ULL));
    CHECK(mr_display_change_due(&output, hidden, deadline + 500000000ULL));
}

static void test_wheel_queue(void) {
    MRInputQueue queue = { .head = MR_INPUT_CAPACITY - 1 };
    MRInputEvent out;
    MRInputEvent wheel = { .kind = MR_INPUT_WHEEL, .x = 42, .y = 55, .deltaY = 30 };
    for (int i = 0; i < 5; i++) CHECK(mr_input_push(&queue, wheel));
    CHECK(queue.count == 2);
    wheel.deltaY = -30;
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_pop(&queue, &out) && out.deltaY == 120);
    CHECK(mr_input_pop(&queue, &out) && out.deltaY == 30);
    CHECK(mr_input_pop(&queue, &out) && out.deltaY == -30);

    wheel.deltaY = 0;
    wheel.deltaX = -60;
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_pop(&queue, &out) && out.deltaX == -120 && out.deltaY == 0);
    wheel.x++;
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_KEY, .down = true }));
    CHECK(mr_input_push(&queue, wheel));
    wheel.deltaY = 10;
    CHECK(mr_input_push(&queue, wheel));
    CHECK(mr_input_push(&queue, wheel));
    CHECK(queue.count == 6);
    CHECK(mr_input_pop(&queue, &out) && out.x == 42 && out.deltaX == -60);
    CHECK(mr_input_pop(&queue, &out) && out.x == 43 && out.deltaX == -60);
    CHECK(mr_input_pop(&queue, &out) && out.kind == MR_INPUT_KEY);
    CHECK(mr_input_pop(&queue, &out) && out.deltaX == -60 && out.deltaY == 0);
    for (int i = 0; i < 2; ++i)
        CHECK(mr_input_pop(&queue, &out) && out.deltaX == -60 && out.deltaY == 10);
}

static void test_input_queue(void) {
    MRInputQueue queue = {0};
    MRInputEvent event;
    CHECK(!mr_input_pop(&queue, &event));
    for (unsigned round = 0; round < MR_INPUT_CAPACITY; ++round) {
        for (uint16_t i = 0; i < 100; ++i)
            CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_HOVER, .x = i }));
        CHECK(queue.count == 1);
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_BUTTON, .down = true }));
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_MOVE, .x = 10 }));
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_MOVE, .x = 20 }));
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_RELEASE_ALL }));
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_HOVER, .x = 12 }));
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_HOVER && event.x == 99);
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_BUTTON && event.down);
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_MOVE && event.x == 10);
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_MOVE && event.x == 20);
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_RELEASE_ALL);
        CHECK(mr_input_pop(&queue, &event) && event.kind == MR_INPUT_HOVER && event.x == 12);
    }
    const MRInputEvent pair = { .kind = MR_INPUT_MOVE, .recenter = true,
                                .centerX = 960, .centerY = 540, .x = 1910, .y = 540 };
    for (unsigned i = 0; i < MR_INPUT_CAPACITY - MR_INPUT_RESERVED - 1; ++i)
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_MOVE }));
    CHECK(mr_input_push(&queue, pair));
    CHECK(!mr_input_push(&queue, pair));
    CHECK(queue.count == MR_INPUT_CAPACITY - MR_INPUT_RESERVED);
    CHECK(!mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_WHEEL }));
    CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_BUTTON, .down = false }));
    while (queue.count < MR_INPUT_CAPACITY - 1)
        CHECK(mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_KEY, .down = true }));
    CHECK(!mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_KEY }));
    CHECK(!mr_input_push(&queue, (MRInputEvent){ .kind = MR_INPUT_KEY }));
    CHECK(queue.count == MR_INPUT_CAPACITY);
    unsigned pairs = 0;
    while (queue.count) {
        CHECK(mr_input_pop(&queue, &event));
        if (event.recenter) {
            CHECK(event.kind == MR_INPUT_MOVE && event.centerX == 960 && event.centerY == 540);
            CHECK(event.x == 1910 && event.y == 540);
            pairs++;
        }
    }
    CHECK(pairs == 1);
    CHECK(event.kind == MR_INPUT_RELEASE_ALL);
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
    CHECK(mr_client_input_handle_key(&st, 0x00, false, capture_key, &kc));
    CHECK(kc.count == 3); /* Late physical release after focus loss. */
    CHECK(!mr_client_input_handle_key(&st, 0x00, true, reject_key, NULL));
    CHECK(mr_client_input_release_all(&st, capture_key, &kc) == 0);
    CHECK(mr_client_input_handle_key(&st, 0x00, true, capture_key, &kc));
    CHECK(!mr_client_input_handle_key(&st, 0x00, false, reject_key, NULL));
    CHECK(mr_client_input_release_all(&st, reject_key, NULL) == 0);
    CHECK(mr_client_input_release_all(&st, capture_key, &kc) == 1);
}

static void test_wheel_rotations(void) {
    uint16_t rotations[MR_WHEEL_MAX_PACKETS];
    for (int32_t delta = -960; delta <= 960; delta++) {
        size_t count = mr_client_wheel_rotations(delta, rotations);
        CHECK(count <= MR_WHEEL_MAX_PACKETS);
        CHECK((count == 0) == (delta == 0));
        int32_t decoded = 0;
        for (size_t i = 0; i < count; i++) {
            /* Mirror the pinned mac_shadow_mouse_wheel receiver. */
            CHECK(rotations[i] <= 0x1ff);
            int32_t step = rotations[i];
            if (step & 0x100) step -= 0x200;
            CHECK(delta < 0 ? step < 0 : step > 0);
            decoded += step;
        }
        CHECK(decoded == delta);
    }
    CHECK(mr_client_wheel_rotations(INT32_MIN, rotations) == MR_WHEEL_MAX_PACKETS);
    CHECK(mr_client_wheel_rotations(INT32_MAX, rotations) == MR_WHEEL_MAX_PACKETS);
}

int main(void) {
    test_display_visibility();
    test_wheel_rotations();
    test_wheel_queue();
    test_fragmented_damage();
    test_input_queue();
    test_gfx_dirty_and_generation();
    test_input_mapping_and_release_all();
    printf("test_client_gfx_input: PASS\n");
    return 0;
}
