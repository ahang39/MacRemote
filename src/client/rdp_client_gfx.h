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
    uint64_t commitUptimeNs, /* Latest staged paint, captured under the same lock as pixels. */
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

typedef enum {
    MR_GFX_IDLE,
    MR_GFX_CONSUMED,
    MR_GFX_BUSY
} MRClientGfxResult;

/* Never wait for a paint or resize. BUSY preserves damage for a later attempt.
 * Pixels and rects stay valid only during the synchronous callback. Do not
 * call blocking buffer APIs from the callback. */
MRClientGfxResult mr_client_gfx_try_consume(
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

typedef struct {
    uint32_t width, height;
    uint64_t framesCommitted;
} MRClientGfxSnapshot;

/* Skip a busy sample without disturbing the last displayed values. */
bool mr_client_gfx_try_snapshot(MRClientGfxBuffer *gfx, MRClientGfxSnapshot *out);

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
