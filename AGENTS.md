# Agent 交接记录

> 本文件由执行任务的 Agent 维护。它记录可复用的工作经验、当前状态和后续接手注意事项；稳定的产品需求与架构约束写在 `DESIGN.md`。

## 文档优先级（最高规则）

- `DESIGN.md` 是本项目的最高指导。实现阶段只能**根据 `DESIGN.md` 修改代码**。
- **不得**根据代码、现状或任何其他因素自作主张修改 `DESIGN.md`。`DESIGN.md` 只在项目负责人明确要求更新设计时才修改，并在其第 10 节“变更记录”留下条目。
- 代码与 `DESIGN.md` 冲突时：停下并向项目负责人报告，按其决定执行。既不自行改文档，也不悄悄按代码现状实现。
- 发现 `DESIGN.md` 有错、过时或自相矛盾：只在报告里指出，等项目负责人发话再改。
- 硬件或工具链迫使方案变化时同样先报告；经负责人决定后再改代码和 `DESIGN.md`，原因和验证结果记在本文件。
- `DESIGN.md` 分层：第 2 节只放负责人提出的需求。讨论需求时为解决某个问题而提出的解法不是需求，放第 4 节设计，变更记录里写“来源”而不是“需求补充”。例：“取消过滤”按钮和“从扫描到的数据中点选”都是解法。
- 执行记录、验证结果和踩坑写本文件，不写进 `DESIGN.md`。

## 维护规则

- 开始任务前先阅读本文件，再阅读与任务相关的 `DESIGN.md` 和源码。
- 只记录已验证的事实、可复用的命令、决策和阻塞点；不要把猜测写成结论。
- 每次完成有意义的修改后，更新“当前状态”和“验证记录”。
- 不覆盖其他 Agent 的有效记录；过时内容标记为已替代，并保留原因。
- 硬件操作前确认目标是 Mosaico，遵守 `DESIGN.md` 中的端口和烧录纪律。
- `esp-units.pas` 是子模块；主仓库中的修改若涉及它，先确认是否应提交子模块指针变化。
- 跨设备迁移时，优先复用 UI 和 WiFi 扫描核心，只替换显示、触摸、芯片能力、板级初始化和 ESP-IDF 构建集成。

## 当前状态

- 2026-12-08：AP 过滤功能的设计已完成，写在 `DESIGN.md`（4.4 的过滤视图、过滤维度、数据结构、下拉菜单与二选一，第 8 节决策，第 10 节变更记录）。**只有设计，没有实现**：没有新增代码，没有构建，没有上板。实现前先读 `DESIGN.md` 的 4.4 和本文件开头的“文档优先级”一节。
- 2026-12-09：审计了 `wifi_cfg_shim.c` 的构成，决定和依据在 `DESIGN.md` 第 10 节“shim 的构成审计与颜色函数的去向”。要点：WiFi 部分不动；手势识别器和触摸指示点留在 C 视为驱动；总线仲裁维持现状；`wa_util_band_rgb` 要改成 Pascal，与过滤功能一起做；显示事件回调留在 C，视为驱动。同样只有设计，没有改代码。
- 已将原 `README.md` 拆分为：
  - `DESIGN.md`：目的、交付规格、实现原理、模块、ABI/链接、构建烧录和后续范围。
  - `AGENTS.md`：本交接记录。
- `README.md` 现在仅作为项目入口和文档导航。
- 本次文档修改未触碰 `esp-units.pas` 的既有工作树变化。
- 当前工作树在本任务开始前已有 `esp-units.pas` 子模块修改，后续 Agent 不应擅自清理或回退。
- 项目默认交付设备是 Mosaico；其他 ESP32 + 显示屏 + WiFi 设备属于可手动适配的移植目标。
- 已完成 20/40 MHz WiFi 带宽支持：在 `wifi_cfg_shim.c` 中将 IDF 版本相关的 `wifi_ap_record_t` / `wifi_scan_config_t` 转换为固定 44 字节无填充的 `wa_ap_record_t`（`TWaApRecord`，含 `primary`/`second_chan`/`width_mhz`/`rssi`/`authmode`），`c_wifi.pas` 直接以强类型 record 成员访问；`apstore.pas` 透传 `second_chan` 与 `width_mhz`，`chartsmodel.pas` 通过 `NetCenter24G`（40 MHz Above=+2 / Below=-2）与 `width_mhz div 10` 绘制 20/40 MHz 钟形曲线并对齐标签与局部柱条修补；`main/CMakeLists.txt` 同步更新为链接 `espressif__esp_lcd_touch_cst9220`。

## 已验证的项目知识

- Pascal 构建目标是 `idf.py --preview pas`，输出位于 `src/wifi_analyzer.elf` 和 `src/wifi_analyzer.bin`。
- IDF 默认 `SINGLE_APP_LARGE` 分区不足；必须使用 `partitions.csv` 的 4 MiB factory 分区。
- Mosaico 烧录必须使用 `esptool --no-stub`，并分段写入 partition table 和应用镜像。
- `c_wifi.pas` 不含结构体尺寸或偏移常量。IDF 版本相关的结构体（`wifi_ap_record_t`、`wifi_scan_config_t` 等）在 `wifi_cfg_shim.c` 里按本工程的 IDF 头文件转换成固定布局的 `wa_ap_record_t`，见 `DESIGN.md` 6.1。
- `apstore.pas` 负责并发保护和 revision；UI 应读取快照，不应绕过注册表访问扫描任务的可变数据。
- `appui.pas` 通过 revision 门控全量重绘，扫描任务不应直接调用 UI 绘制。
- UI 响应优先级高于扫描和建模：有输入时立即恢复 UI 处理，空闲时才让后台任务占用更多执行机会。
- 除操作系统、底层驱动和无法绕开的 ABI 边界外，新增业务代码必须使用 Free Pascal；C shim 应保持最小化。
- AP 数据的任务边界是 `apstore.pas`：扫描侧写入，UI 侧只消费副本快照，不传递驱动缓冲区或内部存储引用。

## AP 模型与当前任务通信实现

- AP 模型使用 `TBssid` 作为身份键，`TAPEntry` 保存最新 SSID/channel、最多 96 个 RSSI 环形样本、观测时间、稳定颜色槽和连续未见计数；最多 64 条记录。UI 通过 `APStoreCopySorted` 获取独立、按最新 RSSI 降序排列的快照。
- 架构契约：AP 观测、AP 最新状态及历史数据只能经 `apstore.pas` 在 WiFi 扫描任务与 UI 任务间传递；UI 不得直接依赖 ESP-IDF 扫描结构或扫描任务缓冲区。
- 当前代码还存在 AP 模型以外的辅助扫描/UI 共享状态：`scanner` 的 `UtilPatchCh`、`UtilDeferPaint`、`UtilNeedFullPaint`、`WalkActive`、`ScannerBusy` 等握手/调度变量，以及 `ChannelUtilPM`/`UtilRevision` 对应的 C channel-utilization store。它们承载绘制协调或信道占用视图，不是 AP 模型数据。
- 因而，若“AP 模型是 WiFi 任务模块和 UI 任务模块间唯一纽带”按字面覆盖所有任务间共享状态，当前实现尚未完全满足；后续变更不得新增 AP 数据旁路，并应在调整扫描/UI 协作时确认这些辅助通信是否仍允许保留，或需要收敛到明确的控制/信道数据接口。

## FPC 编译器前置条件

本项目依赖两个没有随两个相关 FPC 发布版本提供的能力/修复。无论版本号如何，Agent 在首次编译项目之前必须检查当前构建实际选用的 FPC 编译器是否具备两者；不能仅凭“upstream 已有”或编译器版本号推断本地工具链已包含。

1. **Foreign thread 的 Pascal 入口初始化**：从 foreign thread 进入 Pascal 代码时，按需自动初始化该线程所需的 TLS 等运行时状态。该功能已进入 FPC upstream，但必须确认当前被项目实际调用的编译器/运行时具备它。
2. **RV32 integer 转 `single` 的正确转换**：整数转 `single` 必须使用数值转换指令/语义，不能只做位型 reinterpret；后者会产生错误结果。

首次构建门禁：

- 先确认项目构建实际使用的 FPC 可执行文件、目标 CPU/ABI，以及它对应的编译器和 RTL 源码/补丁状态。
- 分别对 foreign-thread TLS 初始化和 RV32 integer-to-single 转换执行有针对性的检查或最小验证程序；必须能证明行为正确，不能只看代码注释或提交描述。
- 任一项缺失、无法确认或验证失败时，停止项目编译，先将对应 upstream 修改/bug 修复应用到 FPC，并构建、安装或选择包含两项修改的工具链，再重新验证。
- 两项都通过后，记录编译器路径、目标配置、版本/提交或补丁标识及验证结果，然后才开始项目首次编译。

精确的 FPC 发布版本号、提交哈希和验证命令尚未在本交接记录中确认；接手 Agent 应从当前工具链与 upstream 历史核实后补充，不得猜测。

## AP 颜色槽历史与待修项

- 提交 `b5f01b7`（`Evict stale APs and grant exclusive palette slots to top-3.`，2026-11-22）将颜色从按新 AP 轮转改为 8 个互斥槽，并实现 AP 连续两轮扫描未出现后淘汰、回收其槽位。扫描周期先执行过期清理，再执行颜色分配，因此释放的槽可以在同一扫描周期复用。
- 已修复：`APStoreAdd` 表满替换最旧记录、过期清理及显式清空后，在 APStore 互斥锁内按存活记录重建色槽占用表；不改变存活记录的颜色，空槽可在下次分配时复用。
- 已用临时单线程主机测试验证表满替换着色/未着色记录、连续两轮过期移除和清空后的色槽复用。测试使用真实 `esp_semphr` Pascal 绑定及替代的 FreeRTOS 内核符号，不验证真实 FreeRTOS 锁或 ESP 设备运行；测试代码未保留。
- 主机测试使用 x86-64 FPC，不是 ESP 固件构建；首次固件构建仍须先通过上述两项 FPC 编译器前置检查。

## 跨 ESP-IDF 工程迁移技能

将功能源码迁移到其他 ESP-IDF project 时，按以下顺序处理：

1. **确认硬件能力**：确认目标是 ESP32 SoC，具备 WiFi、显示屏和触摸输入（若目标没有触摸，则提供等价的空输入适配）。
2. **复制核心源码**：复制 UI、WiFi 扫描、AP 建模和图表相关 Pascal/C 源码；不要复制 Mosaico 专用的端口、分区和板级初始化假设。
3. **建立适配层**：实现显示帧缓冲、LVGL display、触摸事件、WiFi 扫描、计时器、线程和 NVS 所需接口。
4. **更新 ESP-IDF 集成**：把所需组件加入目标工程的 `CMakeLists.txt`/component manifest，确认 include 路径、链接归档、生成代码和芯片 target 一致。
5. **复核 C/Pascal 边界**：结构体转换层 `wifi_cfg_shim.c` 用的是目标工程自己的 IDF 头文件，换 IDF 或板包后重新编译，确认 `_Static_assert(sizeof(wa_ap_record_t) == 44)` 通过。不在 Pascal 里手写偏移。
6. **适配显示和输入参数**：根据目标屏幕尺寸、旋转方向、像素格式和触摸坐标调整 UI 适配层；不要把这些值硬编码进 WiFi 扫描模块。
7. **验证调度纪律**：确认输入事件可立即唤醒 UI，扫描/建模可暂停和让步，且 UI 关键路径不执行 WiFi 或周期性/自动存储阻塞操作（仅允许用户主动提交或清除过滤条件时的同步 NVS 写入，且先于重绘触发，见 `DESIGN.md` 4.4）。
8. **先构建再上板**：先完成 `idf.py build` 和 Pascal 目标构建，再根据目标工程的分区表和下载方式烧录；不要直接复用 Mosaico 的端口或分区命令。

迁移完成后，应在本文件追加目标硬件、替换的适配文件、C/Pascal 边界复核结果、构建命令和真机验证结果。

## 本次验证记录

- 检查了原 `README.md` 的项目布局、构建、烧录、ABI、链接闭包和未完成事项。
- 检查了工作树状态：`esp-units.pas` 在任务开始前已处于修改状态。
- 本次仅修改 Markdown 文档，未运行编译或烧录验证。
- 根据项目方补充，明确了 ESP32 通用目标、UI/WiFi 两大可移植模块、交互优先调度策略和跨 ESP-IDF 工程迁移流程。
- 根据项目方补充，移除了“图表渲染”和“设备交互”作为项目目的的表述，并将其改为实现分析中的模块详细设计。
- 根据项目方要求，将 AP 着色的提交历史和 LRU 色槽回收缺口移入本文件；`DESIGN.md` 仅保留颜色分配、稳定性和回收契约，回收缺口留待后续修复。
- 根据项目方补充，增加首次编译前验证两项 FPC 能力的门禁：foreign-thread TLS 按需初始化，以及 RV32 integer-to-single 数值转换修复。
- 根据项目方补充，文档化 AP 模型的数据结构、生命周期、快照复制和任务边界；并记录当前扫描/UI 之间仍存在的信道占用数据与控制握手旁路。
- 2026-12-07（20/40 MHz 带宽支持）：
  - 工具链与前置检查：FPC `/Users/zhen_xin/Public/eim/fpc-cross/lib/fpc/3.3.1/ppcrossrv32`（3.3.1, `rv32imafc`），源码仓库 `/Users/zhen_xin/Public/FPCSource-esp-idf` 含 `1a20681eb8`（`riscv32: force int→real via fcvt instead of flw bitcast`，已通过 `-al` 汇编检查 `fcvt.s.w f10,x10`）；`esp-units.pas/units/freertos-fpc/fthreads.pp` 的 `SysRelocateThreadVar` 含 foreign-thread 按需 TLS 初始化。
  - 编译探针（`build/compile_commands.json`，IDF v6.1.1）：`sizeof(wifi_ap_record_t)=92`，`second @40`（`WIFI_SECOND_CHAN_NONE=0 / ABOVE=1 / BELOW=2`），`bandwidth @84`（`WIFI_BW20=1 / WIFI_BW40=2 / WIFI_BW80=3 / WIFI_BW160=4 / WIFI_BW80_BW80=5`），`vht_ch_freq1 @88`。
  - 主机单元测试：使用 macOS `fpc` 编译运行临时测试验证 `apstore` 透传 `second_chan`/`width_mhz` 与 `chartsmodel` 40 MHz 偏移中心（Above=+2 / Below=-2）、峰顶标签及局部柱条修补（`PASS: apstore + chartsmodel 20/40MHz checks`）。
  - 固件构建与真机验证：`ESP_FPC_ROOT=/Users/zhen_xin/Public/eim/fpc-cross ESP_PYTHON_BIN=/Users/zhen_xin/.espressif/tools/python/v6.1.1/venv/bin esp-units.pas/scripts/build.sh src/wifi_analyzer.pas --soc esp32s31 -O2 -Fuboards/esp_mosaico --c src/wifi_cfg_shim.c ... --lib espressif__esp_lcd_touch_cst9220 ...` 成功生成 `src/wifi_analyzer.elf` 与 `src/wifi_analyzer.bin`；通过 `esptool --chip esp32s31 --no-stub --port /dev/cu.usbmodem113301 write-flash 0x8000 build/partition_table/partition-table.bin 0x10000 src/wifi_analyzer.bin` 烧录到 Mosaico 后，raw-fd 串口日志确认实时扫描稳定运行并区分 20/40 MHz AP（`WIFI-SCAN: I scan: 11 APs (20M:7 40M:3, store 11)`、`13 APs (20M:9 40M:3, store 12)`、`11 APs (20M:8 40M:3, store 12)`，`BAT: soc=100% ... voltage=4199 mV`）。

- 2026-12-08（AP 过滤设计）：只修改了 `DESIGN.md` 和本文件，没有运行编译或烧录。设计里留待实测的三项（状态栏左侧是否放得下、菜单文字是否看得清、面板下沿留白）持久化的两项（NVS 写入造成的点按延迟、闪存写入对扫描和显示的影响），以及菜单内容最多约 400 个对象时的创建和布局耗时，都没有数据。
- 2026-12-10（设计复审 A–I 与 MSPI 互斥实测清理）：
  - 在 Mosaico（ESP-IDF 6.1.1，`/dev/cu.usbmodem113301`）执行无 `s_mspi_sem` / 无 `WalkActive` 门控压力测试：500 ms 连续混杂驻留（`MGMT|DATA|CTRL`）与每 tick 全量 480×440 PSRAM 重绘 + CO5300 QSPI `psram_dma_direct` 冲刷全程重叠，实测 200 帧（92 帧 `WalkActive=1` 前后真重叠、556+ 混杂 RX 回调）零挂死、零错误、零复位。
  - 依据实测从 `src/wifi_cfg_shim.c`、`src/appui.pas`、`src/scanner.pas` 移除 `s_mspi_sem`、`s_abort_sem`、`wa_ui_bus_acquire`、`wa_wait_disp_flush_done`、`wa_disp_event_cb`、`wa_indev_event_cb`、`lv_display_private.h`、`WalkActive` 以及死代码 `wa_util_sweep_once`、`wa_motor_init`/`wa_motor_buzz`，改为单向无锁 WiFi 退让（`wa_ui_is_active` + `WaitUiBackoff(1500)`），重新构建零警告并刷机验证。
- 2026-12-12/13（Tasks 1–7 实现与真机验证）：
  - **Task 1（单向任务通知中断驻留）：** `src/wifi_cfg_shim.c` 增加 `s_dwell_task` + `xTaskNotifyGive` / `ulTaskNotifyTake`，`src/scanner.pas` 在 `dwell_res = 0` 时退让并重试同信道。Mosaico 真机实测触摸即中断在飞驻留（`dwell ch5 aborted by UI after 68911 us`、`ch6 after 70754 us`、`ch12 after 28745 us`），空闲 13 信道巡走全部正常完成。
  - **Task 2（`wa_util_band_rgb` 迁入纯整数 Pascal）：** `chartsmodel.UtilBandRgb` 替代 C 版 `wa_util_band_rgb`；主机差分测试验证 `0..1000` 及越界共 1005 项与 LVGL `lv_color_hsv_to_rgb` 逐位完全一致（`PASS: UtilBandRgb bit-exact match across 1005 inputs`）。
  - **Task 3（APStore 过滤视图与着色）：** `src/apstore.pas` 新增 `TRssiFloor`/`TApFilter`、深拷贝 `APStoreSetFilter`/`APStoreGetFilter`、原子返回 `total_count` 的 `APStoreCopySorted`、未过滤的 `APStoreCopyAll` 及视图内前三名着色；主机单元测试全通过（含隐藏 SSID `""` 隔离、互斥/上限不变式、槽位保留与淘汰回收）。
  - **Task 4（NVS 持久化）：** 新增 `src/c_nvs.pas` 与 `src/filterstore.pas`（v1 小端二进制编解码 + 严格校验），`src/wifi_cfg_shim.c` 新增 `nvs.h` 编译期 `_Static_assert`，`src/wifi_analyzer.pas` 在 `ScannerInit` 后、`ScannerStart` 前调用 `FilterStoreLoad`；主机编解码与损坏回退测试全通过。
  - **Task 5–7（LVGL flex 布局、纯展示状态栏与全屏 Android 下拉遮罩）：** 新增 `src/uiflex.pas` 并在 `src/wifi_cfg_shim.c` 加 LVGL flex 枚举 `_Static_assert`；`src/appui.pas` 实现三段 flex 状态栏、空视图提示（`0 AP • Filtered`，适配 `montserrat_14` 字库）、全屏（`0..480`）可滚动下拉遮罩（顶部状态头 + `[✕]` 清空、快捷操作、信号底线、Network Name/MAC Address 二选一卡片、每行 ≤3 对象的轻量候选列表及底部把手），并在 `wifi_cfg_shim.c` 中实现打开遮罩期间禁用画布手势及底部把手/滚底上划关闭。
  - **固件构建与 Mosaico 实测数据：** 交叉编译 `src/wifi_analyzer.bin`（1,899,216 B）零 C 警告、零链接错误；烧录 `/dev/cu.usbmodem11101` 真机运行稳定（18–19 APs，20/40 MHz 与 13 信道占用正常），实测下拉遮罩打开耗时 **22.5 ms**（`rows=7`），内部 SRAM 占用 **6.3 KB**（`159,815 -> 153,519 B`），真机交互手感确认良好。尚待按需补充的专项实测：密集 30 次连续保存触发 NVS 页擦除耗时，以及高密度环境下条目 D（颜色槽饥饿）的长期体感评估。

## 接手建议

1. 修改功能前先确认是否影响 `DESIGN.md` 中的 ABI、分区、链接闭包或并发约束。
2. 处理 WiFi 结构体时，改 `wifi_cfg_shim.c` 的转换层并保持其中的 `_Static_assert` 通过（见 `DESIGN.md` 6.1）。
3. 处理 UI 性能时，优先使用 revision 门控和快照，不要把扫描或全量绘制移入 UI tick。
4. 实现“当前范围与后续方向”中的功能时，补充对应的源码测试或真机验证，并在此文件追加结果。
