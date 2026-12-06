#ifndef MACREMOTE_RDP_CLIENT_GFX_H
#define MACREMOTE_RDP_CLIENT_GFX_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MR_CLIENT_GFX_MAX_DIRTY_RECTS 32

typedef struct {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} MRClientDirtyRect;

typedef struct MRClientGfxBuffer MRClientGfxBuffer;

typedef void (*MRClientGfxConsumeFn)(
    const uint8_t *bgraPixels,
    uint32_t width,
    uint32_t height,
    uint32_t strideBytes,
    uint64_t generation,
    bool fullRedraw,
    const MRClientDirtyRect *rects,
    size_t rectCount,
    void *userData);

MRClientGfxBuffer *mr_client_gfx_create(void);
void mr_client_gfx_destroy(MRClientGfxBuffer *gfx);

/* Reallocate staging framebuffer and bump surface generation. */
bool mr_client_gfx_resize(MRClientGfxBuffer *gfx, uint32_t width, uint32_t height);

/* Copy dirty rectangles from FreeRDP's BGRA32 primary buffer into staging storage.
 * Returns true if any pixels changed and the renderer should redraw. */
bool mr_client_gfx_commit_dirty(
    MRClientGfxBuffer *gfx,
    const uint8_t *srcPixels,
    uint32_t srcWidth,
    uint32_t srcHeight,
    uint32_t srcStrideBytes,
    const MRClientDirtyRect *rects,
    size_t rectCount);

/* Atomically consume accumulated dirty rects under the buffer lock and invoke
 * consumer synchronously (keeping pixel memory valid for the callback duration).
 * Returns true if a frame/dirty update was consumed. */
bool mr_client_gfx_consume(
    MRClientGfxBuffer *gfx,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *userData);

/* Query current dimensions and generation without modifying dirty state. */
void mr_client_gfx_get_state(
    MRClientGfxBuffer *gfx,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint64_t *outGeneration,
    uint64_t *outFramesCommitted);

/* Real measured P95 commit-to-Metal-consume latency in milliseconds (-1 if no samples). */
int32_t mr_client_gfx_p95_present_ms(MRClientGfxBuffer *gfx);

/* Helper exposed for unit testing rectangle clamping and merging. */
size_t mr_client_gfx_merge_dirty_rects(
    MRClientDirtyRect *accum,
    size_t accumCount,
    size_t accumCapacity,
    const MRClientDirtyRect *incoming,
    size_t incomingCount,
    uint32_t surfaceWidth,
    uint32_t surfaceHeight,
    bool *outCollapsedToFull);

#ifdef __cplusplus
}
#endif

#endif /* MACREMOTE_RDP_CLIENT_GFX_H */
