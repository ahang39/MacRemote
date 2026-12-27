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

/* The session mutex protects the queue, never the transport write. */
typedef enum {
    MR_INPUT_HOVER, MR_INPUT_MOVE, MR_INPUT_BUTTON, MR_INPUT_WHEEL,
    MR_INPUT_KEY, MR_INPUT_RELEASE_KEYS, MR_INPUT_RELEASE_ALL
} MRInputKind;

typedef struct {
    MRInputKind kind;
    uint16_t x, y, code;
    bool down;
    bool recenter;
    uint16_t centerX, centerY;
    int32_t deltaY, deltaX;
} MRInputEvent;

enum { MR_INPUT_CAPACITY = 256, MR_INPUT_RESERVED = 32 };
typedef struct {
    MRInputEvent events[MR_INPUT_CAPACITY];
    size_t head, count;
} MRInputQueue;

bool mr_input_push(MRInputQueue *queue, MRInputEvent event);
bool mr_input_pop(MRInputQueue *queue, MRInputEvent *event);

/* Keep work bounded even for malformed input. */
#define MR_WHEEL_MAX_PACKETS 4
size_t mr_client_wheel_rotations(int32_t delta, uint16_t rotations[MR_WHEEL_MAX_PACKETS]);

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
