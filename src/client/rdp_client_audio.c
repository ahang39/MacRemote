#include "rdp_client_audio.h"

#include <freerdp/channels/rdpsnd.h>
#include <freerdp/client/cmdline.h>
#include <winpr/crt.h>

bool mr_client_audio_configure(rdpSettings *settings, bool lowBandwidth) {
    if (!settings) {
        return false;
    }
    if (!freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, TRUE)) {
        return false;
    }
    if (!freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, FALSE)) {
        return false;
    }
    if (!freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE)) {
        return false;
    }

    const char *latencyArg = lowBandwidth ? "latency:35" : "latency:15";
    const char *const params[] = {
        RDPSND_CHANNEL_NAME,
        "sys:mac",
        latencyArg,
    };

    if (!freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME)) {
        if (!freerdp_client_add_static_channel(settings, ARRAYSIZE(params), params)) {
            return false;
        }
    }
    if (!freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME)) {
        if (!freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(params), params)) {
            return false;
        }
    }
    return true;
}
