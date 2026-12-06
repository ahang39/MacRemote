#include "rdp_client_session.h"

#include <freerdp/error.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            exit(1);                                                              \
        }                                                                         \
    } while (0)

int main(void) {
    MRClientProfileSpec lan = mr_client_profile_spec(MR_CLIENT_BANDWIDTH_HIGH);
    CHECK(lan.enableAvc444 == true);
    CHECK(lan.enableAvc420 == true);
    CHECK(lan.enableUdpMultitransport == true);
    CHECK(lan.disableWallpaper == false);
    CHECK(lan.maxDisplayWidth == 3840 && lan.maxDisplayHeight == 2160);

    MRClientProfileSpec low = mr_client_profile_spec(MR_CLIENT_BANDWIDTH_LOW);
    CHECK(low.enableAvc444 == false);
    CHECK(low.enableAvc420 == true);
    CHECK(low.enableUdpMultitransport == true);
    CHECK(low.disableWallpaper == true);
    CHECK(low.disableFullWindowDrag == true);
    CHECK(low.networkAutoDetect == true);
    CHECK(low.maxDisplayWidth == 1920 && low.maxDisplayHeight == 1080);

    /* High mode preserves <= 4K HiDPI resolution (rounded to even pixels). */
    uint32_t w = 0, h = 0;
    mr_client_compute_target_size(MR_CLIENT_BANDWIDTH_HIGH, 3441, 1441, &w, &h);
    CHECK(w == 3440 && h == 1440);
    CHECK(mr_client_compute_effective_scale(MR_CLIENT_BANDWIDTH_HIGH, 3024, 1964, 200) == 200);

    /* Ultrawide HiDPI > 3840 (e.g. 4800x2010) scales proportionally within H.264 4K limit & adjusts DPI. */
    mr_client_compute_target_size(MR_CLIENT_BANDWIDTH_HIGH, 4800, 2010, &w, &h);
    CHECK(w == 3840 && h == 1608);
    CHECK(mr_client_compute_effective_scale(MR_CLIENT_BANDWIDTH_HIGH, 4800, 2010, 200) == 150);
    CHECK(mr_client_compute_effective_scale(MR_CLIENT_BANDWIDTH_HIGH, 2400, 1005, 100) == 100);

    /* Low mode caps 4K/ultrawide cleanly within 1920x1080 preserving aspect ratio and even pixels. */
    mr_client_compute_target_size(MR_CLIENT_BANDWIDTH_LOW, 3840, 2160, &w, &h);
    CHECK(w == 1920 && h == 1080);
    mr_client_compute_target_size(MR_CLIENT_BANDWIDTH_LOW, 3440, 1440, &w, &h);
    CHECK(w == 1920 && h <= 1080 && (w % 2 == 0) && (h % 2 == 0));

    /* Recoverable mid-session disconnects trigger auto-reconnect; auth/logoff do not. */
    CHECK(mr_client_is_recoverable_disconnect(FREERDP_ERROR_CONNECT_TRANSPORT_FAILED, 0) == true);
    CHECK(mr_client_is_recoverable_disconnect(FREERDP_ERROR_CONNECT_FAILED, 0) == true);
    CHECK(mr_client_is_recoverable_disconnect(0, ERRINFO_GRAPHICS_SUBSYSTEM_FAILED) == true);
    CHECK(mr_client_is_recoverable_disconnect(FREERDP_ERROR_AUTHENTICATION_FAILED, 0) == false);
    CHECK(mr_client_is_recoverable_disconnect(FREERDP_ERROR_CONNECT_CANCELLED, 0) == false);
    CHECK(mr_client_is_recoverable_disconnect(FREERDP_ERROR_CONNECT_TRANSPORT_FAILED,
                                              ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION) == false);

    printf("test_client_profile_spec: PASS\n");
    return 0;
}
