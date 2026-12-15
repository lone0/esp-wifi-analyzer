# ESP WiFi Analyzer

A real-time WiFi spectrum and access-point analyzer written in **Free Pascal** for **ESP-Mosaico (ESP32-S31 + 480×480 CO5300 AMOLED + CST9220 touch + BQ27220 battery gauge)** on **ESP-IDF 6.1**.

- **Real-time 2.4 GHz (ch 1–13) 20/40 MHz AP curves** with HT40 Above/Below center alignment and collision-avoided SSID labels.
- **13-channel airtime utilization heatmap** via promiscuous RX frame-airtime measurement.
- **Signal History (`HIST`) view** tracking up to 6 color-stable APs over a 96-sample rolling history.
- **Persistent AP Filter** (by **Network Name / SSID**, **MAC Address / BSSID**, and **Signal Strength floor** `-50` / `-60` / `-70` dBm) saved in NVS and restored before the first scan.
- **Android-style full-screen pull-down shade** built with LVGL 9.6 flex layout, separating toggles/options from imperative actions, with WYSIWYG commit-on-dismiss.
- **Responsive touch-first scheduling** using lock-free one-way task notifications (`xTaskNotifyGive` / `ulTaskNotifyTake`) so the UI never blocks on WiFi.

---

## Screenshots

| Channel View (`CH`) | History View (`HIST`) | Pull-Down Shade & Filter |
| :---: | :---: | :---: |
| ![Channel View](docs/screenshot_channel.png) | ![History View](docs/screenshot_history.png) | ![Pull-Down Shade](docs/screenshot_shade.png) |

---

## Quick Start (Prebuilt Binary for ESP-Mosaico)

Download the single-file merged image (`esp-wifi-analyzer-mosaico-v1.0.bin`) from the [Releases](https://github.com/lone0/esp-wifi-analyzer/releases) page and flash it to an ESP-Mosaico over USB:

```bash
# Install esptool if you don't have it yet
pip install esptool

# Flash the single merged image at 0x0 (includes bootloader, partition table, and app)
esptool --chip esp32s31 --no-stub --port <PORT> \
  write-flash --flash-mode dio --flash-freq 80m --flash-size 16MB \
  0x0 esp-wifi-analyzer-mosaico-v1.0.bin
```

Replace `<PORT>` with your Mosaico USB CDC port (e.g. `/dev/cu.usbmodem*` on macOS, `/dev/ttyACM0` on Linux, `COMx` on Windows).

> **Note:** Flashing the merged image at `0x0` overwrites the `nvs` partition (resetting any previously saved AP filter). To update only the application firmware while preserving saved filters, build from source and flash `0x8000 partition-table.bin 0x10000 src/wifi_analyzer.bin`.

### Touch Controls

| Gesture / Control | Action |
| --- | --- |
| **Swipe down from top** (or tap status bar filter badge) | Open full-screen Android pull-down shade |
| **Swipe up from bottom pill** (or scrolled bottom) | Dismiss shade and commit current filter settings (WYSIWYG) |
| **Left / right edge swipe** (shade closed) | Switch between `CH` (Channel) and `HIST` (History) views |
| **Horizontal drag** (in `2.4G Zoom` mode) | Pan the channel viewport |
| **Double tap on chart** | Clear AP history and immediately rescan |
| **Shade → Options** (`2.4G`, `2.4G Zoom`, `5G`, `CH`, `HIST`, Signal floor, Mode cards, Checkboxes) | Stay open so you can configure multiple settings |
| **Shade → `Clear & Scan`** | Commit current filter, clear history, rescan, and dismiss shade |
| **Shade → `Reset Filter`** | Clear all checkboxes, remove stale `not seen` entries, reset floor to `Off` (takes effect on dismiss) |

---

## Guide for Developers & AI Agents

### Document Authority (Read First)

Before modifying code or making architectural decisions, read these two repository documents in order:

1. **[`AGENTS.md`](AGENTS.md)** — Execution memory, verification logs, toolchain constraints, and the **document priority rule**: `DESIGN.md` is the top authority; do not silently diverge from `DESIGN.md` or rewrite it without explicit project-lead approval.
2. **[`DESIGN.md`](DESIGN.md)** — Authoritative specification of product requirements, APStore concurrency & coloring invariants, AP filter semantics & NVS binary format, LVGL flex conventions, C/Pascal ABI boundaries, and decision changelog (§10).

### Architecture & Module Layout

```text
WiFi Scanner Task (scanner.pas + wifi_cfg_shim.c)
       │  esp_wifi_scan_start → wa_ap_record_t (44 B fixed ABI)
       │  13-ch promiscuous dwell (abortable via ulTaskNotifyTake)
       ▼
  apstore.pas  ◄── read-side TApFilter (via filterstore.pas / c_nvs.pas)
       │  mutex-protected 64 AP × 96-sample ring, atomic filtered snapshot + total_count,
       │  view-scoped top-3 exclusive 8-slot palette, monotonic revision
       ▼
  chartsmodel.pas → chartplot.pas → chartdraw.pas (pure Pascal ARGB8888 rasterizer)
       ▼
  appui.pas + uiflex.pas (LVGL 9.6 flex status bar, 480×440 PSRAM canvas, full-screen shade)
```

| Path | Responsibility |
| --- | --- |
| `src/wifi_analyzer.pas` | Program entry point: `idfheap` init, PSRAM canvas allocation, `ScannerInit` → `FilterStoreLoad` → `UIStart` → `ScannerStart`, battery monitor startup. |
| `src/apstore.pas` | Thread-safe 64 AP × 96-sample ring, read-side `TApFilter` evaluation, `APStoreCopySorted` (atomic `visible`/`total_count`), `APStoreCopyAll` (menu candidates), view-scoped top-3 coloring. Never accesses NVS. |
| `src/filterstore.pas` & `src/c_nvs.pas` | Sole UI entry point for persisting/restoring `TApFilter` (v1 little-endian blob in NVS `wa_cfg/ap_filter`, corruption-safe fallback). |
| `src/scanner.pas` & `src/c_wifi.pas` | Unpinned `fthreads` scan worker, 20/40 MHz scan ingestion, 13-channel utilization sweep with one-way cooperative `WaitUiBackoff`. |
| `src/chartsmodel.pas`, `src/chartplot.pas`, `src/chartdraw.pas` | Pure Free Pascal ARGB8888 rasterizer, 20/40 MHz Gaussian curves, pure-integer HSV→RGB channel utilization bands (`UtilBandRgb`), and 5 GHz demo view. |
| `src/uiflex.pas` | Pure Pascal bindings & semantic helpers for LVGL 9.6 flex layout (no C forwarding wrappers). |
| `src/appui.pas` | Display-only 3-segment flex status bar, 15 ms revision-gated canvas tick, full-screen Android pull-down shade, and battery widget. |
| `src/wifi_cfg_shim.c` | Thin C boundary strictly for items Pascal cannot express or that require C/C++ symbols: `WIFI_INIT_CONFIG_DEFAULT`, `wifi_ap_record_t` → 44 B `wa_ap_record_t` shim, 3 NVS `libstdc++` aliases, promiscuous airtime callback, LVGL touch dot / gesture recognizer / CO5300 2-px rounder, and compile-time `_Static_assert` ABI gates (`wa_ap_record_t`, `nvs.h`, LVGL flex enums). |
| `boards/esp_mosaico/` | Mosaico-specific board adapters (`boardlvgl`, `boardgauge`, CO5300 / CST9220 / BQ27220). |
| `main/` & `partitions.csv` | ESP-IDF C anchor (`CMakeLists.txt` component closure) and 4 MiB factory partition table. |
| `esp-units.pas/` | Frozen git submodule containing `freertos-fpc`, `idfheap`, `c_lvgl`, and `scripts/build.sh`. |

### Prerequisites & Building from Source

Because the `riscv32-freertos` / ESP32-S31 Free Pascal cross-compiler has **no official binary release**, you must build `ppcrossrv32` from source first.

#### 1. Prerequisites
- **Host Free Pascal 3.2.2** bootstrap compiler (e.g. `brew install fpc` on macOS, `apt install fp-compiler` on Linux).
- **ESP-IDF v6.1.1** installed with the `esp32s31` toolchain (`riscv32-esp-elf-*` binutils and Python venv with `esptool`).

#### 2. Build the Free Pascal Cross-Compiler (`ppcrossrv32`) from Source

Clone the ESP-IDF Free Pascal fork (`esp-idf-6.1-s3/s31` branch, which includes the ESP32-S31 FreeRTOS RTL, ESP-IDF 6.1 bindings, and the RV32 `fcvt.s.w` int→single fix `1a20681eb8`):

```bash
# Activate ESP-IDF so riscv32-esp-elf-* binutils are on PATH
. /path/to/esp-idf/export.sh

git clone -b esp-idf-6.1-s3/s31 \
  https://github.com/lone0/FPCSource-esp-idf.git
cd FPCSource-esp-idf

export ESP_FPC_ROOT="$HOME/fpc-cross-rv32"
make clean crossall crossinstall \
  CPU_TARGET=riscv32 OS_TARGET=freertos SUBARCH=rv32imafc \
  BINUTILSPREFIX=riscv32-esp-elf- \
  CROSSOPT="-Cprv32imafc -CaILP32F -Wpesp32s31 -WP6.1 -O2" \
  INSTALL_PREFIX="$ESP_FPC_ROOT"
```

This installs `$ESP_FPC_ROOT/lib/fpc/3.3.1/ppcrossrv32` and the `riscv32-freertos` RTL units (`esp32s31.ppu`, `system.ppu`, `sysutils.ppu`, etc.). No hand-edited `fpc.cfg` is needed — `esp-units.pas/scripts/build.sh` derives the binutils prefix, FPU ABI, and ESP-IDF link closure automatically.

> **Verification gate for AI agents / custom FPC forks:** Before building firmware, confirm that (1) `ppcrossrv32` emits `fcvt.s.w` (not `flw` bitcast) for `integer -> Single` conversion (`-al` check), and (2) `esp-units.pas/units/freertos-fpc/fthreads.pp` includes foreign-thread on-demand TLS initialization (`SysRelocateThreadVar`).

#### 3. Build the ESP-IDF Anchor & Pascal Firmware

Clone this repository with its submodule (`git clone --recursive ...`), build the IDF C component archive once (or whenever `sdkconfig` / components change), then compile and link the Pascal firmware:

```bash
# 1. Build ESP-IDF C component archives (generates build/compile_commands.json & partition table)
idf.py set-target esp32s31
idf.py build

# 2. Build Pascal + C shim firmware (src/wifi_analyzer.elf & src/wifi_analyzer.bin)
ESP_FPC_ROOT="$HOME/fpc-cross-rv32" \
ESP32_SDK_PROJECT=$(pwd) \
ESP_IDF_VERSION=6.1 \
ESP_PYTHON_BIN=/path/to/idf-venv/bin \
./esp-units.pas/scripts/build.sh src/wifi_analyzer.pas \
  --soc esp32s31 -O2 -Fuboards/esp_mosaico --c src/wifi_cfg_shim.c \
  --lib espressif__bq27220 --lib espressif__button --lib espressif__esp_video \
  --lib espressif__esp_cam_sensor --lib espressif__esp_codec_dev \
  --lib esp_driver_i2s --lib esp_driver_cam --lib esp_hal_i2s --lib esp_hal_cam \
  --lib espressif__esp_sccb_intf --lib espressif__esp_lcd_touch_cst9220 \
  --lib espressif__esp_lcd_co5300 --lib esp_lcd --lib esp_driver_i2c \
  --lib esp_hal_i2c --lib esp_driver_spi --lib espressif__esp_lcd_touch \
  --lib espressif__i2c_bus --lib esp_driver_ledc --lib esp_hal_ledc --lib esp_pm

# 3. Flash to Mosaico (segmented flash preserves NVS saved filters)
$ESP_PYTHON_BIN/python -m esptool --chip esp32s31 --no-stub --port <PORT> \
  write-flash 0x8000 build/partition_table/partition-table.bin 0x10000 src/wifi_analyzer.bin
```

### Modifying & Testing Workflow (for AI Agents)

- **Preserve the architectural boundaries:**
  - Never pass raw ESP-IDF structs into Pascal (`src/wifi_cfg_shim.c` translates IDF-versioned structs into fixed-size `wa_ap_record_t`, verified by `_Static_assert`).
  - Never touch `apstore.pas` internals from UI or add NVS calls to `apstore.pas`; all filter mutations go through `filterstore.pas` (`FilterStoreLoad` must run after `ScannerInit` and before `ScannerStart`).
  - Never add blocking waits on WiFi inside LVGL callbacks (`wa_touch_tick` uses lock-free `xTaskNotifyGive` only).
  - Keep `src/wifi_cfg_shim.c` thin: only add C code when Pascal cannot express it or a C/C++ symbol is required; keep C compiler warnings at **0**.
- **Run host unit tests before flashing:** pure-Pascal modules (`apstore.pas`, `filterstore.pas`, `chartsmodel.pas`, `chartplot.pas`, `chartdraw.pas`) compile natively with host `fpc` (stubbing only `esp_semphr` / `c_nvs`) for fast automated regression testing of filter logic, coloring invariants, NVS binary codec, 20/40 MHz math, and integer HSV→RGB.
- **Record changes:** update `AGENTS.md` with build commands, host test outcomes, and on-board serial verification; only edit `DESIGN.md` when explicitly authorized to change requirements or design.

### Porting to Other ESP32 + ESP-IDF Hardware

Core WiFi scanning, AP modeling, persistence, and chart rendering (`src/apstore.pas`, `src/filterstore.pas`, `src/chartsmodel.pas`, `src/chartplot.pas`, `src/chartdraw.pas`, `src/scanner.pas`, `src/uiflex.pas`) are hardware-agnostic. To port to another ESP32 SoC / display board:

1. **Replace board adaptation (`boards/<your_board>/`):** provide `boardlvgl` (LCD + LVGL display + touch indev) and optional `boardbattery` (or stub it if no fuel gauge is present). Do not call Mosaico-specific `esp_board_manager` APIs from core `src/` units.
2. **Update `main/CMakeLists.txt` & `--lib` flags:** match your target SoC's ESP-IDF display/touch/bus components and partition table (`partitions.csv` needs ~2–4 MiB factory + `nvs`).
3. **Verify C/Pascal ABI boundary:** rebuild `src/wifi_cfg_shim.c` against your target project's ESP-IDF headers and confirm all `_Static_assert` checks (`sizeof(wa_ap_record_t) == 44`, `nvs.h`, LVGL flex enums) pass; adjust `wa_co5300_rounder_cb` (panel-specific 2-px alignment) and `frame_airtime_us()` if targeting a non-S31 WiFi MAC (`wifi_pkt_rx_ctrl_t`).
4. **Adjust screen dimensions & corner insets (`src/appui.pas`):** update `SCREEN_W`, `SCREEN_H`, `BAR_W`, `CANVAS_H`, shade row width (`448`), and `SHADE_HANDLE_Y` for your panel resolution and bezel shape.
5. **Verify scheduling & build:** run `idf.py build` + `build.sh --soc <target>`, flash, and confirm smooth touch responsiveness during active scans and promiscuous sweeps.
