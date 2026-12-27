#ifndef MACREMOTE_RDP_CLIENT_VISIBILITY_H
#define MACREMOTE_RDP_CLIENT_VISIBILITY_H

#include <stdbool.h>
#include <stdint.h>

/* Per-connection state. The desired visibility lives with the window and
 * survives reconnects, but each new peer starts with output enabled. */
typedef struct {
    bool suppressed;
    uint64_t retryAtNs;
} MRDisplayOutput;

static inline bool mr_display_change_due(const MRDisplayOutput *output, uint64_t hiddenSinceNs,
                                         uint64_t nowNs) {
    if ((hiddenSinceNs != 0) == output->suppressed || nowNs < output->retryAtNs) return false;
    /* Ignore transient occlusion during animation and Space transitions. */
    return !hiddenSinceNs || (nowNs >= hiddenSinceNs && nowNs - hiddenSinceNs >= 500000000ULL);
}

static inline void mr_display_change_result(MRDisplayOutput *output, bool suppress,
                                            bool sent, uint64_t nowNs) {
    if (sent) {
        output->suppressed = suppress;
        output->retryAtNs = 0;
    } else {
        output->retryAtNs = nowNs + 250000000ULL;
    }
}

#endif
