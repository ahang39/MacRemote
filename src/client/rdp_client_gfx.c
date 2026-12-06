#include "rdp_client_gfx.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MR_GFX_LATENCY_WINDOW 64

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
    uint32_t presentSamplesMs[MR_GFX_LATENCY_WINDOW];
    size_t presentSampleCount;
    size_t presentSampleCursor;
};

static uint64_t gfx_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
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
    if (!accum || accumCapacity == 0 || surfaceWidth == 0 || surfaceHeight == 0) {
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
        bool merged = false;
        for (size_t j = 0; j < count; j++) {
            if (rects_touch_or_overlap(&accum[j], &r)) {
                accum[j] = rect_union(&accum[j], &r);
                merged = true;
                break;
            }
        }
        if (!merged) {
            if (count < accumCapacity) {
                accum[count++] = r;
            } else {
                MRClientDirtyRect full = { 0, 0, (int32_t)surfaceWidth, (int32_t)surfaceHeight };
                accum[0] = full;
                if (outCollapsedToFull) *outCollapsedToFull = true;
                return 1;
            }
        }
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
        uint8_t *next = (uint8_t *)calloc(1, needed);
        if (!next) {
            return false;
        }
        free(gfx->pixels);
        gfx->pixels = next;
        gfx->capacity = needed;
    } else if (gfx->pixels && (gfx->width != width || gfx->height != height)) {
        memset(gfx->pixels, 0, needed);
    }
    gfx->width = width;
    gfx->height = height;
    gfx->stride = (uint32_t)stride;
    gfx->generation++;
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
    if (!effectiveRects || effectiveCount == 0 || gfx->fullDirty) {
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

bool mr_client_gfx_consume(
    MRClientGfxBuffer *gfx,
    uint64_t lastRenderedGeneration,
    MRClientGfxConsumeFn consumer,
    void *userData) {
    if (!gfx || !consumer) {
        return false;
    }

    pthread_mutex_lock(&gfx->lock);
    if (!gfx->pixels || !gfx->hasData || gfx->width == 0 || gfx->height == 0) {
        pthread_mutex_unlock(&gfx->lock);
        return false;
    }

    bool generationChanged = (lastRenderedGeneration != gfx->generation);
    if (!generationChanged && !gfx->fullDirty && gfx->dirtyCount == 0) {
        pthread_mutex_unlock(&gfx->lock);
        return false;
    }

    bool fullRedraw = generationChanged || gfx->fullDirty;
    MRClientDirtyRect fullRect = { 0, 0, (int32_t)gfx->width, (int32_t)gfx->height };
    const MRClientDirtyRect *rects = fullRedraw ? &fullRect : gfx->dirty;
    size_t count = fullRedraw ? 1 : gfx->dirtyCount;

    consumer(
        gfx->pixels,
        gfx->width,
        gfx->height,
        gfx->stride,
        gfx->generation,
        fullRedraw,
        rects,
        count,
        userData);

    if (gfx->lastCommitNs > 0) {
        uint64_t nowNs = gfx_monotonic_ns();
        if (nowNs >= gfx->lastCommitNs) {
            uint32_t ms = (uint32_t)((nowNs - gfx->lastCommitNs) / 1000000ULL);
            gfx->presentSamplesMs[gfx->presentSampleCursor] = ms;
            gfx->presentSampleCursor = (gfx->presentSampleCursor + 1u) % MR_GFX_LATENCY_WINDOW;
            if (gfx->presentSampleCount < MR_GFX_LATENCY_WINDOW) {
                gfx->presentSampleCount++;
            }
        }
    }

    gfx->dirtyCount = 0;
    gfx->fullDirty = false;
    pthread_mutex_unlock(&gfx->lock);
    return true;
}

static int compare_u32(const void *a, const void *b) {
    uint32_t va = *(const uint32_t *)a;
    uint32_t vb = *(const uint32_t *)b;
    return (va > vb) - (va < vb);
}

int32_t mr_client_gfx_p95_present_ms(MRClientGfxBuffer *gfx) {
    if (!gfx) return -1;
    pthread_mutex_lock(&gfx->lock);
    size_t n = gfx->presentSampleCount;
    if (n == 0) {
        pthread_mutex_unlock(&gfx->lock);
        return -1;
    }
    uint32_t copy[MR_GFX_LATENCY_WINDOW];
    memcpy(copy, gfx->presentSamplesMs, n * sizeof(uint32_t));
    pthread_mutex_unlock(&gfx->lock);

    qsort(copy, n, sizeof(uint32_t), compare_u32);
    size_t idx = (n * 95u) / 100u;
    if (idx >= n) idx = n - 1u;
    return (int32_t)copy[idx];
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
