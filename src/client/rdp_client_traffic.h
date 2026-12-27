#ifndef MACREMOTE_RDP_CLIENT_TRAFFIC_H
#define MACREMOTE_RDP_CLIENT_TRAFFIC_H

#include <freerdp/channels/rdpgfx.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

/* Written on the graphics channel, sampled by the HUD. Each command
 * contributes its payload to exactly one interval, even across a UI stall. */
typedef struct {
    _Atomic uint64_t bytes[RDPGFX_CODECID_MAX];
} MRClientTraffic;

static inline void mr_traffic_init(MRClientTraffic *traffic) {
    for (size_t i = 0; i < RDPGFX_CODECID_MAX; i++) atomic_init(&traffic->bytes[i], 0);
}

static inline void mr_traffic_record(MRClientTraffic *traffic, uint32_t codec, uint32_t length) {
    if (codec < RDPGFX_CODECID_MAX)
        atomic_fetch_add_explicit(&traffic->bytes[codec], length, memory_order_relaxed);
}

static inline const char *mr_traffic_codec(uint32_t codec) {
    switch (codec) {
        case RDPGFX_CODECID_AVC444v2: return "AVC444v2";
        case RDPGFX_CODECID_AVC444: return "AVC444";
        case RDPGFX_CODECID_AVC420: return "AVC420";
        case RDPGFX_CODECID_CAVIDEO: return "RemoteFX";
        case RDPGFX_CODECID_CAPROGRESSIVE:
        case RDPGFX_CODECID_CAPROGRESSIVE_V2: return "Progressive";
        case RDPGFX_CODECID_CLEARCODEC: return "ClearCodec";
        case RDPGFX_CODECID_UNCOMPRESSED: return "Raw";
        case RDPGFX_CODECID_PLANAR: return "Planar";
        default: return "";
    }
}

/* Keep the last observed codec on an idle desktop. A new channel explicitly
 * resets the label. An unrecognized dominant codec clears the old label. */
static inline uint64_t mr_traffic_sample(MRClientTraffic *traffic, const char **label) {
    uint64_t total = 0, largest = 0;
    for (uint32_t i = 0; i < RDPGFX_CODECID_MAX; i++) {
        const uint64_t bytes = atomic_exchange_explicit(&traffic->bytes[i], 0, memory_order_relaxed);
        total += bytes;
        if (bytes > largest) {
            largest = bytes;
            *label = mr_traffic_codec(i);
        }
    }
    return total;
}

#endif
