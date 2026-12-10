# Implementation Tasks & Test Plan

Source of truth: `DESIGN.md` (sections 4.2, 4.4, 4.5, 4.6, 5, 8, 9, 10).  
Work in strict order; each task must be implemented, built, tested, and verified (including a cumulative **Regression Gate** covering all prior deliveries) before moving to the next. Record measured numbers and board test results in `AGENTS.md`.

### Baseline Regression Checklist (applies to every task)
- **Build:** `esp-units.pas/scripts/build.sh` compiles `src/wifi_analyzer.bin` with **0 C compiler warnings**.
- **Console & baseline hardware:** Line-buffered stdout (`wa_console_init`) prints clean `WIFI-SCAN:` and `BAT:` lines; battery gauge (`bq27220`) updates; 20/40 MHz AP scan counts (`20M:` / `40M:`) and 13-channel utilization sweeps run without hangs or resets.
- **Views:** `CH` view (2.4 GHz curves + 40 MHz offset centers + channel util heat bands), `HIST` view (colored AP history lines), and 5 GHz demo view all render cleanly; touch dot tracks finger without stutter.

---

## Task 1: One-Way In-Flight Dwell Abort (`xTaskNotifyGive` / `ulTaskNotifyTake`)

**Goal:** Interrupt an in-flight 100 ms promiscuous channel dwell within <1 ms on touch while keeping the UI thread 100% non-blocking (`DESIGN.md` 4.6).

**Changes:**
- `src/wifi_cfg_shim.c`:
  - Track active dwell task handle (`static volatile TaskHandle_t s_dwell_task`).
  - In `wa_touch_tick()` on touch press: keep updating `s_ui_active_until_ms` (`WA_UI_BACKOFF_HOLD_MS = 250 ms`) and call `xTaskNotifyGive(h)` when `h = s_dwell_task != NULL` (fire-and-forget, zero blocking).
  - In `wa_util_dwell_channel(ch)`: record `s_dwell_task = xTaskGetCurrentTaskHandle()`, clear stale notifications (`ulTaskNotifyTake(pdTRUE, 0)`), enable promiscuous RX, wait with `ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(UTIL_DWELL_MS))`, clear `s_dwell_task = NULL`, disable promiscuous RX. If notified (`> 0`), discard partial sample and return `0`; otherwise store permille and return `1`.
- `src/scanner.pas`:
  - In the channel sweep loop, when `dwell_res = 0` (aborted by UI), call `WaitUiBackoff(1500)` and retry the same channel `ch` instead of advancing.

**Test & Verification Plan:**
1. **Build:** Compile `src/wifi_analyzer.bin` with zero C warnings.
2. **Board — idle sweep:** Flash to Mosaico (`/dev/cu.usbmodem113301`) and leave untouched for 3 full cycles; verify all 13 channels complete (`sweep pm = ...`) with zero false aborts.
3. **Board — touch interrupt & backoff:** Touch and drag continuously across the chart during a sweep; verify via serial log that the active dwell aborts immediately (`< 5 ms`), partial sample is discarded, WiFi stays backed off while touching + 250 ms after release, then retries the aborted channel and finishes the sweep with zero UI stutter or freeze.
4. **Regression Gate:** Run Baseline Regression Checklist (20/40 MHz scan, `CH` / `HIST` / 5 GHz views, touch drag/swipe/double-tap, battery readout, line-buffered console).

---

## Task 2: Move `wa_util_band_rgb` from C to Pure Integer Pascal

**Goal:** Eliminate the last non-driver LVGL call from `src/wifi_cfg_shim.c` (`DESIGN.md` §9, §10 H3).

**Changes:**
- `src/chartsmodel.pas`: Implement pure-integer `UtilBandRgb(permille: LongInt): LongWord` replicating LVGL's `lv_color_hsv_to_rgb(h, 85, v)` integer algorithm, and replace the 3 calls to `wa_util_band_rgb` (`DrawChannelView` ×2, `PatchChannelUtilColumn` ×1).
- `src/wifi_cfg_shim.c`: Delete `wa_util_band_rgb` and update the file header comment.

**Test & Verification Plan:**
1. **Host differential test (required):** Compile a temporary host harness linking C (`lv_color_hsv_to_rgb` / `wa_util_band_rgb`) and Pascal (`UtilBandRgb`), compare all `1001` values `0..1000` plus out-of-range inputs (`-10`, `-1`, `1001`, `5000`); require **100% bit-exact RGB equality**.
2. **Board smoke test:** Build and flash to Mosaico; confirm 2.4 GHz channel background utilization bands render with identical color gradient during full redraws and single-column patches.
3. **Regression Gate:** Run Baseline Regression Checklist + re-verify **Task 1** (in-flight dwell abort on touch + backoff + 13-channel sweep completion).

---

## Task 3: APStore Read-Side Filter Model, `APStoreCopyAll`, and Atomic Total Count

**Goal:** Implement the AP filter view and view-scoped top-3 coloring strictly inside `apstore.pas` without altering `TAPEntry` or `scanner.pas` (`DESIGN.md` 4.4, §10 F1–F4).

**Changes:**
- `src/apstore.pas`:
  - Define `TRssiFloor = (rfOff, rf50, rf60, rf70)`, `TApFilter = record ssids: array of string; bssids: array of TBssid; rssi_floor: TRssiFloor; end;`, and `AP_FILTER_MAX_ITEMS = 64`.
  - Add deep-copy helpers and `APStoreSetFilter(const f: TApFilter)` / `APStoreGetFilter(out f: TApFilter)` protected by the existing mutex; enforce invariant (`Length(ssids) = 0` or `Length(bssids) = 0`, counts `<= 64`, deduplicated keys); bump `revision` only when the filter actually changes.
  - Update `APStoreCopySorted(out out_entries: TAPEntries; out total_count: integer): integer` to evaluate the active filter and return both the filtered strongest-first snapshot and `total_count` atomically under one mutex acquisition (F1).
  - Add `APStoreCopyAll(out out_entries: TAPEntries): integer` returning all entries strongest-first regardless of filter (for menu candidates only).
  - Update `APStoreAssignColors` to promote top-3 uncolored APs (`>= -80 dBm`) **within the filtered view**; hidden colored APs retain their slots until evicted (D).
  - Ensure hidden SSID matching uses exact empty string `""` (never display strings, F4).
- Update existing callers of `APStoreCopySorted` (`src/appui.pas`) for the new `total_count` parameter.

**Test & Verification Plan:**
1. **Host FPC unit test suite (required):** Test all cases in one automated macOS `fpc` test binary:
   - Empty filter (`rfOff`, empty lists) matches pre-filter behavior identically.
   - SSID multi-select matches all BSSIDs sharing any selected SSID; empty string `""` matches hidden SSIDs only and does **not** match literal `"<Hidden>"`.
   - BSSID multi-select matches exact MACs only.
   - Signal floor (`-50`, `-60`, `-70` dBm) works standalone and intersected with SSID or BSSID list.
   - Invariant rejection/handling if both `ssids` and `bssids` are non-empty or exceed 64 items.
   - Deep-copy isolation: mutating caller arrays after `APStoreSetFilter` / `APStoreGetFilter` does not affect APStore.
   - `APStoreCopySorted` returns accurate `visible` count and `total_count` atomically; `APStoreCopyAll` ignores filter.
   - `revision` increments on filter change, stays unchanged on identical re-submission.
   - View-scoped coloring: top-3 of filtered view claim lowest free slots; hidden colored APs retain slots across filter switches and release slots on 2-miss eviction or `APStoreClear`.
2. **Firmware build check:** Cross-compile `src/wifi_analyzer.bin` cleanly.
3. **Regression Gate:** Re-run **Task 2** host HSV equivalence test (`0..1000`) + existing 20/40 MHz `apstore`/`chartsmodel` host checks; flash to Mosaico and verify Baseline Regression Checklist (`CH` + `HIST` + 5 GHz views render identically under default unfiltered state) + **Task 1** touch dwell abort.

---

## Task 4: NVS Binding (`c_nvs.pas`) and Filter Persistence (`filterstore.pas`)

**Goal:** Persist `TApFilter` as a versioned binary blob in NVS with corruption-safe loading before scan #1 (`DESIGN.md` 4.4 Persistence, §10 A & F3).

**Changes:**
- `src/c_nvs.pas`: Thin ESP-IDF C ABI declarations (`nvs_open`, `nvs_get_blob`, `nvs_set_blob`, `nvs_erase_key`, `nvs_commit`, `nvs_close`, `NVS_READONLY`, `NVS_READWRITE`, `ESP_ERR_NVS_NOT_FOUND`).
- `src/filterstore.pas`:
  - Version-1 little-endian binary codec (`u16 version=1`, `u8 rssi_floor`, `u16 ssid_count`, `u8 len + bytes`, `u16 bssid_count`, `6B × count`).
  - Strict decoder validation: version == 1, valid `TRssiFloor`, `ssid_count <= 64`, `bssid_count <= 64`, each SSID len `<= 32`, exact remaining-byte bounds, mutual exclusion (`ssid_count = 0` or `bssid_count = 0`); any failure logs once and falls back to empty filter.
  - Public API (sole UI entry point): `FilterStoreLoad`, `FilterStoreApply(const f: TApFilter)` (updates APStore, skips NVS write if unchanged, logs on NVS failure while keeping RAM filter active), `FilterStoreClear` (submits empty filter to APStore, erases NVS key + commits).
- `src/wifi_analyzer.pas`: Call `FilterStoreLoad` strictly **after `ScannerInit`** (NVS initialized) and **before `ScannerStart`** (before scan #1 assigns colors).

**Test & Verification Plan:**
1. **Host FPC unit tests (required):**
   - Encode/decode round-trips: empty filter, SSID list (including `""` hidden SSID and 32-byte max SSID), BSSID list, combined with each `TRssiFloor`.
   - Corrupt/fuzz rejection: wrong version (`0`, `2`), invalid `rssi_floor` (`4`), truncated header/body, trailing garbage bytes, SSID len `33`, `ssid_count = 65`, `bssid_count = 65`, both `ssid_count > 0` and `bssid_count > 0` → all safely return empty filter.
   - No-op equality detection (`FilterEqual`) skips redundant NVS writes.
2. **Board NVS persistence & timing test (Mosaico):**
   - Build + flash; apply a filter via temporary debug trigger or early UI hook, hard-reset board, verify serial log confirms `FilterStoreLoad` restored the filter **before** `WIFI-SCAN: I scan:` and filtered view APs claim colors 0..2 on scan #1.
   - Trigger `FilterStoreClear`, hard-reset, verify clean unfiltered boot.
   - Measure and log in `AGENTS.md`: single `FilterStoreApply` wall-clock time (ms) during active `esp_wifi_scan_start`, and across **≥30 consecutive alternating saves** (forcing ≥1 NVS 4 KiB page erase) to verify no WiFi or display anomaly.
3. **Regression Gate:** Re-run **Task 2** + **Task 3** host unit test suites; verify Baseline Regression Checklist on Mosaico (unfiltered boot, 20/40 MHz scans, `CH`/`HIST`/5 GHz views, battery, **Task 1** touch dwell abort) after flashing with segmented write-flash (`0x8000` + `0x10000`, confirming NVS partition survives firmware re-flash).

---

## Task 5: Pascal LVGL Flex Layout Unit (`uiflex.pas`) + C Compile-Time Enum Gate

**Goal:** Provide reusable Pascal flex layout helpers without adding C forwarding wrappers to `wifi_cfg_shim.c` (`DESIGN.md` 4.2, §10 G).

**Changes:**
- `src/uiflex.pas`:
  - External declarations for verified `liblvgl__lvgl.a` symbols (`lv_obj_set_layout`, `lv_obj_set_flex_flow`, `lv_obj_set_flex_align`, `lv_obj_set_flex_grow`, `lv_obj_set_style_pad_row`, `lv_obj_set_style_pad_column`, `lv_obj_set_style_pad_gap`, `lv_obj_set_style_pad_hor`, `lv_obj_set_style_pad_ver`, `lv_obj_set_style_pad_top/bottom/left/right`, etc.) and LVGL flex enum constants (`LV_LAYOUT_FLEX`, `LV_FLEX_FLOW_*`, `LV_FLEX_ALIGN_*`).
  - ~5 semantic helpers: `FlexStripStyle` (clear default theme pad/border/radius), `FlexRow`, `FlexCol`, `FlexGrow`, `FlexSpaceBetween`, `FlexCenter`.
- `src/wifi_cfg_shim.c`: Add a ≤3-line `_Static_assert` verifying the copied LVGL flex enum literal values match `lvgl.h` (upgrade drift gate).

**Test & Verification Plan:**
1. **Compile & link check:** Cross-compile `src/wifi_analyzer.bin`; verify C `_Static_assert` passes and all LVGL flex symbols link cleanly from `liblvgl__lvgl.a` with zero undefined symbols or warnings.
2. **Visual verification:** Verified directly on Mosaico in Task 6 (status bar) and Task 7 (pull-down shade).
3. **Regression Gate:** Re-run **Task 2**, **Task 3**, **Task 4** host tests; confirm zero regression in firmware link closure, binary size, or `_Static_assert` checks (`sizeof(wa_ap_record_t) == 44` and LVGL flex enums).

---

## Task 6: Display-Only Flex Status Bar & Empty Filtered View State

**Goal:** Convert the status bar to a pure display-only 3-segment flex layout fitting Mosaico's 432 px rounded-corner budget, and render the empty filtered view cleanly (`DESIGN.md` 4.4, §10 E).

**Changes:**
- `src/appui.pas`:
  - Rebuild `bar` using `uiflex.pas` into left / center / right flex segments (respecting ≥24 px horizontal corner inset → 432 px usable width):
    - Left: `"WiFi Analyzer"` when unfiltered; compact active summary (`SSID`, `MAC`, `≥-60`, `SSID ≥-60`, `MAC ≥-60`) when filtered; tapping opens the pull-down shade. Remove status-bar `CH`/`HIST` buttons and do **not** place `[✕]` on the status bar (E).
    - Center: scan dot, `AP: N` (unfiltered) or atomic `AP: V/T` (filtered, from `APStoreCopySorted`'s `total_count`), existing battery widget.
    - Right: display-only view text (`CH` or `HIST`).
- `src/chartsmodel.pas` / `src/appui.pas`:
  - When filter is active and view snapshot is empty (`0` APs), render empty chart grid/axes + `"0 AP · 过滤中"` notice (channel background utilization bars remain visible; 5 GHz demo view remains unaffected).

**Test & Verification Plan:**
1. **Board visual geometry check (Mosaico):** Inspect on-screen with longest status text (`MAC ≥-60`, `AP: 12/64`, `100%`, `HIST`) to confirm zero overlap and zero clipping into the AMOLED rounded corners.
2. **Board functional check:** Verify tapping the left filter summary opens the panel; verify `AP: V/T` never tears (`V <= T` always); verify empty filtered view displays `"0 AP · 过滤中"` cleanly while channel utilization bands keep updating.
3. **Regression Gate:** Re-run **Task 2–4** host tests; verify on Mosaico: Baseline Regression Checklist (both `CH` and `HIST` views reflect the active filter, 5 GHz demo view unaffected, battery widget intact, 20/40 MHz curves & labels intact), **Task 1** touch dwell abort, and **Task 4** reboot filter restoration.

---

## Task 7: Android-Style Full-Screen Pull-Down Shade, Gesture Rules & Filter UI

**Goal:** Implement the full-screen (`y = 0..480`) scrollable Android-style pull-down shade with embedded quick actions, signal floor, two-way SSID/MAC selector, lightweight candidate rows, and compliant gesture disambiguation (`DESIGN.md` 4.2, 4.4, §10 A, B, C, E, F).

**Changes:**
- `src/wifi_cfg_shim.c`:
  - Update `wa_process_touch_gesture` for `s_g_panel_open != 0`:
    - Disable canvas left/right edge-swipe view switching, horizontal drag, and double-tap completely (B3).
    - Distinguish vertical scrolling vs. swipe-up dismiss (B2): allow native LVGL vertical scrolling on the shade container; fire `WA_GESTURE_SWIPE_UP` **only** when touch starts on the bottom drag handle pill **or** when the shade scroll container is already at the bottom (`lv_obj_get_scroll_bottom(shade) <= 0`) and drags upward.
- `src/appui.pas`:
  - Build full-screen (`0, 0, 480, 480`) flex shade covering the status bar (B1):
    1. **Top shade status header:** mirrors status bar info (active filter summary, scan dot, AP count, battery, current view) + `[✕]` Clear/Reset button.
    2. **Quick Actions (2 rows):** `[2.4G (1-13)] [2.4G Zoom] [5G (36-165)]` and `[Clear & Scan] [CH] [HIST] [Filter ▸]`.
    3. **Signal Strength row:** `[Off] [-50 dBm] [-60 dBm] [-70 dBm]` (single active highlight).
    4. **Two-way choice cards:** `Network Name` OR `MAC Address` (active card highlighted with selection count; inactive card dimmed / locked look).
    5. **Lightweight candidate list (C):** generated once on shade open from `APStoreCopyAll` + persisted "not seen" keys (`present = False`, sorted strongest-first with `"not seen"` at bottom); frozen while open; build **only the active mode's rows** (swap on card toggle), **≤3 LVGL objects per row** (row container + left label with `[✓]`/`[ ]` & `<Hidden>` display for `""` + right label with `×N  -XX dBm` / `not seen`); destroy row widgets on shade close.
    6. **Bottom drag handle pill:** visual affordance + swipe-up close zone.
  - **Interaction & ordering rules:**
    - Every quick button (`2.4G*`, `Clear & Scan`, `CH/HIST`, `Filter`, `[✕]` Clear/Reset) executes immediately and **keeps the shade open** until user swipes up (B1).
    - `Filter` commits WYSIWYG (active mode's checked keys + selected signal floor — F5) via `FilterStoreApply` **before** updating shade header & triggering LVGL redraw (A).
    - `[✕]` Clear/Reset calls `FilterStoreClear` **before** redraw, clears all draft checkboxes in both tabs, resets Signal Strength to `Off`, and keeps shade open.
    - Switching cards preserves the other card's draft checkboxes in memory; swiping up discards uncommitted edits.

**Test & Verification Plan (Mosaico on-board):**
1. **Gesture & Android shade feel (B1–B3):**
   - Pull down from top → full-screen shade covers status bar; top shade header shows live status + `[✕]`.
   - Scroll a multi-screen candidate list up and down smoothly without prematurely dismissing.
   - Swipe up from the bottom drag handle pill → closes shade; scroll to bottom and swipe up → closes shade.
   - Tap checkboxes near the left edge (`x < 100`) repeatedly → never triggers view switch or double-tap rescan.
   - Tap `2.4G`, `2.4G Zoom`, `5G`, `Clear & Scan`, `CH`, `HIST`, `Filter`, `[✕]` → each executes immediately and **keeps shade open** until swipe-up.
2. **Filter logic & edge cases (F1–F5):**
   - Filter by SSID (multi-select), by MAC (multi-select), by Signal Strength alone, and combined (SSID + floor, MAC + floor).
   - Verify hidden SSID displays as `<Hidden>` and matches only hidden APs (`""`).
   - Verify persisted "not seen" entries appear at the bottom, can be unchecked individually, and vanish after `[✕]` Clear/Reset.
   - Verify switching from populated Network Name tab to empty MAC Address tab and tapping `Filter` applies MAC (empty) + floor (WYSIWYG); verify swiping up without tapping `Filter` discards edits.
   - Verify reboot persistence restores exact active filter and colors filtered top-3 on scan #1.
3. **Performance, RAM & human-feel measurements (log in `AGENTS.md`):**
   - Measure `heap_caps_get_free_size(MALLOC_CAP_INTERNAL)` before open, while open (worst-case row count), and after close (verify zero leak).
   - Measure shade open + first layout duration (ms); check if PSRAM custom allocator for LVGL is needed.
   - Confirm text legibility at 480 px width and bottom corner margin clearance.
   - Evaluate item **D** (color starvation in dense AP environment, including `HIST` showing 0 lines if all 8 slots are held by hidden APs) and signal-floor blinking in CH/HIST views by real human usage; record whether follow-up lazy color reclaim or hysteresis is desired.
4. **Regression Gate:** Re-run all host test suites (**Tasks 2, 3, 4**); verify on Mosaico with shade closed: Baseline Regression Checklist (20/40 MHz `CH` view, `HIST` view, 5 GHz demo view, horizontal viewport drag in Zoom mode, left/right edge-swipe view switching, double-tap Clear & Scan, battery gauge), **Task 1** touch dwell abort + backoff, **Task 4** NVS persistence across power-cycle/reset, and **Task 6** status bar layout & empty-view state.

---

## Task 8: Final Regression, Documentation Sync & Clean Merge Prep

**Goal:** Leave the repo, docs, and board firmware in a verified, merge-ready state.

**Changes:**
- Fix minor doc typo in `DESIGN.md:387` (`480×436` → `480×440`, matching `appui.pas:40`).
- Update `DESIGN.md` §9 ("当前范围与后续方向") to reflect completed items (after confirming with project lead per `AGENTS.md` doc priority rule).
- Update `AGENTS.md` with all measured data, host test results, firmware build command, and Mosaico verification logs.

**Test & Verification Plan:**
1. Re-run all host unit tests (Task 2 HSV equivalence, Task 3 APStore filter/coloring, Task 4 NVS blob codec).
2. Clean build of `src/wifi_analyzer.bin` (0 C warnings) + full flash to Mosaico + 60-second soak test with live scanning, utilization sweeps, shade interactions, and reboot recovery.
3. Verify `git status` and `git diff` contain no leftover temporary test files or debug logs before squash-merging `dev/console_flush` into `master`.
4. **Regression Gate:** Complete Baseline Regression Checklist + full **Tasks 1–7** pass matrix signed off in `AGENTS.md`.
