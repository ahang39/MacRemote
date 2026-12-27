#include "rdp_client_session.h"
#include "rdp_client_traffic.h"

#include <freerdp/error.h>
#include <dispatch/dispatch.h>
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
    MRClientSession *session;
    dispatch_semaphore_t done;
    unsigned failures;
    unsigned retries;
} RetryTest;

static void retry_on_failure(MRClientState state, const char *message, void *context) {
    RetryTest *test = context;
    if (state == MR_CLIENT_STATE_RECONNECTING) {
        CHECK(strcmp(message, "Reconnecting…") == 0);
        test->retries++;
    } else if (state == MR_CLIENT_STATE_FAILED) {
        CHECK(strcmp(message, "Invalid connection configuration") == 0);
        if (++test->failures == 1) {
            CHECK(mr_client_session_reconnect(test->session));
        } else {
            dispatch_semaphore_signal(test->done);
        }
    }
}

static void test_retry_during_worker_exit(void) {
    /* Gateway port zero fails configuration before freerdp_connect. */
    MRClientConfig config = {
        .host = "host.invalid", .gatewayHostname = "gateway.invalid",
        .gatewayUsageMethod = 1, .gatewayPort = 0, .disableClipboard = true
    };
    MRClientCallbacks callbacks = { .onStateChanged = retry_on_failure };
    RetryTest test = { .done = dispatch_semaphore_create(0) };
    test.session = mr_client_session_create(&config, &callbacks, &test);
    CHECK(test.session);
    /* Size survives until negotiation, while disconnected input is rejected. */
    CHECK(mr_client_session_request_resize(test.session, 1920, 1080, 150));
    CHECK(!mr_client_session_send_hover(test.session, 10, 20));
    CHECK(!mr_client_session_send_recentered_move(test.session, 960, 540, 1910, 540));
    CHECK(!mr_client_session_send_key(test.session, 0x00, true));
    CHECK(mr_client_session_start(test.session));
    CHECK(dispatch_semaphore_wait(test.done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    CHECK(!mr_client_session_send_mouse_button(test.session, 0, true, 1, 1));
    CHECK(!mr_client_session_send_wheel(test.session, 120, 0, 1, 1));
    mr_client_session_destroy(test.session);
    CHECK(test.failures == 2 && test.retries == 1);
    dispatch_release(test.done);
}

static void test_codec_intervals(void) {
    MRClientTraffic traffic;
    mr_traffic_init(&traffic);
    const char *label = "";
    CHECK(mr_traffic_sample(&traffic, &label) == 0 && !*label);
    mr_traffic_record(&traffic, RDPGFX_CODECID_AVC444v2, UINT32_MAX);
    mr_traffic_record(&traffic, RDPGFX_CODECID_AVC444v2, 1);
    CHECK(mr_traffic_sample(&traffic, &label) == (uint64_t)UINT32_MAX + 1);
    CHECK(strcmp(label, "AVC444v2") == 0);
    mr_traffic_record(&traffic, RDPGFX_CODECID_AVC420, 800);
    mr_traffic_record(&traffic, RDPGFX_CODECID_CLEARCODEC, 20);
    mr_traffic_record(&traffic, RDPGFX_CODECID_CLEARCODEC, 50);
    CHECK(mr_traffic_sample(&traffic, &label) == 870 && strcmp(label, "AVC420") == 0);
    CHECK(mr_traffic_sample(&traffic, &label) == 0 && strcmp(label, "AVC420") == 0);
    mr_traffic_record(&traffic, RDPGFX_CODECID_MAX, 1);
    mr_traffic_record(&traffic, RDPGFX_CODECID_ALPHA, 42);
    CHECK(mr_traffic_sample(&traffic, &label) == 42 && !*label);
}

int main(void) {
    test_codec_intervals();
    test_retry_during_worker_exit();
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
