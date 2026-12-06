#ifndef MACREMOTE_RDP_CLIENT_INPUT_H
#define MACREMOTE_RDP_CLIENT_INPUT_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t scancode;
    bool extended;
    bool valid;
} MRClientScancode;

typedef struct {
    uint8_t pressed[256]; /* bit 0: pressed; index = (extended ? 0x80 : 0) | (scancode & 0x7F) */
} MRClientKeyState;

typedef bool (*MRClientSendKeyFn)(void *ctx, uint8_t scancode, bool extended, bool isDown);

/* Map macOS virtual keyCode (kVK_*) to standard RDP physical scancode. */
MRClientScancode mr_client_input_map_keycode(uint16_t macKeyCode);

void mr_client_input_state_reset(MRClientKeyState *state);

/* Track and dispatch a key transition. Returns true if sent. */
bool mr_client_input_handle_key(
    MRClientKeyState *state,
    uint16_t macKeyCode,
    bool isDown,
    MRClientSendKeyFn sendFn,
    void *ctx);

/* Release all currently pressed keys (focus loss, minimize, disconnect).
 * Returns count of key-up events emitted. */
size_t mr_client_input_release_all(
    MRClientKeyState *state,
    MRClientSendKeyFn sendFn,
    void *ctx);

#ifdef __cplusplus
}
#endif

#endif /* MACREMOTE_RDP_CLIENT_INPUT_H */
