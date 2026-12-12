/* C shims for the Pascal app (compiled by build.sh --c with the
 * IDF-recorded flags).
 *
 * 1) WIFI_INIT_CONFIG_DEFAULT is a 26-field designated initializer that
 *    references extern symbols (g_wifi_osi_funcs, and g_wifi_default_wpa_
 *    crypto_funcs copied by value) - not expressible as a Pascal constant
 *    or blob (pointer members would need link-time relocations). This
 *    shim materializes it once at runtime and hands out the pointer.
 *
 * 2) nvs_flash's C++ objects (nvs_page.cpp) reference exactly three
 *    libstdc++ symbols: operator new[](size, nothrow), operator delete[],
 *    and the std::nothrow object. Instead of linking a whole multilib
 *    libstdc++ into the Pascal image (whole-archive bloat + toolchain
 *    path coupling), provide them here via asm-name aliases forwarding to
 *    malloc/free - allocations then land in the same IDF heap the Pascal
 *    side (idfheap) uses. If a future view pulls real C++ library code
 *    into the closure, replace this with the toolchain libstdc++ link.
 *
 * 3) A non-clickable LVGL touch indicator follows the registered input
 *    device and remains visible briefly after release.
 *
 * 4) Channel utilization meter: promiscuous dwell per 2.4 GHz channel,
 *    airtime accumulation, and per-mille store with TTL. On ESP32-S31
 *    (IDF 6.1.1) promiscuous RX (internal SRAM DMA) runs concurrently with
 *    LVGL PSRAM paints and CO5300 QSPI DMA; UI triggers one-way task-notify
 *    dwell abort + WiFi backoff without blocking the UI thread. */
#include <stdlib.h>
#include <string.h>
#include "esp_wifi.h"
#include "esp_wifi_he_types.h"
#include "esp_timer.h"
#include "esp_log.h"
#include "esp_lv_adapter.h"
#include "lvgl.h"
#include <stdio.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"
#include "esp_heap_caps.h"
#include "nvs.h"
#include "esp_board_manager.h"

_Static_assert(sizeof(nvs_handle_t) == 4 && NVS_READONLY == 0 &&
               NVS_READWRITE == 1 && ESP_ERR_NVS_NOT_FOUND == 0x1102,
               "c_nvs.pas constants must match IDF nvs.h");

_Static_assert(LV_LAYOUT_FLEX == 1 && LV_FLEX_FLOW_ROW == 0x00 &&
               LV_FLEX_FLOW_COLUMN == 0x01 && LV_FLEX_FLOW_ROW_WRAP == 0x04 &&
               LV_FLEX_ALIGN_START == 0 && LV_FLEX_ALIGN_CENTER == 2 &&
               LV_FLEX_ALIGN_SPACE_BETWEEN == 5 && LV_SIZE_CONTENT == 0x3FFFFFFF,
               "uiflex.pas flex constants must match LVGL headers");

/* Line-buffer stdout with a small static buffer so each writeln/ESP_LOG
 * flushes once on '\n' with zero periodic polling task or per-char USB flush. */
void wa_console_init(void)
{
    static char s_stdout_buf[128];
    (void)setvbuf(stdout, s_stdout_buf, _IOLBF, sizeof(s_stdout_buf));
}

int32_t wa_round_s(float v)
{
    int32_t res;
    __asm__ volatile ("fcvt.w.s %0, %1, rmm" : "=r"(res) : "f"(v));
    return res;
}

const wifi_init_config_t *wifi_default_init_config(void)
{
    static wifi_init_config_t cfg;
    static int done;

    if (!done) {
        cfg = (wifi_init_config_t)WIFI_INIT_CONFIG_DEFAULT();
        done = 1;
    }

    return &cfg;
}

/* Stable, IDF-version-independent AP record for Pascal (all 1-byte fields,
 * zero padding, no C bitfields or enum-size assumptions). */
typedef struct {
    uint8_t bssid[6];      /* 0..5   */
    uint8_t ssid[33];      /* 6..38  */
    uint8_t primary;       /* 39     */
    uint8_t second_chan;   /* 40: 0=none, 1=above, 2=below */
    int8_t  rssi;          /* 41     */
    uint8_t width_mhz;     /* 42: 20, 40, 80, 160 */
    uint8_t authmode;      /* 43     */
} wa_ap_record_t;

_Static_assert(sizeof(wa_ap_record_t) == 44, "wa_ap_record_t layout mismatch");

static uint8_t wa_map_width_mhz(wifi_bandwidth_t bw, wifi_second_chan_t sec)
{
    switch (bw) {
    case WIFI_BW20:      return 20;
    case WIFI_BW40:      return 40;
    case WIFI_BW80:
    case WIFI_BW80_BW80: return 80;
    case WIFI_BW160:     return 160;
    default:
        return (sec == WIFI_SECOND_CHAN_ABOVE ||
                sec == WIFI_SECOND_CHAN_BELOW) ? 40 : 20;
    }
}

esp_err_t wa_wifi_scan_start_all(void)
{
    wifi_scan_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.show_hidden = true;
    return esp_wifi_scan_start(&cfg, true);
}

esp_err_t wa_wifi_scan_get_ap_records(uint16_t *num, wa_ap_record_t *out)
{
    if (num == NULL || out == NULL) {
        return ESP_ERR_INVALID_ARG;
    }
    if (*num == 0) {
        return ESP_OK;
    }

    wifi_ap_record_t *tmp = (wifi_ap_record_t *)malloc((size_t)(*num) * sizeof(wifi_ap_record_t));
    if (tmp == NULL) {
        *num = 0;
        return ESP_ERR_NO_MEM;
    }

    esp_err_t err = esp_wifi_scan_get_ap_records(num, tmp);
    if (err == ESP_OK) {
        for (uint16_t i = 0; i < *num; ++i) {
            memcpy(out[i].bssid, tmp[i].bssid, 6);
            memcpy(out[i].ssid, tmp[i].ssid, 33);
            out[i].primary = tmp[i].primary;
            switch (tmp[i].second) {
            case WIFI_SECOND_CHAN_ABOVE: out[i].second_chan = 1; break;
            case WIFI_SECOND_CHAN_BELOW: out[i].second_chan = 2; break;
            default:                     out[i].second_chan = 0; break;
            }
            out[i].rssi = tmp[i].rssi;
            out[i].width_mhz = wa_map_width_mhz(tmp[i].bandwidth, tmp[i].second);
            out[i].authmode = (uint8_t)tmp[i].authmode;
        }
    }
    free(tmp);
    return err;
}

static lv_indev_t *wa_touch_indev;
static lv_obj_t *wa_touch_dot;
static uint32_t wa_touch_last;
static bool wa_touch_seen;

/* One-way lock-free UI activity hint + task notification for WiFi backoff:
 * UI only writes a monotonic deadline on touch and fires xTaskNotifyGive
 * if a promiscuous dwell is in flight (strictly fire-and-forget, never
 * blocks). WiFi scanner aborts in-flight dwells and yields before starting
 * new scans/dwells while the user is interacting. */
#define WA_UI_BACKOFF_HOLD_MS 250u
static volatile uint32_t s_ui_active_until_ms;
static TaskHandle_t volatile s_dwell_task;

int wa_ui_is_active(void)
{
    uint32_t until = s_ui_active_until_ms;
    if (until == 0) {
        return 0;
    }
    uint32_t now_ms = (uint32_t)(esp_timer_get_time() / 1000);
    return ((int32_t)(until - now_ms) > 0) ? 1 : 0;
}

static void wa_co5300_rounder_cb(lv_area_t *area, void *user_data)
{
    (void)user_data;
    /* CO5300 CASET/RASET require 2-pixel alignment (even start, odd end). */
    area->x1 &= ~1;
    area->y1 &= ~1;
    area->x2 |= 1;
    area->y2 |= 1;
}

/* --- Canvas Gesture Recognizer (Swipes, Continuous Drag, Double Tap) --- */
enum {
    WA_GESTURE_NONE        = 0,
    WA_GESTURE_SWIPE_LEFT  = 1,
    WA_GESTURE_SWIPE_RIGHT = 2,
    WA_GESTURE_SWIPE_UP    = 3,
    WA_GESTURE_SWIPE_DOWN  = 4,
    WA_GESTURE_DRAG_BEGIN  = 5,
    WA_GESTURE_DRAG_MOVE   = 6,
    WA_GESTURE_DRAG_END    = 7,
    WA_GESTURE_DOUBLE_TAP  = 8,
};

#define WA_EDGE_X_MARGIN_PX    100
#define WA_SWIPE_MIN_DIST_PX    42
#define WA_DRAG_MIN_DIST_PX     10
#define WA_DRAG_STEP_MIN_PX      4
#define WA_TAP_MAX_DIST_PX      16
#define WA_TAP_MAX_TIME_MS     280
#define WA_DBLTAP_MAX_TIME_MS  400
#define WA_DBLTAP_MAX_DIST_PX   40

typedef void (*wa_gesture_cb_t)(int32_t gtype, int32_t x, int32_t y, int32_t dx, int32_t dy);

static lv_obj_t *s_gesture_obj;
static lv_obj_t *s_shade_scroll;
static int32_t s_shade_handle_y = 440;
static wa_gesture_cb_t s_gesture_cb;
static int32_t s_g_start_x, s_g_start_y;
static int32_t s_g_last_x, s_g_last_y;
static uint32_t s_g_press_ms;
static bool s_g_was_pressed;
static bool s_g_dragging;
static bool s_g_swiped;
static bool s_g_can_close;
static bool s_g_edge_left;
static bool s_g_edge_right;
static int32_t s_g_active_view;
static int32_t s_g_panel_open;
static uint32_t s_g_last_tap_ms;
static int32_t s_g_last_tap_x, s_g_last_tap_y;

uint32_t wa_free_internal_sram(void)
{
    return (uint32_t)heap_caps_get_free_size(MALLOC_CAP_INTERNAL);
}

void wa_gesture_set_state(int32_t active_view, int32_t panel_open)
{
    s_g_active_view = active_view;
    s_g_panel_open = panel_open;
}

void wa_gesture_set_shade(lv_obj_t *scroll_obj, int32_t handle_y_min)
{
    s_shade_scroll = scroll_obj;
    s_shade_handle_y = handle_y_min;
}

static int32_t wa_iabs(int32_t v)
{
    return v < 0 ? -v : v;
}

static void wa_process_touch_gesture(bool pressed, const lv_point_t *pt)
{
    if (s_gesture_cb == NULL) {
        return;
    }

    if (pressed && !s_g_was_pressed) {
        s_g_was_pressed = true;
        s_g_start_x = pt->x;
        s_g_start_y = pt->y;
        s_g_last_x = pt->x;
        s_g_last_y = pt->y;
        s_g_press_ms = lv_tick_get();
        s_g_dragging = false;
        s_g_swiped = false;
        s_g_edge_left = (pt->x < WA_EDGE_X_MARGIN_PX);
        s_g_edge_right = (pt->x >= 480 - WA_EDGE_X_MARGIN_PX);
        /* B2: While shade is open, swipe-up dismisses ONLY from the bottom
         * drag handle pill OR when the scroll area is already at the bottom. */
        s_g_can_close = (s_g_panel_open != 0) &&
                        ((pt->y >= s_shade_handle_y) ||
                         (s_shade_scroll != NULL &&
                          lv_obj_get_scroll_bottom(s_shade_scroll) <= 2));
        return;
    }

    if (pressed && s_g_was_pressed) {
        if (s_g_swiped) {
            return;
        }
        int32_t dx = pt->x - s_g_start_x;
        int32_t dy = pt->y - s_g_start_y;
        int32_t adx = wa_iabs(dx);
        int32_t ady = wa_iabs(dy);
        s_g_last_x = pt->x;
        s_g_last_y = pt->y;

        /* B2 & B3: While shade is open, disable all canvas gestures (edge swipe,
         * horizontal drag, double tap) and only recognize Android-style swipe-up close. */
        if (s_g_panel_open != 0) {
            if (s_g_can_close && dy <= -WA_SWIPE_MIN_DIST_PX &&
                ady * 10 >= adx * 13) {
                s_g_swiped = true;
                s_g_last_tap_ms = 0;
                lv_indev_wait_release(wa_touch_indev);
                s_gesture_cb(WA_GESTURE_SWIPE_UP, pt->x, pt->y, dx, dy);
            }
            return;
        }

        /* 1) Left-edge swipe right -> switch view immediately */
        if (!s_g_dragging && s_g_edge_left && dx >= WA_SWIPE_MIN_DIST_PX &&
            adx * 10 >= ady * 12) {
            s_g_swiped = true;
            s_g_last_tap_ms = 0;
            lv_indev_wait_release(wa_touch_indev);
            s_gesture_cb(WA_GESTURE_SWIPE_RIGHT, pt->x, pt->y, dx, dy);
            return;
        }

        /* 2) Right-edge swipe left -> switch view immediately */
        if (!s_g_dragging && s_g_edge_right && dx <= -WA_SWIPE_MIN_DIST_PX &&
            adx * 10 >= ady * 12) {
            s_g_swiped = true;
            s_g_last_tap_ms = 0;
            lv_indev_wait_release(wa_touch_indev);
            s_gesture_cb(WA_GESTURE_SWIPE_LEFT, pt->x, pt->y, dx, dy);
            return;
        }

        /* 3) Top-to-bottom swipe -> open Android pull-down shade */
        if (!s_g_dragging && s_g_start_y < 180 && dy >= WA_SWIPE_MIN_DIST_PX &&
            ady * 10 >= adx * 13) {
            s_g_swiped = true;
            s_g_last_tap_ms = 0;
            lv_indev_wait_release(wa_touch_indev);
            s_gesture_cb(WA_GESTURE_SWIPE_DOWN, pt->x, pt->y, dx, dy);
            return;
        }

        /* 4) Interior horizontal drag -> scroll channel view */
        if (!s_g_edge_left && !s_g_edge_right && s_g_start_y >= 44) {
            if (!s_g_dragging) {
                if (adx >= WA_DRAG_MIN_DIST_PX && adx * 10 >= ady * 13) {
                    s_g_dragging = true;
                    s_g_last_tap_ms = 0;
                    s_gesture_cb(WA_GESTURE_DRAG_BEGIN, s_g_start_x, s_g_start_y, 0, 0);
                    s_gesture_cb(WA_GESTURE_DRAG_MOVE, pt->x, pt->y, dx, dy);
                }
            } else {
                s_gesture_cb(WA_GESTURE_DRAG_MOVE, pt->x, pt->y, dx, dy);
            }
        }
        return;
    }

    if (!pressed && s_g_was_pressed) {
        s_g_was_pressed = false;
        if (s_g_panel_open != 0 || s_g_swiped) {
            return;
        }
        int32_t dx = s_g_last_x - s_g_start_x;
        int32_t dy = s_g_last_y - s_g_start_y;
        int32_t adx = wa_iabs(dx);
        int32_t ady = wa_iabs(dy);
        uint32_t elapsed = lv_tick_elaps(s_g_press_ms);

        if (s_g_dragging) {
            s_g_dragging = false;
            s_gesture_cb(WA_GESTURE_DRAG_END, s_g_last_x, s_g_last_y, dx, dy);
            return;
        }

        /* Stationary tap on canvas -> check Double Tap */
        if (s_g_start_y >= 44 && elapsed <= WA_TAP_MAX_TIME_MS &&
            adx <= WA_TAP_MAX_DIST_PX && ady <= WA_TAP_MAX_DIST_PX) {
            uint32_t now_ms = lv_tick_get();
            if (s_g_last_tap_ms != 0 &&
                lv_tick_elaps(s_g_last_tap_ms) <= WA_DBLTAP_MAX_TIME_MS &&
                wa_iabs(s_g_last_x - s_g_last_tap_x) <= WA_DBLTAP_MAX_DIST_PX &&
                wa_iabs(s_g_last_y - s_g_last_tap_y) <= WA_DBLTAP_MAX_DIST_PX) {
                s_g_last_tap_ms = 0;
                s_gesture_cb(WA_GESTURE_DOUBLE_TAP, s_g_last_x, s_g_last_y, 0, 0);
            } else {
                s_g_last_tap_ms = now_ms ? now_ms : 1;
                s_g_last_tap_x = s_g_last_x;
                s_g_last_tap_y = s_g_last_y;
            }
        } else {
            s_g_last_tap_ms = 0;
        }
    }
}

static void wa_touch_tick(lv_timer_t *timer)
{
    (void)timer;
    lv_point_t p = {0, 0};
    bool pressed = (lv_indev_get_state(wa_touch_indev) == LV_INDEV_STATE_PRESSED);
    if (pressed) {
        uint32_t until = (uint32_t)(esp_timer_get_time() / 1000) + WA_UI_BACKOFF_HOLD_MS;
        s_ui_active_until_ms = until ? until : 1u;
        __sync_synchronize();
        TaskHandle_t dwell_h = s_dwell_task;
        if (dwell_h != NULL) {
            xTaskNotifyGive(dwell_h);
        }
        lv_indev_get_point(wa_touch_indev, &p);
        lv_obj_set_pos(wa_touch_dot, p.x - 6, p.y - 6);
        lv_obj_set_hidden(wa_touch_dot, false);
        wa_touch_last = lv_tick_get();
        wa_touch_seen = true;
    } else {
        if (wa_touch_seen && lv_tick_elaps(wa_touch_last) >= 500) {
            lv_obj_set_hidden(wa_touch_dot, true);
            wa_touch_seen = false;
        }
    }
    wa_process_touch_gesture(pressed, &p);
}

bool wa_touch_indicator_start(lv_indev_t *indev)
{
    if (indev == NULL) {
        return false;
    }
    wa_touch_indev = indev;
    lv_obj_set_scrollable(lv_screen_active(), false);
    wa_touch_dot = lv_obj_create(lv_layer_top());
    if (wa_touch_dot == NULL) {
        return false;
    }
    lv_obj_set_size(wa_touch_dot, 12, 12);
    lv_obj_set_style_radius(wa_touch_dot, 6, 0);
    lv_obj_set_style_border_width(wa_touch_dot, 2, 0);
    lv_obj_set_style_border_color(wa_touch_dot, lv_color_hex(0xffffff), 0);
    lv_obj_set_style_bg_color(wa_touch_dot, lv_color_hex(0x2d6cdf), 0);
    lv_obj_set_style_pad_all(wa_touch_dot, 0, 0);
    lv_obj_set_scrollable(wa_touch_dot, false);
    lv_obj_set_clickable(wa_touch_dot, false);
    lv_obj_set_hidden(wa_touch_dot, true);
    if (lv_timer_create(wa_touch_tick, 15, NULL) == NULL) {
        lv_obj_delete(wa_touch_dot);
        wa_touch_dot = NULL;
        return false;
    }

    lv_display_t *disp = lv_display_get_default();
    if (disp != NULL) {
        (void)esp_lv_adapter_set_area_rounder_cb(disp, wa_co5300_rounder_cb, NULL);
    }
    return true;
}

void wa_gesture_attach(lv_obj_t *target, wa_gesture_cb_t cb)
{
    if (target == NULL || cb == NULL) {
        return;
    }
    s_gesture_obj = target;
    s_gesture_cb = cb;
    lv_obj_set_scrollable(target, false);
}

/* void* operator new[](unsigned int, std::nothrow_t const&) */
void *wa_operator_new_array_nothrow(unsigned int size, const void *nt)
    __asm("_ZnajRKSt9nothrow_t");
void *wa_operator_new_array_nothrow(unsigned int size, const void *nt)
{
    (void)nt;
    return malloc(size);
}

/* void operator delete[](void*) */
void wa_operator_delete_array(void *p) __asm("_ZdaPv");
void wa_operator_delete_array(void *p)
{
    free(p);
}

/* std::nothrow - an empty const object of size 1 */
const char wa_std_nothrow __asm("_ZSt7nothrow") = 0;

/* =====================================================================
 * Channel utilization meter (C twin of /mnt/storage/wifi_analyzer
 * util_meter + util_store), adapted for S31 MAC v3 rx_ctrl
 * (esp_wifi_rxctrl_t / cur_bb_format + he_siga*).
 *
 * The RX callback stays entirely in C (WiFi driver task: integer math
 * only). Promiscuous RX runs concurrently with LVGL PSRAM paints/DMA.
 * ===================================================================== */

static const char *UTIL_TAG = "wa-util";

#define UTIL_CH_MIN 1
#define UTIL_CH_MAX 13
#define UTIL_NCHAN (UTIL_CH_MAX - UTIL_CH_MIN + 1)
#define UTIL_DWELL_MS 100
#define UTIL_MAX_FRAME_US 20000
#define UTIL_STORE_TTL_MS 10000

static uint16_t s_permille[UTIL_NCHAN];
static uint32_t s_last_ms[UTIL_NCHAN];
static uint32_t s_revision;
static SemaphoreHandle_t s_util_mutex;

static volatile uint8_t g_cur_ch;
static volatile uint32_t g_busy_us;

void wa_util_init(void)
{
    if (s_util_mutex == NULL) {
        s_util_mutex = xSemaphoreCreateMutex();
    }
    memset(s_permille, 0, sizeof(s_permille));
    memset(s_last_ms, 0, sizeof(s_last_ms));
    s_revision = 0;
}

void wa_util_clear(void)
{
    if (s_util_mutex == NULL) {
        return;
    }
    xSemaphoreTake(s_util_mutex, portMAX_DELAY);
    memset(s_permille, 0, sizeof(s_permille));
    memset(s_last_ms, 0, sizeof(s_last_ms));
    ++s_revision;
    xSemaphoreGive(s_util_mutex);
}

static void util_store_set(uint8_t ch, uint16_t permille, uint32_t now_ms)
{
    if (ch < UTIL_CH_MIN || ch > UTIL_CH_MAX || s_util_mutex == NULL) {
        return;
    }
    xSemaphoreTake(s_util_mutex, portMAX_DELAY);
    s_permille[ch - UTIL_CH_MIN] = permille;
    s_last_ms[ch - UTIL_CH_MIN] = now_ms;
    ++s_revision;
    xSemaphoreGive(s_util_mutex);
}

/* Pascal UI: 0..1000, or -1 if never probed / TTL expired. */
int wa_util_channel_pm(int ch)
{
    if (ch < UTIL_CH_MIN || ch > UTIL_CH_MAX || s_util_mutex == NULL) {
        return -1;
    }
    const uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
    xSemaphoreTake(s_util_mutex, portMAX_DELAY);
    const uint32_t last = s_last_ms[ch - UTIL_CH_MIN];
    const uint16_t pm = s_permille[ch - UTIL_CH_MIN];
    xSemaphoreGive(s_util_mutex);
    if (last == 0 || now < last || (now - last) > UTIL_STORE_TTL_MS) {
        return -1;
    }
    return (int)pm;
}

uint32_t wa_util_revision(void)
{
    if (s_util_mutex == NULL) {
        return 0;
    }
    xSemaphoreTake(s_util_mutex, portMAX_DELAY);
    const uint32_t rev = s_revision;
    xSemaphoreGive(s_util_mutex);
    return rev;
}

/* Airtime from S31 rx_ctrl: same model as the discarded Pascal
 * FrameAirtimeUs (preamble + sig_len*8/rate), with HT MCS from he_siga1. */
static uint32_t frame_airtime_us(const wifi_pkt_rx_ctrl_t *c)
{
    uint32_t mbps_x10 = 0;
    uint32_t pre = 20;
    const unsigned fmt = c->cur_bb_format;
    const unsigned rate = c->rate;
    const unsigned sig_len = c->sig_len;

    if (sig_len == 0) {
        return 0;
    }

    if (fmt == RX_BB_FORMAT_11B) {
        switch (rate) {
        case 0: mbps_x10 = 10; pre = 192; break; /* long 1M */
        case 1: mbps_x10 = 20; pre = 192; break;
        case 2: mbps_x10 = 55; pre = 192; break;
        case 3: mbps_x10 = 110; pre = 192; break;
        case 5: mbps_x10 = 20; pre = 96; break; /* short */
        case 6: mbps_x10 = 55; pre = 96; break;
        case 7: mbps_x10 = 110; pre = 96; break;
        default: return 0;
        }
    } else if (fmt == RX_BB_FORMAT_11G) {
        switch (rate) {
        case 8:  mbps_x10 = 480; break;
        case 9:  mbps_x10 = 240; break;
        case 10: mbps_x10 = 120; break;
        case 11: mbps_x10 = 60; break;
        case 12: mbps_x10 = 540; break;
        case 13: mbps_x10 = 360; break;
        case 14: mbps_x10 = 180; break;
        case 15: mbps_x10 = 90; break;
        default: return 0;
        }
        pre = 20;
    } else if (fmt == RX_BB_FORMAT_HT) {
        unsigned mcs = c->he_siga1 & 0x7Fu;
        unsigned cwb = (c->he_siga1 >> 7) & 1u;
        unsigned sgi = (c->he_siga2 >> 7) & 1u; /* HT-SIG2 Short GI */
        static const uint16_t ht20[8] = {65, 130, 195, 260, 390, 520, 585, 650};
        mbps_x10 = ht20[mcs % 8];
        mbps_x10 *= (1u + mcs / 8u);
        if (cwb) {
            mbps_x10 = mbps_x10 * 207 / 100;
        }
        if (sgi) {
            mbps_x10 = mbps_x10 * 10 / 9;
        }
        pre = 26;
    } else {
        /* VHT/HE: nominal MCS7 20 MHz; SIG encoding not fully documented */
        mbps_x10 = 650;
        pre = 60;
    }

    if (mbps_x10 == 0) {
        return 0;
    }
    uint32_t air = pre + (uint32_t)sig_len * 80u / mbps_x10;
    return air > UTIL_MAX_FRAME_US ? UTIL_MAX_FRAME_US : air;
}

static void util_rx_cb(void *buf, wifi_promiscuous_pkt_type_t type)
{
    (void)type;
    const wifi_promiscuous_pkt_t *pkt = (const wifi_promiscuous_pkt_t *)buf;
    const wifi_pkt_rx_ctrl_t *c = &pkt->rx_ctrl;

    if (c->channel != g_cur_ch) {
        return;
    }
    if (c->sig_len < 16) {
        return;
    }
    g_busy_us += frame_airtime_us(c);
}

/* Prepare sniffer once; Pascal then calls wa_util_dwell_channel per ch. */
void wa_util_sweep_begin(void)
{
    const wifi_promiscuous_filter_t filt = {
        .filter_mask = WIFI_PROMIS_FILTER_MASK_MGMT | WIFI_PROMIS_FILTER_MASK_DATA |
                       WIFI_PROMIS_FILTER_MASK_CTRL,
    };
    esp_wifi_set_promiscuous_filter(&filt);
    esp_wifi_set_promiscuous_rx_cb(util_rx_cb);
    g_cur_ch = 0;
}

/* One channel: interruptible promiscuous dwell → sniff off → store per-mille.
 * Returns 1 on completed dwell, 0 if aborted by UI touch (caller backs off
 * and retries ch), or -1 on error. */
int wa_util_dwell_channel(int ch)
{
    if (ch < UTIL_CH_MIN || ch > UTIL_CH_MAX) {
        return -1;
    }
    if (wa_ui_is_active()) {
        return 0;
    }

    (void)ulTaskNotifyTake(pdTRUE, 0);
    s_dwell_task = xTaskGetCurrentTaskHandle();
    __sync_synchronize();
    if (wa_ui_is_active()) {
        s_dwell_task = NULL;
        return 0;
    }

    g_busy_us = 0;
    g_cur_ch = (uint8_t)ch;
    esp_wifi_set_channel((uint8_t)ch, WIFI_SECOND_CHAN_NONE);

    esp_err_t err = esp_wifi_set_promiscuous(true);
    if (err != ESP_OK) {
        ESP_LOGE(UTIL_TAG, "promiscuous enable ch%d: %s", ch, esp_err_to_name(err));
        s_dwell_task = NULL;
        g_cur_ch = 0;
        return -1;
    }

    int64_t t_start = esp_timer_get_time();
    uint32_t notified = ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(UTIL_DWELL_MS));
    s_dwell_task = NULL;
    __sync_synchronize();

    int64_t elapsed_us = esp_timer_get_time() - t_start;
    uint32_t busy = g_busy_us;

    g_cur_ch = 0;
    esp_wifi_set_promiscuous(false);

    if (notified > 0 || wa_ui_is_active()) {
        ESP_LOGI(UTIL_TAG, "dwell ch%d aborted by UI after %u us",
                 ch, (unsigned)elapsed_us);
        return 0;
    }

    if (busy > UTIL_DWELL_MS * 1000u) {
        busy = UTIL_DWELL_MS * 1000u;
    }
    uint16_t permille = (uint16_t)(busy * 1000u / (UTIL_DWELL_MS * 1000u));
    util_store_set((uint8_t)ch, permille, (uint32_t)(esp_timer_get_time() / 1000));
    return 1;
}

void wa_util_sweep_end(void)
{
    g_cur_ch = 0;
    esp_wifi_set_promiscuous(false);
    esp_wifi_set_channel(1, WIFI_SECOND_CHAN_NONE);
    vTaskDelay(pdMS_TO_TICKS(10));

    ESP_LOGI(UTIL_TAG,
             "sweep pm = %d %d %d %d %d %d %d %d %d %d %d %d %d",
             wa_util_channel_pm(1), wa_util_channel_pm(2), wa_util_channel_pm(3),
             wa_util_channel_pm(4), wa_util_channel_pm(5), wa_util_channel_pm(6),
             wa_util_channel_pm(7), wa_util_channel_pm(8), wa_util_channel_pm(9),
             wa_util_channel_pm(10), wa_util_channel_pm(11), wa_util_channel_pm(12),
             wa_util_channel_pm(13));
}
