// MicroPad — firmware for the Work Louder Creator Micro (QMK, keymap "micropad")
// SPDX-License-Identifier: GPL-2.0-or-later
//
// Two modes:
//  - "host": the MicroPad app on the Mac is connected. The pad sends no keycodes, only
//    raw events (key N down / up, encoder N +/-) over Raw HID.
//    The app decides the key colors.
//  - "standalone": if the app hasn't answered for 3 seconds, the pad behaves
//    like a normal keyboard with the keymap below.
//
// Protocol (32-byte packets):
//  Pad -> Mac
//    0x01 key      [1]=index 0-15 (row*4+col)  [2]=1 down / 0 up
//    0x02 encoder  [1]=index 0-1               [2]=1 clockwise / 0 counter-clockwise
//    0x03 hello    [1]=protocol version
//  Mac -> Pad
//    0x10 ping           (heartbeat, the pad answers with hello)
//    0x11 release        (the app is quitting: go standalone right away)
//    0x12 sleep          (the Mac is going to sleep: all LEDs off; the pad becomes a small lamp)
//    0x13 wake           (the Mac woke up: LEDs back on)
//    0x20 key colors     [1]=first index [2]=count (max 9) then r,g,b per key
//    0x21 fill           [1..3]=r,g,b for all keys
//    0x22 flash          [1..3]=r,g,b [4]=times (0 = until a key is pressed) [5]=phase length in 10 ms
//    0x23 brightness     [1]=0-255
//    0x24 indicators     [1]=bitmask of the 3 small LEDs
//    0x25 underglow      [1..3]=r,g,b
//    0x26 edge LEDs      start, count, then count × (r, g, b): one color per edge LED

#include QMK_KEYBOARD_H
#include "raw_hid.h"
#include <string.h>

#ifndef RAW_EPSIZE
#    define RAW_EPSIZE 32
#endif

#define MP_PROTOCOL_VERSION 1
#define MP_HOST_TIMEOUT_MS 3000
#define MP_MAX_BRIGHTNESS 150 // same limit as the stock firmware (USB power budget)

enum mp_packets {
    MP_EVT_KEY        = 0x01,
    MP_EVT_ENCODER    = 0x02,
    MP_EVT_HELLO      = 0x03,
    MP_CMD_PING       = 0x10,
    MP_CMD_RELEASE    = 0x11,
    MP_CMD_SLEEP      = 0x12,
    MP_CMD_WAKE       = 0x13,
    MP_CMD_KEY_COLORS = 0x20,
    MP_CMD_FILL       = 0x21,
    MP_CMD_FLASH      = 0x22,
    MP_CMD_BRIGHTNESS = 0x23,
    MP_CMD_INDICATORS = 0x24,
    MP_CMD_UNDERGLOW  = 0x25,
    MP_CMD_EDGE_LEDS  = 0x26,
};

enum layers { _BASE, _FN };

// Keymap used only in standalone mode (app not running). Generic Mac shortcuts.
// Holding the bottom-left corner key opens the FN layer,
// which has QK_BOOT to enter the bootloader without unplugging.
const uint16_t PROGMEM keymaps[][MATRIX_ROWS][MATRIX_COLS] = {
    [_BASE] = LAYOUT(
        KC_MPLY,  G(KC_Z),  LSG(KC_Z), KC_MUTE,
        G(KC_C),  G(KC_V),  G(KC_X),   G(KC_A),
        G(KC_S),  G(KC_F),  G(KC_T),   G(KC_W),
        MO(_FN),  LSG(KC_4), G(KC_SPC), KC_ENT
    ),
    [_FN] = LAYOUT(
        QK_BOOT,  RM_TOGG,  RM_NEXT,   _______,
        RM_VALD,  RM_VALU,  RM_HUED,   RM_HUEU,
        _______,  _______,  _______,   _______,
        _______,  _______,  _______,   _______
    ),
};

// ---------------------------------------------------------------------------
// State

static bool     host_active    = false;
static uint32_t host_last_seen = 0;
static uint8_t  key_rgb[MATRIX_ROWS * MATRIX_COLS][3];
static uint8_t  brightness     = MP_MAX_BRIGHTNESS;
static uint16_t pressed_mask   = 0;

static uint8_t  flash_rgb[3];
static uint8_t  flash_phases   = 0;     // even = on, odd = off
static bool     flash_sticky   = false; // flash until a key is pressed
static uint16_t flash_period   = 250;
static uint32_t flash_timer    = 0;

static uint8_t scale(uint8_t v) {
    return (uint16_t)v * brightness / 255;
}

static void send_packet(uint8_t a, uint8_t b, uint8_t c) {
    uint8_t buf[RAW_EPSIZE];
    memset(buf, 0, sizeof(buf));
    buf[0] = a;
    buf[1] = b;
    buf[2] = c;
    raw_hid_send(buf, RAW_EPSIZE);
}

static void set_indicators(uint8_t mask) {
    work_louder_micro_led_1_set((mask & 1) ? 64 : 0);
    work_louder_micro_led_2_set((mask & 2) ? 64 : 0);
    work_louder_micro_led_3_set((mask & 4) ? 64 : 0);
}

// Mac asleep: every LED stays off, even after the host timeout, until the Mac wakes.
// Meanwhile the pad is a small lamp: any key turns it on/off, the right knob changes
// the color (white first, then around the color wheel), the left knob the brightness.
static bool    dark      = false;
static bool    lamp      = false;
static uint8_t lamp_step = 0;  // 0 = white, 1..16 = colors around the wheel
static uint8_t lamp_val  = 90; // LED value, up to MP_MAX_BRIGHTNESS

// Party mode (right knob click): every key gets its own color, all drifting round the wheel.
static bool     party       = false;
static uint8_t  party_speed = 3;    // 1..8, right knob in party mode
static uint16_t party_phase = 0;    // 0..1535 = full wheel
static uint16_t party_timer = 0;

static void wheel(uint16_t h, uint8_t v, uint8_t *r, uint8_t *g, uint8_t *b) {
    uint8_t up   = (uint16_t)v * (h % 256) / 255;
    uint8_t down = v - up;
    switch (h / 256) {
        case 0:  *r = v;    *g = up;   *b = 0;    break;
        case 1:  *r = down; *g = v;    *b = 0;    break;
        case 2:  *r = 0;    *g = v;    *b = up;   break;
        case 3:  *r = 0;    *g = down; *b = v;    break;
        case 4:  *r = up;   *g = 0;    *b = v;    break;
        default: *r = v;    *g = 0;    *b = down; break;
    }
}

static void lamp_color(uint8_t *r, uint8_t *g, uint8_t *b) {
    if (lamp_step == 0) {
        *r = *g = *b = lamp_val;
        return;
    }
    wheel((uint16_t)(lamp_step - 1) * 96, lamp_val, r, g, b);
}

static void lamp_draw_keys(void) {
    uint8_t r = 0, g = 0, b = 0;
    if (lamp && party) {
        for (uint8_t i = 0; i < RGB_MATRIX_LED_COUNT; i++) {
            wheel((party_phase + i * 192) % 1536, lamp_val, &r, &g, &b);
            rgb_matrix_set_color(i, r, g, b);
        }
        return;
    }
    if (lamp) lamp_color(&r, &g, &b);
    rgb_matrix_set_color_all(r, g, b);
}

static void lamp_draw_edge(void) {
#ifdef RGBLIGHT_ENABLE
    if (!lamp) return;
    uint8_t r, g, b;
    if (party) {
        wheel((party_phase + 768) % 1536, lamp_val, &r, &g, &b);
    } else {
        lamp_color(&r, &g, &b);
    }
    rgblight_setrgb(r, g, b);
#endif
}

// In deep sleep (USB suspended) the normal light task is paused: push the keys directly.
static void lamp_flush_if_suspended(void) {
    if (rgb_matrix_get_suspend_state()) {
        lamp_draw_keys();
        rgb_matrix_update_pwm_buffers();
    }
}

static void lamp_show(void) {
#ifdef RGBLIGHT_ENABLE
    if (lamp) {
        rgblight_enable_noeeprom();
        rgblight_mode_noeeprom(RGBLIGHT_MODE_STATIC_LIGHT);
    } else {
        rgblight_disable_noeeprom();
    }
#endif
    lamp_draw_edge();
    lamp_flush_if_suspended();
}

static void party_tick(void) {
    party_phase = (party_phase + party_speed * 4) % 1536;
    lamp_draw_edge();
    lamp_flush_if_suspended();
}

// A key pressed while the Mac sleeps. Right knob click: party mode on/off; any other key: lamp on/off.
static void lamp_key(uint8_t k) {
    if (k == 3) {
        if (!lamp) {
            lamp  = true;
            party = true;
        } else {
            party = !party;
        }
    } else {
        lamp = !lamp;
    }
    lamp_show();
}

static void go_dark(void) {
    dark         = true;
    lamp         = false;
    pressed_mask = 0;
    flash_phases = 0;
    flash_sticky = false;
    set_indicators(0);
    lamp_show();
}

static void wake_up(void) {
    if (!dark) return;
    dark = false;
    lamp = false;
#ifdef RGBLIGHT_ENABLE
    rgblight_enable_noeeprom();
    if (!host_active) rgblight_reload_from_eeprom();
#endif
}

static void enter_host_mode(void) {
    host_active = true;
    clear_keyboard();
    layer_clear();
    rgb_matrix_enable_noeeprom();
}

static void leave_host_mode(void) {
    host_active  = false;
    flash_phases = 0;
    flash_sticky = false;
    set_indicators(0);
#ifdef RGBLIGHT_ENABLE
    if (!dark) rgblight_reload_from_eeprom();
#endif
}

// ---------------------------------------------------------------------------
// Raw HID from the Mac

void raw_hid_receive(uint8_t *data, uint8_t length) {
    host_last_seen = timer_read32();

    if (data[0] == MP_CMD_RELEASE) {
        if (host_active) leave_host_mode();
        return;
    }
    if (data[0] == MP_CMD_SLEEP) {
        go_dark();
        return;
    }
    if (data[0] == MP_CMD_WAKE) {
        wake_up();
        return;
    }
    if (!host_active) enter_host_mode();

    switch (data[0]) {
        case MP_CMD_PING:
            send_packet(MP_EVT_HELLO, MP_PROTOCOL_VERSION, 0);
            break;

        case MP_CMD_KEY_COLORS: {
            uint8_t start = data[1];
            uint8_t count = data[2];
            if (count > 9) count = 9;
            for (uint8_t i = 0; i < count; i++) {
                uint8_t k = start + i;
                if (k >= MATRIX_ROWS * MATRIX_COLS) break;
                key_rgb[k][0] = data[3 + i * 3];
                key_rgb[k][1] = data[4 + i * 3];
                key_rgb[k][2] = data[5 + i * 3];
            }
            break;
        }

        case MP_CMD_FILL:
            for (uint8_t k = 0; k < MATRIX_ROWS * MATRIX_COLS; k++) {
                key_rgb[k][0] = data[1];
                key_rgb[k][1] = data[2];
                key_rgb[k][2] = data[3];
            }
            break;

        case MP_CMD_FLASH:
            flash_rgb[0] = data[1];
            flash_rgb[1] = data[2];
            flash_rgb[2] = data[3];
            flash_sticky = (data[4] == 0);
            flash_phases = flash_sticky ? 254 : (uint8_t)(data[4] > 100 ? 200 : data[4] * 2);
            flash_period = data[5] ? (uint16_t)data[5] * 10 : 250;
            flash_timer  = timer_read32();
            break;

        case MP_CMD_BRIGHTNESS:
            brightness = data[1] > MP_MAX_BRIGHTNESS ? MP_MAX_BRIGHTNESS : data[1];
            break;

        case MP_CMD_INDICATORS:
            set_indicators(data[1]);
            break;

#ifdef RGBLIGHT_ENABLE
        case MP_CMD_UNDERGLOW:
            rgblight_mode_noeeprom(RGBLIGHT_MODE_STATIC_LIGHT);
            rgblight_setrgb(scale(data[1]), scale(data[2]), scale(data[3]));
            break;

        case MP_CMD_EDGE_LEDS: { // e.g. alert color on the top half, app color on the bottom
            if (dark) break;
            if (rgblight_get_mode() != RGBLIGHT_MODE_STATIC_LIGHT) rgblight_mode_noeeprom(RGBLIGHT_MODE_STATIC_LIGHT);
            uint8_t count = data[2] > 9 ? 9 : data[2];
            for (uint8_t i = 0; i < count; i++) {
                rgblight_setrgb_at(scale(data[3 + i * 3]), scale(data[4 + i * 3]), scale(data[5 + i * 3]), data[1] + i);
            }
            break;
        }
#endif
    }
}

void housekeeping_task_user(void) {
    if (host_active && timer_elapsed32(host_last_seen) > MP_HOST_TIMEOUT_MS) {
        leave_host_mode();
    }
}

// ---------------------------------------------------------------------------
// Keys and encoders

bool process_record_user(uint16_t keycode, keyrecord_t *record) {
    // Mac asleep: keys only switch the lamp on/off; nothing reaches the Mac.
    if (dark) {
        if (record->event.pressed) lamp_key(record->event.key.row * MATRIX_COLS + record->event.key.col);
        return false;
    }
    if (!host_active) return true;

    uint8_t k = record->event.key.row * MATRIX_COLS + record->event.key.col;
    if (k >= MATRIX_ROWS * MATRIX_COLS) return false;

    if (record->event.pressed) {
        pressed_mask |= ((uint16_t)1 << k);
        if (flash_sticky) {
            flash_sticky = false;
            flash_phases = 0;
        }
    } else {
        pressed_mask &= ~((uint16_t)1 << k);
    }
    send_packet(MP_EVT_KEY, k, record->event.pressed ? 1 : 0);
    return false; // in host mode the Mac decides what to do
}

bool encoder_update_user(uint8_t index, bool clockwise) {
    if (dark) {
        if (!lamp) {
            lamp = true;
        } else if (index == 1 && party) { // right knob in party mode: speed
            if (clockwise && party_speed < 8) party_speed++;
            if (!clockwise && party_speed > 1) party_speed--;
        } else if (index == 1) { // right knob: color
            lamp_step = clockwise ? (lamp_step + 1) % 17 : (lamp_step + 16) % 17;
        } else if (clockwise) {  // left knob: brightness
            lamp_val = lamp_val + 15 > MP_MAX_BRIGHTNESS ? MP_MAX_BRIGHTNESS : lamp_val + 15;
        } else {
            lamp_val = lamp_val > 30 ? lamp_val - 15 : 15;
        }
        lamp_show();
        return false;
    }
    if (host_active) {
        send_packet(MP_EVT_ENCODER, index, clockwise ? 1 : 0);
        return false;
    }
    return true; // standalone mode: volume (left) and scroll (right)
}

// ---------------------------------------------------------------------------
// Lights

bool rgb_matrix_indicators_user(void) {
    if (dark) {
        if (lamp && party && timer_elapsed(party_timer) >= 20) {
            party_timer = timer_read();
            party_tick();
        }
        lamp_draw_keys();
        return false;
    }
    if (flash_phases > 0) {
        if (timer_elapsed32(flash_timer) >= flash_period) {
            flash_timer = timer_read32();
            flash_phases--;
            if (flash_phases == 0 && flash_sticky) flash_phases = 254;
        }
        if (flash_phases > 0 && (flash_phases % 2) == 0) {
            rgb_matrix_set_color_all(scale(flash_rgb[0]), scale(flash_rgb[1]), scale(flash_rgb[2]));
            return false;
        }
        if (flash_phases > 0) {
            rgb_matrix_set_color_all(0, 0, 0);
            return false;
        }
    }

    if (!host_active) return true;

    for (uint8_t row = 0; row < MATRIX_ROWS; row++) {
        for (uint8_t col = 0; col < MATRIX_COLS; col++) {
            uint8_t led = g_led_config.matrix_co[row][col];
            if (led == NO_LED) continue;
            uint8_t k = row * MATRIX_COLS + col;
            if (pressed_mask & ((uint16_t)1 << k)) {
                rgb_matrix_set_color(led, brightness, brightness, brightness);
            } else {
                rgb_matrix_set_color(led, scale(key_rgb[k][0]), scale(key_rgb[k][1]), scale(key_rgb[k][2]));
            }
        }
    }
    return false;
}

layer_state_t layer_state_set_user(layer_state_t state) {
    if (!host_active) set_indicators(layer_state_cmp(state, _FN) ? 1 : 0);
    return state;
}

// ---------------------------------------------------------------------------
// Deep sleep (lid closed: the Mac suspends USB). QMK normally just waits here and
// wakes the Mac on any key. While the app has put the pad in dark mode we keep the
// lamp working instead, and the keys do not wake the Mac.

extern bool USB_Device_RemoteWakeupEnabled; // LUFA

void suspend_power_down_user(void) {
    if (!dark) return;
    USB_Device_RemoteWakeupEnabled = false;

    static uint16_t was_down = 0;
    matrix_scan();
    uint16_t down = 0;
    for (uint8_t row = 0; row < MATRIX_ROWS; row++) down |= (uint16_t)matrix_get_row(row) << (row * MATRIX_COLS);
    uint16_t pressed = down & ~was_down;
    was_down = down;
    for (uint8_t k = 0; pressed; k++, pressed >>= 1) {
        if (pressed & 1) {
            lamp_key(k);
            break;
        }
    }

    encoder_task(); // knobs: color/speed and brightness (see encoder_update_user)
    if (lamp && party) party_tick(); // one step per suspend loop (~16 ms)
}
