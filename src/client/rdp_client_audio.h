#ifndef MACREMOTE_RDP_CLIENT_AUDIO_H
#define MACREMOTE_RDP_CLIENT_AUDIO_H

#include <stdbool.h>
#include <freerdp/settings.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Configure rdpsnd static & dynamic macOS playback channels for LAN vs Low-bandwidth mode. */
bool mr_client_audio_configure(rdpSettings *settings, bool lowBandwidth);

#ifdef __cplusplus
}
#endif

#endif /* MACREMOTE_RDP_CLIENT_AUDIO_H */
