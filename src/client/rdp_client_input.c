#include "rdp_client_input.h"

#include <string.h>

size_t mr_client_wheel_rotations(int32_t delta, uint16_t rotations[MR_WHEEL_MAX_PACKETS]) {
    size_t count = 0;
    const int32_t limit = 240 * MR_WHEEL_MAX_PACKETS;
    if (delta > limit) delta = limit;
    if (delta < -limit) delta = -limit;
    while (delta != 0 && count < MR_WHEEL_MAX_PACKETS) {
        /* Signed nine-bit two's complement. Split large movements on whole
         * notches so receivers that discard fractional steps still scroll. */
        int32_t step = delta > 255 ? 240 : (delta < -255 ? -240 : delta);
        rotations[count++] = (uint16_t)((uint32_t)step & 0x1ffu);
        delta -= step;
    }
    return count;
}

/* Standard ANSI macOS virtual keyCodes (Carbon HIToolbox Events.h) -> RDP AT scancodes. */
MRClientScancode mr_client_input_map_keycode(uint16_t macKeyCode) {
    MRClientScancode r = { 0, false, true };
    switch (macKeyCode) {
        /* Letters */
        case 0x00: r.scancode = 0x1E; return r; /* A */
        case 0x01: r.scancode = 0x1F; return r; /* S */
        case 0x02: r.scancode = 0x20; return r; /* D */
        case 0x03: r.scancode = 0x21; return r; /* F */
        case 0x04: r.scancode = 0x23; return r; /* H */
        case 0x05: r.scancode = 0x22; return r; /* G */
        case 0x06: r.scancode = 0x2C; return r; /* Z */
        case 0x07: r.scancode = 0x2D; return r; /* X */
        case 0x08: r.scancode = 0x2E; return r; /* C */
        case 0x09: r.scancode = 0x2F; return r; /* V */
        case 0x0B: r.scancode = 0x30; return r; /* B */
        case 0x0C: r.scancode = 0x10; return r; /* Q */
        case 0x0D: r.scancode = 0x11; return r; /* W */
        case 0x0E: r.scancode = 0x12; return r; /* E */
        case 0x0F: r.scancode = 0x13; return r; /* R */
        case 0x10: r.scancode = 0x15; return r; /* Y */
        case 0x11: r.scancode = 0x14; return r; /* T */
        case 0x1F: r.scancode = 0x18; return r; /* O */
        case 0x20: r.scancode = 0x16; return r; /* U */
        case 0x22: r.scancode = 0x17; return r; /* I */
        case 0x23: r.scancode = 0x19; return r; /* P */
        case 0x25: r.scancode = 0x26; return r; /* L */
        case 0x26: r.scancode = 0x24; return r; /* J */
        case 0x28: r.scancode = 0x25; return r; /* K */
        case 0x2D: r.scancode = 0x31; return r; /* N */
        case 0x2E: r.scancode = 0x32; return r; /* M */

        /* Digits & punctuation */
        case 0x12: r.scancode = 0x02; return r; /* 1 */
        case 0x13: r.scancode = 0x03; return r; /* 2 */
        case 0x14: r.scancode = 0x04; return r; /* 3 */
        case 0x15: r.scancode = 0x05; return r; /* 4 */
        case 0x17: r.scancode = 0x06; return r; /* 5 */
        case 0x16: r.scancode = 0x07; return r; /* 6 */
        case 0x1A: r.scancode = 0x08; return r; /* 7 */
        case 0x1C: r.scancode = 0x09; return r; /* 8 */
        case 0x19: r.scancode = 0x0A; return r; /* 9 */
        case 0x1D: r.scancode = 0x0B; return r; /* 0 */
        case 0x1B: r.scancode = 0x0C; return r; /* - */
        case 0x18: r.scancode = 0x0D; return r; /* = */
        case 0x21: r.scancode = 0x1A; return r; /* [ */
        case 0x1E: r.scancode = 0x1B; return r; /* ] */
        case 0x2A: r.scancode = 0x2B; return r; /* \ */
        case 0x29: r.scancode = 0x27; return r; /* ; */
        case 0x27: r.scancode = 0x28; return r; /* ' */
        case 0x2B: r.scancode = 0x33; return r; /* , */
        case 0x2F: r.scancode = 0x34; return r; /* . */
        case 0x2C: r.scancode = 0x35; return r; /* / */
        case 0x32: r.scancode = 0x29; return r; /* ` */
        case 0x0A: r.scancode = 0x56; return r; /* ISO section / OEM 102 */

        /* Control & whitespace */
        case 0x24: r.scancode = 0x1C; return r; /* Return */
        case 0x30: r.scancode = 0x0F; return r; /* Tab */
        case 0x31: r.scancode = 0x39; return r; /* Space */
        case 0x33: r.scancode = 0x0E; return r; /* Backspace */
        case 0x35: r.scancode = 0x01; return r; /* Escape */

        /* Modifiers */
        case 0x37: r.scancode = 0x5B; r.extended = true; return r;  /* Left Command -> LWin */
        case 0x36: r.scancode = 0x5C; r.extended = true; return r;  /* Right Command -> RWin */
        case 0x38: r.scancode = 0x2A; return r;                     /* Left Shift */
        case 0x3C: r.scancode = 0x36; return r;                     /* Right Shift */
        case 0x39: r.scancode = 0x3A; return r;                     /* Caps Lock */
        case 0x3A: r.scancode = 0x38; return r;                     /* Left Option -> LAlt */
        case 0x3D: r.scancode = 0x38; r.extended = true; return r;  /* Right Option -> RAlt */
        case 0x3B: r.scancode = 0x1D; return r;                     /* Left Control */
        case 0x3E: r.scancode = 0x1D; r.extended = true; return r;  /* Right Control */

        /* Function keys */
        case 0x7A: r.scancode = 0x3B; return r; /* F1 */
        case 0x78: r.scancode = 0x3C; return r; /* F2 */
        case 0x63: r.scancode = 0x3D; return r; /* F3 */
        case 0x76: r.scancode = 0x3E; return r; /* F4 */
        case 0x60: r.scancode = 0x3F; return r; /* F5 */
        case 0x61: r.scancode = 0x40; return r; /* F6 */
        case 0x62: r.scancode = 0x41; return r; /* F7 */
        case 0x64: r.scancode = 0x42; return r; /* F8 */
        case 0x65: r.scancode = 0x43; return r; /* F9 */
        case 0x6D: r.scancode = 0x44; return r; /* F10 */
        case 0x67: r.scancode = 0x57; return r; /* F11 */
        case 0x6F: r.scancode = 0x58; return r; /* F12 */
        case 0x69: r.scancode = 0x37; r.extended = true; return r; /* F13 -> PrintScreen */

        /* Navigation */
        case 0x72: r.scancode = 0x52; r.extended = true; return r; /* Help / Insert */
        case 0x73: r.scancode = 0x47; r.extended = true; return r; /* Home */
        case 0x74: r.scancode = 0x49; r.extended = true; return r; /* Page Up */
        case 0x75: r.scancode = 0x53; r.extended = true; return r; /* Forward Delete */
        case 0x77: r.scancode = 0x4F; r.extended = true; return r; /* End */
        case 0x79: r.scancode = 0x51; r.extended = true; return r; /* Page Down */
        case 0x7B: r.scancode = 0x4B; r.extended = true; return r; /* Left Arrow */
        case 0x7C: r.scancode = 0x4D; r.extended = true; return r; /* Right Arrow */
        case 0x7D: r.scancode = 0x50; r.extended = true; return r; /* Down Arrow */
        case 0x7E: r.scancode = 0x48; r.extended = true; return r; /* Up Arrow */

        /* Keypad */
        case 0x52: r.scancode = 0x52; return r; /* KP 0 */
        case 0x53: r.scancode = 0x4F; return r; /* KP 1 */
        case 0x54: r.scancode = 0x50; return r; /* KP 2 */
        case 0x55: r.scancode = 0x51; return r; /* KP 3 */
        case 0x56: r.scancode = 0x4B; return r; /* KP 4 */
        case 0x57: r.scancode = 0x4C; return r; /* KP 5 */
        case 0x58: r.scancode = 0x4D; return r; /* KP 6 */
        case 0x59: r.scancode = 0x47; return r; /* KP 7 */
        case 0x5B: r.scancode = 0x48; return r; /* KP 8 */
        case 0x5C: r.scancode = 0x49; return r; /* KP 9 */
        case 0x41: r.scancode = 0x53; return r; /* KP . */
        case 0x43: r.scancode = 0x37; return r; /* KP * */
        case 0x45: r.scancode = 0x4E; return r; /* KP + */
        case 0x47: r.scancode = 0x45; return r; /* KP Clear -> NumLock */
        case 0x4B: r.scancode = 0x35; r.extended = true; return r; /* KP / */
        case 0x4C: r.scancode = 0x1C; r.extended = true; return r; /* KP Enter */
        case 0x4E: r.scancode = 0x4A; return r; /* KP - */

        default:
            r.valid = false;
            return r;
    }
}

/* Only fold already queued fractions of one wheel notch. Keep diagonal
 * Y/X ordering, reversals, discrete notches and pointer targets intact. */
static bool merge_wheel(MRInputEvent *last, const MRInputEvent *next) {
    if (last->kind != MR_INPUT_WHEEL || last->x != next->x || last->y != next->y) return false;
    const bool vertical = next->deltaX == 0;
    if (vertical ? last->deltaX != 0 : (next->deltaY != 0 || last->deltaY != 0)) return false;
    int32_t *prior = vertical ? &last->deltaY : &last->deltaX;
    const int32_t delta = vertical ? next->deltaY : next->deltaX;
    if (!*prior || !delta || (*prior < 0) != (delta < 0)) return false;
    const int64_t sum = (int64_t)*prior + delta;
    if (sum < -120 || sum > 120) return false;
    *prior = (int32_t)sum;
    return true;
}

bool mr_input_push(MRInputQueue *q, MRInputEvent event) {
    size_t tail = (q->head + q->count) % MR_INPUT_CAPACITY;
    if (q->count && (event.kind == MR_INPUT_HOVER || event.kind == MR_INPUT_WHEEL)) {
        size_t last = (tail + MR_INPUT_CAPACITY - 1) % MR_INPUT_CAPACITY;
        if (event.kind == MR_INPUT_WHEEL) {
            if (merge_wheel(&q->events[last], &event)) return true;
        } else if (q->events[last].kind == MR_INPUT_HOVER) {
            q->events[last] = event;
            return true;
        }
    }
    if (q->count >= MR_INPUT_CAPACITY - MR_INPUT_RESERVED &&
        (event.kind == MR_INPUT_MOVE || event.kind == MR_INPUT_HOVER || event.kind == MR_INPUT_WHEEL))
        return false;
    if (q->count >= MR_INPUT_CAPACITY - 1) {
        /* A stalled transport exhausted even the transition reserve. End
         * all transmitted chords/drags before accepting further input. */
        if (q->count < MR_INPUT_CAPACITY) {
            q->events[tail] = (MRInputEvent){ .kind = MR_INPUT_RELEASE_ALL };
            q->count++;
        }
        return false;
    }
    q->events[tail] = event;
    q->count++;
    return true;
}

bool mr_input_pop(MRInputQueue *q, MRInputEvent *event) {
    if (!q->count) return false;
    *event = q->events[q->head];
    q->head = (q->head + 1) % MR_INPUT_CAPACITY;
    q->count--;
    return true;
}

static size_t state_index(MRClientScancode sc) {
    return (size_t)((sc.extended ? 0x80u : 0x00u) | (sc.scancode & 0x7Fu));
}

void mr_client_input_state_reset(MRClientKeyState *state) {
    if (!state) return;
    memset(state->pressed, 0, sizeof(state->pressed));
}

bool mr_client_input_handle_key(
    MRClientKeyState *state,
    uint16_t macKeyCode,
    bool isDown,
    MRClientSendKeyFn sendFn,
    void *ctx) {
    if (!state || !sendFn) return false;
    MRClientScancode sc = mr_client_input_map_keycode(macKeyCode);
    if (!sc.valid) return false;
    size_t idx = state_index(sc);
    /* A shortcut or focus change may already have released this key.
     * Preserve repeated downs and retries after a failed release. */
    if (!isDown && !state->pressed[idx]) return true;
    if (!sendFn(ctx, sc.scancode, sc.extended, isDown)) return false;
    state->pressed[idx] = isDown ? 1u : 0u;
    return true;
}

size_t mr_client_input_release_all(
    MRClientKeyState *state,
    MRClientSendKeyFn sendFn,
    void *ctx) {
    if (!state) return 0;
    size_t emitted = 0;
    for (size_t idx = 0; idx < 256; idx++) {
        if (state->pressed[idx]) {
            if (sendFn) {
                bool extended = (idx & 0x80u) != 0;
                uint8_t scancode = (uint8_t)(idx & 0x7Fu);
                if (!sendFn(ctx, scancode, extended, false)) continue;
                emitted++;
            }
            state->pressed[idx] = 0u;
        }
    }
    return emitted;
}
