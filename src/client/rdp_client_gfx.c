#include "rdp_client_gfx.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct MRClientGfxBuffer {
    pthread_mutex_t lock;
    uint8_t *pixels;
    size_t capacity;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint64_t generation;
    uint64_t framesCommitted;
    MRClientDirtyRect dirty[MR_CLIENT_GFX_MAX_DIRTY_RECTS];
    size_t dirtyCount;
    bool fullDirty;
    bool hasData;
    uint64_t lastCommitNs;
};

static uint64_t gfx_monotonic_ns(void) {
#ifdef __APPLE__
    /* Same uptime epoch as Metal drawable.presentedTime, excluding sleep. */
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

static bool clamp_rect(const MRClientDirtyRect *in, uint32_t w, uint32_t h, MRClientDirtyRect *out) {
    if (!in || w == 0 || h == 0 || in->width <= 0 || in->height <= 0) {
        return false;
    }
    int64_t x0 = in->x;
    int64_t y0 = in->y;
    int64_t x1 = (int64_t)in->x + (int64_t)in->width;
    int64_t y1 = (int64_t)in->y + (int64_t)in->height;

    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > (int64_t)w) x1 = (int64_t)w;
    if (y1 > (int64_t)h) y1 = (int64_t)h;

    if (x1 <= x0 || y1 <= y0) {
        return false;
    }
    out->x = (int32_t)x0;
    out->y = (int32_t)y0;
    out->width = (int32_t)(x1 - x0);
    out->height = (int32_t)(y1 - y0);
    return true;
}

static bool rects_touch_or_overlap(const MRClientDirtyRect *a, const MRClientDirtyRect *b) {
    int64_t ax1 = (int64_t)a->x + a->width;
    int64_t ay1 = (int64_t)a->y + a->height;
    int64_t bx1 = (int64_t)b->x + b->width;
    int64_t by1 = (int64_t)b->y + b->height;
    return !(ax1 < b->x || bx1 < a->x || ay1 < b->y || by1 < a->y);
}

static MRClientDirtyRect rect_union(const MRClientDirtyRect *a, const MRClientDirtyRect *b) {
    int32_t x0 = a->x < b->x ? a->x : b->x;
    int32_t y0 = a->y < b->y ? a->y : b->y;
    int64_t ax1 = (int64_t)a->x + a->width;
    int64_t ay1 = (int64_t)a->y + a->height;
    int64_t bx1 = (int64_t)b->x + b->width;
    int64_t by1 = (int64_t)b->y + b->height;
    int64_t x1 = ax1 > bx1 ? ax1 : bx1;
    int64_t y1 = ay1 > by1 ? ay1 : by1;
    MRClientDirtyRect r = { x0, y0, (int32_t)(x1 - x0), (int32_t)(y1 - y0) };
    return r;
}

size_t mr_client_gfx_merge_dirty_rects(
    MRClientDirtyRect *accum,
    size_t accumCount,
    size_t accumCapacity,
    const MRClientDirtyRect *incoming,
    size_t incomingCount,
    uint32_t surfaceWidth,
    uint32_t surfaceHeight,
    bool *outCollapsedToFull) {
    if (outCollapsedToFull) {
        *outCollapsedToFull = false;
    }
    if (!accum || accumCapacity == 0 || accumCount > accumCapacity ||
        (!incoming && incomingCount) || surfaceWidth == 0 || surfaceHeight == 0) {
        return 0;
    }
    size_t count = accumCount;
    for (size_t i = 0; i < incomingCount; i++) {
        MRClientDirtyRect r;
        if (!clamp_rect(&incoming[i], surfaceWidth, surfaceHeight, &r)) {
            continue;
        }
        if (r.x == 0 && r.y == 0 && (uint32_t)r.width == surfaceWidth &&
            (uint32_t)r.height == surfaceHeight) {
            accum[0] = r;
            if (outCollapsedToFull) *outCollapsedToFull = true;
            return 1;
        }
        /* At capacity, grow the entry that adds the fewest upload pixels.
         * A 33rd cursor-sized change should not force a full desktop upload. */
        if (count == accumCapacity) {
            size_t best = 0;
            int64_t leastGrowth = INT64_MAX;
            int64_t total = 0;
            for (size_t j = 0; j < count; ++j) {
                MRClientDirtyRect combined = rect_union(&accum[j], &r);
                int64_t area = (int64_t)accum[j].width * accum[j].height;
                int64_t growth = (int64_t)combined.width * combined.height - area;
                if (growth == 0) {
                    leastGrowth = 0;
                    break;
                }
                total += area;
                if (growth < leastGrowth) {
                    best = j;
                    leastGrowth = growth;
                }
            }
            if (leastGrowth == 0) continue;
            /* GDI often enumerates a local run followed by a distant update.
             * Fold two neighbors to free a slot if that costs less. */
            size_t fold = 0;
            for (size_t j = 1; j < count; ++j) {
                MRClientDirtyRect pair = rect_union(&accum[j - 1], &accum[j]);
                int64_t growth = (int64_t)pair.width * pair.height +
                                 (int64_t)r.width * r.height -
                                 (int64_t)accum[j - 1].width * accum[j - 1].height -
                                 (int64_t)accum[j].width * accum[j].height;
                if (growth < leastGrowth) {
                    fold = j;
                    leastGrowth = growth;
                }
            }
            if (total + leastGrowth >= (int64_t)surfaceWidth * surfaceHeight) {
                accum[0] = (MRClientDirtyRect){ 0, 0, (int32_t)surfaceWidth, (int32_t)surfaceHeight };
                if (outCollapsedToFull) *outCollapsedToFull = true;
                return 1;
            }
            if (fold) {
                accum[fold - 1] = rect_union(&accum[fold - 1], &accum[fold]);
                accum[fold] = r;
            } else {
                accum[best] = rect_union(&accum[best], &r);
            }
            continue;
        }
        bool merged = false;
        for (size_t j = 0; j < count; j++) {
            if (rects_touch_or_overlap(&accum[j], &r)) {
                MRClientDirtyRect combined = rect_union(&accum[j], &r);
                /* A thin horizontal and vertical strip can touch but span the
                 * entire screen. Bound extra upload work while space remains. */
                int64_t area = (int64_t)accum[j].width * accum[j].height +
                               (int64_t)r.width * r.height;
                if ((int64_t)combined.width * combined.height > area + area / 2) {
                    continue;
                }
                accum[j] = combined;
                merged = true;
                break;
            }
        }
        if (!merged) accum[count++] = r;
    }
    return count;
}

MRClientGfxBuffer *mr_client_gfx_create(void) {
    MRClientGfxBuffer *gfx = (MRClientGfxBuffer *)calloc(1, sizeof(*gfx));
    if (!gfx) {
        return NULL;
    }
    if (pthread_mutex_init(&gfx->lock, NULL) != 0) {
        free(gfx);
        return NULL;
    }
    return gfx;
}

void mr_client_gfx_destroy(MRClientGfxBuffer *gfx) {
    if (!gfx) {
        return;
    }
    pthread_mutex_lock(&gfx->lock);
    free(gfx->pixels);
    gfx->pixels = NULL;
    gfx->capacity = 0;
    gfx->width = 0;
    gfx->height = 0;
    gfx->stride = 0;
    pthread_mutex_unlock(&gfx->lock);
    pthread_mutex_destroy(&gfx->lock);
    free(gfx);
}

static bool resize_locked(MRClientGfxBuffer *gfx, uint32_t width, uint32_t height) {
    if (width == 0 || height == 0 || width > 16384 || height > 16384) {
        return false;
    }
    size_t stride = (size_t)width * 4u;
    size_t needed = stride * (size_t)height;
    if (needed > gfx->capacity) {
        /* hasData stays false until the first paint overwrites every pixel. */
        uint8_t *next = (uint8_t *)malloc(needed);
        if (!next) {
            return false;
        }

        free(gfx->pixels);
        gfx->pixels = next;
        gfx->capacity = needed;
    }
    gfx->width = width;
    gfx->height = height;
    gfx->stride = (uint32_t)stride;
    gfx->generation++;
    gfx->lastCommitNs = 0;
    gfx->dirtyCount = 0;
    gfx->fullDirty = true;
    gfx->hasData = false;
    return true;
}

bool mr_client_gfx_resize(MRClientGfxBuffer *gfx, uint32_t width, uint32_t height) {
    if (!gfx) {
        return false;
    }
    pthread_mutex_lock(&gfx->lock);
    bool ok = resize_locked(gfx, width, height);
    pthread_mutex_unlock(&gfx->lock);
    return ok;
}

/* A full-surface rectangle or consecutive full-width bands cover every
 * pixel. A bounding box alone cannot establish this for sparse damage. */
static bool covers_surface(const MRClientDirtyRect *rects, size_t count,
                           int32_t width, int32_t height) {
    int32_t covered = 0;
    for (size_t i = 0; i < count; ++i) {
        const MRClientDirtyRect r = rects[i];
        if (r.x != 0 || r.width != width || r.y < 0 || r.y > covered || r.height <= 0)
            continue;
        if (r.height >= height - r.y) return true;
        if (r.y + r.height > covered) covered = r.y + r.height;
    }
    return false;
}

bool mr_client_gfx_commit_dirty(
    MRClientGfxBuffer *gfx,
    const uint8_t *srcPixels,
    uint32_t srcWidth,
    uint32_t srcHeight,
    uint32_t srcStrideBytes,
    const MRClientDirtyRect *rects,
    size_t rectCount) {
    if (!gfx || !srcPixels || srcWidth == 0 || srcHeight == 0 || srcStrideBytes < srcWidth * 4u) {
        return false;
    }

    pthread_mutex_lock(&gfx->lock);
    if (gfx->width != srcWidth || gfx->height != srcHeight || !gfx->pixels) {
        if (!resize_locked(gfx, srcWidth, srcHeight)) {
            pthread_mutex_unlock(&gfx->lock);
            return false;
        }
    }

    MRClientDirtyRect fullRect = { 0, 0, (int32_t)srcWidth, (int32_t)srcHeight };
    const MRClientDirtyRect *effectiveRects = rects;
    size_t effectiveCount = rectCount;
    /* fullDirty describes the next GPU upload. Once staging is initialized,
     * later paints only need to patch their own pixels, even before consume. */
    const bool complete = !effectiveRects || effectiveCount == 0 || !gfx->hasData ||
                          covers_surface(effectiveRects, effectiveCount, fullRect.width, fullRect.height);
    if (complete) {
        effectiveRects = &fullRect;
        effectiveCount = 1;
    }

    bool copiedAny = false;
    for (size_t i = 0; i < effectiveCount; i++) {
        MRClientDirtyRect r;
        if (!clamp_rect(&effectiveRects[i], srcWidth, srcHeight, &r)) {
            continue;
        }
        size_t rowBytes = (size_t)r.width * 4u;
        if (r.x == 0 && (uint32_t)r.width == srcWidth && srcStrideBytes == gfx->stride) {
            const uint8_t *srcBase = srcPixels + (size_t)r.y * (size_t)srcStrideBytes;
            uint8_t *dstBase = gfx->pixels + (size_t)r.y * (size_t)gfx->stride;
            memcpy(dstBase, srcBase, rowBytes * (size_t)r.height);
        } else {
            for (int32_t row = 0; row < r.height; row++) {
                const uint8_t *srcRow =
                    srcPixels + (size_t)(r.y + row) * (size_t)srcStrideBytes + (size_t)r.x * 4u;
                uint8_t *dstRow =
                    gfx->pixels + (size_t)(r.y + row) * (size_t)gfx->stride + (size_t)r.x * 4u;
                memcpy(dstRow, srcRow, rowBytes);
            }
        }
        copiedAny = true;
    }

    if (copiedAny) {
        bool collapsed = false;
        if (gfx->fullDirty) {
            gfx->dirty[0] = fullRect;
            gfx->dirtyCount = 1;
        } else {
            gfx->dirtyCount = mr_client_gfx_merge_dirty_rects(
                gfx->dirty,
                gfx->dirtyCount,
                MR_CLIENT_GFX_MAX_DIRTY_RECTS,
                effectiveRects,
                effectiveCount,
                srcWidth,
                srcHeight,
                &collapsed);
            if (collapsed) {
                gfx->fullDirty = true;
            }
        }
        gfx->hasData = true;
        gfx->framesCommitted++;
        gfx->lastCommitNs = gfx_monotonic_ns();
    }

    pthread_mutex_unlock(&gfx->lock);
    return copiedAny;
}

MRClientGfxResult mr_client_gfx_try_consume(
    MRClientGfxBuffer *gfx,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *userData) {
    if (!gfx || !consumer) {
        return MR_GFX_IDLE;
    }

    if (pthread_mutex_trylock(&gfx->lock) != 0) return MR_GFX_BUSY;
    if (!gfx->pixels || !gfx->hasData || gfx->width == 0 || gfx->height == 0) {
        pthread_mutex_unlock(&gfx->lock);
        return MR_GFX_IDLE;
    }

    bool generationChanged = (lastRenderedGeneration != gfx->generation);
    if (!generationChanged && !gfx->fullDirty && gfx->dirtyCount == 0) {
        pthread_mutex_unlock(&gfx->lock);
        return MR_GFX_IDLE;
    }

    bool fullRedraw = generationChanged || gfx->fullDirty;
    const MRClientDirtyRect full = { 0, 0, (int32_t)gfx->width, (int32_t)gfx->height };
    consumer(gfx->pixels, gfx->width, gfx->height, gfx->stride, gfx->generation,
             gfx->lastCommitNs, fullRedraw, fullRedraw ? &full : gfx->dirty,
             fullRedraw ? 1 : gfx->dirtyCount, userData);
    gfx->dirtyCount = 0;
    gfx->fullDirty = false;
    pthread_mutex_unlock(&gfx->lock);
    return MR_GFX_CONSUMED;
}

bool mr_client_gfx_try_snapshot(MRClientGfxBuffer *gfx, MRClientGfxSnapshot *out) {
    if (!gfx || !out || pthread_mutex_trylock(&gfx->lock) != 0) return false;
    out->width = gfx->width;
    out->height = gfx->height;
    out->framesCommitted = gfx->framesCommitted;
    pthread_mutex_unlock(&gfx->lock);
    return true;
}

void mr_client_gfx_get_state(
    MRClientGfxBuffer *gfx,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint64_t *outGeneration,
    uint64_t *outFramesCommitted) {
    if (!gfx) {
        if (outWidth) *outWidth = 0;
        if (outHeight) *outHeight = 0;
        if (outGeneration) *outGeneration = 0;
        if (outFramesCommitted) *outFramesCommitted = 0;
        return;
    }
    pthread_mutex_lock(&gfx->lock);
    if (outWidth) *outWidth = gfx->width;
    if (outHeight) *outHeight = gfx->height;
    if (outGeneration) *outGeneration = gfx->generation;
    if (outFramesCommitted) *outFramesCommitted = gfx->framesCommitted;
    pthread_mutex_unlock(&gfx->lock);
}
