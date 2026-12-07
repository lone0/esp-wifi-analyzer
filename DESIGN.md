# ESP WiFi Analyzer 项目设计

> 本文是项目的输入与设计文档，描述“做什么、交付什么以及如何实现”，不记录某一次 Agent 执行的临时过程。

## 1. 项目目的

本项目制作一个运行在 ESP32 硬件上的 WiFi 频段扫描软件。目标硬件必须是具备 WiFi 能力和显示屏的 ESP32 SoC 设备；Mosaico 是出厂即用的样本设备，但不是软件架构的唯一目标。

源码本身必须具备设备无关性：在满足接口契约的其他 ESP32 硬件或 ESP-IDF build project 中，可以将功能源码整体复制后继续使用。跨设备使用不保证零配置，显示驱动、触摸输入、板级初始化、分区和构建集成等硬件相关部分允许由使用者手动适配。

软件由两个具备独立可移植性的核心模块组成：

1. **UI 模块**：提供美观、实时、高响应的触摸图形用户界面，为用户展示空间中的 WiFi 频谱视图。
2. **WiFi 扫描模块**：扫描空间中的 WiFi 频段和 AP，将扫描结果标准化、保存并建模，为 UI 或其他消费者提供稳定数据。

其他功能（例如板级适配、图表模型、存储、构建和烧录支持）作为辅助模块，在后续详细设计中逐步展开。项目交付目标按产品能力拆分如下：

1. **硬件适配**：通过清晰的显示、触摸、WiFi 和计时接口连接具体 ESP32 设备。
2. **数据采集**：通过 ESP-IDF WiFi 扫描 API 周期性获取附近 AP 的信道、RSSI、SSID、BSSID 和认证模式。
3. **数据建模**：在受限内存和实时 UI 条件下保存 AP 的短期历史，并生成适合绘图的稳定快照。
4. **固件交付**：在 Mosaico 上生成可直接烧录的固件，并为其他 ESP-IDF 工程提供可迁移的源码边界。

## 2. 交付产品规格

### 2.1 运行平台

- SoC：ESP32 系列，必须同时具备 WiFi 和显示屏；具体芯片能力决定可用频段和驱动适配范围。
- 出厂目标设备：ESP-Mosaico / Waveshare WiFi Analyzer 硬件，当前实现以 ESP32-S31 为基线。
- 屏幕逻辑尺寸：480×480；顶部状态条占用约 44 像素，图表画布为 `(0,44)-(480,480)`。
- 构建体系：ESP-IDF + Free Pascal 交叉编译。
- 可移植性：UI 和 WiFi 扫描核心不得依赖 Mosaico 专用符号；设备相关代码集中在板级适配层和构建配置中。

### 2.2 功能规格

- STA-only WiFi 扫描，不创建 netif。
- 扫描结果进入 AP 注册表，最多保存 64 个 AP；每个 AP 保存最多 96 个历史样本。
- 以扫描快照为数据源，按最强信号排序后提供给图表和 UI。
- 当前版本以 2.4 GHz 扫描为主，支持中国区信道 12/13。
- 当前历史视图采用参考 `app.py` 的单个最强 BSSID 语义。

### 2.3 非功能规格

- UI 响应性是最高优先级。任何扫描、建模、存储或其他后台任务都不得干扰用户输入处理和图形绘制。
- 用户交互发生时，UI 必须立即恢复为最高调度优先级，优先完成输入处理、状态更新和必要绘制。
- 用户没有交互时，UI 进入被动绘制状态，其他任务可以占用执行位置；此时调度优先级可反转为后台任务优先，以提高扫描和建模效率。
- UI 线程不能被 WiFi 扫描阻塞；扫描结果必须通过线程安全的数据边界传递。
- 除因操作系统和底层驱动接口限制而不得不使用 C 或其他语言的部分外，其余代码必须使用 Free Pascal 实现。
- 扫描任务不强制绑定 CPU 核，由 FreeRTOS 调度；只有真机 profiling 证明必要时才调整。
- 不能使用 IDF 默认 `SINGLE_APP_LARGE` 的 1500 KiB factory 分区；必须使用 `partitions.csv` 中的 4 MiB factory 分区。
- FreeRTOS 至少提供 2 个 TLS 指针槽：槽 1 给 `fthreads`，槽 0 留给 ESP-IDF pthread/lwIP。

## 3. 可移植性边界与调度原则

### 3.1 两大核心模块的边界

UI 模块只依赖抽象的数据快照、显示帧缓冲和输入事件，不直接读取 WiFi 驱动内部状态。WiFi 扫描模块只依赖 ESP-IDF 的 WiFi 能力和计时/线程抽象，不直接调用 LVGL 或图表绘制。AP 模型是 WiFi 扫描任务向 UI 任务发布 AP 观测与历史数据的唯一应用数据纽带；两端通过线程安全的 APStore API 和独立快照交换数据，不共享驱动记录或内部可变存储。

设备适配层负责将具体硬件能力映射到上述接口，包括：

- 显示控制器、帧缓冲和背光；
- 触摸控制器和输入事件；
- ESP32 芯片型号、可用 WiFi 频段和区域信道；
- FreeRTOS/线程、计时器和 NVS；
- ESP-IDF component、CMake 和分区配置。

### 3.2 UI 响应优先

系统采用“交互优先、空闲让渡”的调度策略，而不是让后台任务长期占用固定的最高优先级：

1. 输入事件到达时，立即唤醒 UI，停止或让出可延迟的扫描、建模和低优先级绘制工作。
2. UI 先完成事件分发、交互状态更新和必要的增量绘制。
3. 没有输入时，UI 只根据数据 revision 被动刷新；扫描和建模任务获得更多执行机会。
4. 后台任务必须可暂停、可让步、可恢复，不能持有 UI 锁或在 UI 关键路径上执行阻塞操作。

这里的“优先级反转”是本项目定义的交互态/空闲态调度策略，不是允许传统意义上的锁优先级反转。任何共享资源仍必须使用明确的互斥、快照或消息传递机制。

## 4. 实现分析与模块详细设计

> 本章不是项目目的或项目输入，而是项目分析过程中产生的实现决策。后续实现应遵守这些决策；如果实际硬件或工具链迫使方案变化，应在 `AGENTS.md` 记录原因和验证结果。

### 4.1 模块间数据流

```text
esp_wifi_scan_start
        |
        v
  scanner.pas
        |
        v
  c_wifi.pas  --->  wifi_ap_record_t / scan snapshot
        |
        v
  apstore.pas  --->  AP registry + ring history + revision
        |
        v
  chartsmodel.pas
        |
        v
  chartplot.pas / chartdraw.pas
        |
        v
  appui.pas  --->  LVGL canvas / status bar / touch feedback
```

### 4.2 UI 模块详细设计

UI 模块以 LVGL 为显示和输入调度边界，以画布帧缓冲接收图表数据。`appui.pas` 负责状态条、触摸反馈、画布生命周期和 250 ms revision 检查；UI 不直接读取 WiFi 驱动状态，只消费 `apstore.pas` 提供的稳定快照。

图形部分采用纯 Free Pascal 实现：`chartdraw.pas` 提供 ARGB8888 的 `FillRect`、`BlendPixel`、`StrokeColumn`、`Line2`、`DashedVLine` 五个基础栅格原语；`chartplot.pas` 组合这些原语绘制坐标轴、曲线、标签和辅助线；`chartsmodel.pas` 将参考 `app.py` 的视图转录为参数化模型。只有 LVGL、显示控制器和触摸驱动等外部接口保留 C/驱动边界。

圆角屏决定了画布自身需要留出边距：图表坐标轴和文字不能贴近屏幕角落。全量重绘由 revision 驱动，未来若新增视图导致单帧预算超标，应改为按水平条带分步绘制，而不是阻塞 UI。

当前实现中图表绘制目标为约 10 ms 级，整画布 blit 实测约 40 ms；这些是 UI 模块实现分析得到的性能基线，不是项目目的。

### 4.3 WiFi 扫描模块详细设计

`scanner.pas` 使用 Free Pascal 的 `fthreads.BeginThread` 创建扫描任务；任务通过 `c_wifi.pas` 调用 ESP-IDF WiFi 扫描 API，采用 STA-only 配置、不创建 netif，按扫描周期获取 AP 记录。扫描任务不得调用 LVGL 或直接执行图形绘制。

`c_wifi.pas` 只保留 ESP-IDF C ABI 的必要声明和 shim；扫描控制、周期管理、错误传播和数据转换均由 Free Pascal 实现。WiFi 驱动提供的 C 结构体和常量必须通过编译探针绑定，不能手算布局。

### 4.4 AP 数据建模模块详细设计

#### AP 模型作为任务边界

WiFi 扫描任务负责把驱动返回的 AP 记录转换为 Pascal 类型后调用 `APStoreAdd`；UI 任务通过 `APStoreCopySorted` 获取独立快照，再从快照构造图表数据。用户触发清空/重扫时，UI 通过扫描模块的控制 API 发出请求，由该 API 清空 APStore；除此之外 UI 不直接修改 AP 条目。任务间不得直接传递 ESP-IDF `wifi_ap_record_t` 缓冲区、指向扫描任务内存的指针，或 APStore 内部数组的引用。

APStore 是 AP 扫描观测、最新状态和历史的唯一 AP 数据接口。写入和快照复制由同一个互斥量保护；UI 绘制期间只访问自己的快照副本，不持有 APStore 锁。`APStoreRevision` 是快照变化通知/重绘门控，不是另一个数据通道。

#### 数据结构与生命周期

- `TBssid`：6 字节 BSSID，是 AP 记录的身份键；相同 BSSID 的扫描结果更新同一条记录。
- `TAPEntry`：AP 模型中的一条记录，包含：
  - `bssid`：身份键。
  - `ssid`：最近一次观测到的 SSID；空字符串表示隐藏或未广播 SSID。
  - `channel`：最近一次观测到的主信道。
  - `second_chan`：辅助信道方向（`0`=无、`1`=Above/+2、`2`=Below/-2）。
  - `width_mhz`：信道带宽（20/40/80/160 MHz，由 `wifi_bandwidth_t` 与 `second` 映射）。
  - `rssi_hist[0..95]`：最多 96 个 `shortint` RSSI 样本的环形缓冲区；扫描更新追加最新样本，容量满后覆盖最旧样本。
  - `hist_head`、`hist_count`：环形缓冲区最旧样本位置及有效样本数；有效数据按 `(hist_head + i) mod AP_HIST_LEN` 从旧到新读取。
  - `last_seen_ms`：最近观测时间，用于判断该记录是否被当前扫描周期看见。
  - `color_idx`：稳定颜色槽索引；`AP_COLOR_NONE` 表示尚未获色。
  - `miss_count`：连续未被扫描到的周期数；连续两轮未见会移除记录。
- `TAPEntries`：调用 `APStoreCopySorted` 返回的动态数组，是调用方拥有的快照副本；按最新 RSSI 从强到弱排序，可在锁外安全消费。
- 容量上限为 64 条 AP 记录、每条 96 个 RSSI 样本；扫描驱动结构中未进入 AP 模型的字段不属于此数据契约。
- 当前实现中，新增 BSSID 遇到 64 条记录已满时，以 `last_seen_ms` 最早的记录为替换对象；替换必须遵守上文颜色槽回收契约。

`apstore.pas` 负责：

- 以 AP 标识注册或更新记录；
- 为每个 AP 维护固定容量的历史环；
- 通过互斥锁串行化写入、清空、清理、着色分配与快照复制；
- 递增 revision，作为 UI 是否需要重绘的门控；
- 生成按最新 RSSI 排序的副本快照，避免 UI 访问内部可变状态。

AP 着色契约：

- AP 的颜色必须绑定到 AP 记录，在该记录存续期间保持稳定，不随 RSSI 排名或绘制顺序变化。
- 调色板提供 8 个互斥颜色槽。每个扫描周期结束时，按最新 RSSI 排序检查前三名；其中尚未着色且最新 RSSI 不低于 -80 dBm 的 AP，各获得一次申请空闲色槽的机会。空槽优先使用最低编号。
- 没有空闲槽时，该 AP 本轮申请机会作废，但后续扫描周期仍可再次申请。未着色 AP 在信道图中使用共享中性灰。
- 任意原因移除 AP 记录时，必须回收其占用的颜色槽；释放的槽应能被后续符合条件的 AP 复用。
- 移除或替换记录后，在 APStore 互斥锁保护下按剩余记录重建颜色槽占用表；显式清空后占用表为空。重建不改变存活 AP 的颜色。
- 历史图最多绘制 6 个已着色 AP；AP 最新 RSSI 不低于 -80 dBm 且至少有两个历史样本时才可绘制。

### 4.5 板级适配与外部接口详细设计

`wifi_cfg_shim.c` 只处理 Free Pascal 无法直接表达或必须由 ESP-IDF/C++ 符号提供的边界：`WIFI_INIT_CONFIG_DEFAULT`、3 个 NVS C++ 符号和 LVGL 触摸反馈入口。除这些操作系统、驱动或 ABI 限制外，业务逻辑、状态机、数据结构和调度控制均使用 Free Pascal。

应用不会调用全局 `esp_board_manager_init()`；`boardlvgl` 只初始化 display_lcd、lcd_touch 和可选 brightness。该决策把 Mosaico 板级实现限制在适配层，避免 UI 和 WiFi 扫描模块依赖特定设备。

### 4.6 调度与并发详细设计

系统采用“交互优先、空闲让渡”的调度策略。输入事件到达时立即唤醒 UI，暂停或让出可延迟的扫描、建模和低优先级绘制工作；UI 完成事件分发、状态更新和必要的增量绘制后，后台任务恢复执行。没有输入时，UI 只根据数据 revision 被动刷新，扫描和建模任务获得更多执行机会。

后台任务必须可暂停、可让步、可恢复，不能持有 UI 锁或在 UI 关键路径上执行阻塞操作。这里的“优先级反转”是本项目定义的交互态/空闲态调度策略，不是允许传统意义上的锁优先级反转；共享资源仍使用明确的互斥、快照或消息传递机制。

## 5. 模块职责

| 路径 | 职责 |
|---|---|
| `src/chartdraw.pas` | ARGB8888 五个基础栅格原语。 |
| `src/chartplot.pas` | 将图表模型组合成坐标轴、曲线、标签和辅助线。 |
| `src/chartsmodel.pas` | 参考 `app.py` 的两类视图和参数化扫描快照数据。 |
| `src/apstore.pas` | 64 AP × 96 样本环、互斥锁、revision 和排序快照。 |
| `src/c_wifi.pas` | ESP-IDF WiFi 扫描 API、NVS、esp_timer 以及 C 数据布局绑定。 |
| `src/wifi_cfg_shim.c` | `WIFI_INIT_CONFIG_DEFAULT`、3 个 NVS C++ 符号和 LVGL 触摸反馈 shim。 |
| `src/scanner.pas` | STA-only 扫描任务和扫描周期控制。 |
| `src/appui.pas` | LVGL 状态条、触摸反馈、480×436 画布和 250 ms revision tick。 |
| `src/wifi_analyzer.pas` | 创建画布缓冲，初始化 WiFi，启动板级 LVGL、UI 和扫描任务。 |
| `src/` 适配边界 | 核心 UI/扫描代码与 Mosaico 板级代码分离；迁移到其他设备时优先替换显示、触摸、WiFi 能力和构建集成。 |
| `main/` | IDF C 锚点，仅用于构建树和组件归档，不进入 Pascal 镜像业务逻辑。 |
| `partitions.csv` | 4 MiB factory 分区，以及保持 NVS/PHY 偏移不变的分区布局。 |
| `esp-units.pas/` | 子模块：charts、boardlvgl、板级运行时和相关扩展。 |

## 6. ABI 与链接方法

### 6.1 稳定 C/Pascal ABI 转换层

ESP-IDF 的 `wifi_ap_record_t`、`wifi_scan_config_t` 等结构体布局随 IDF 版本变化，因此在 `src/wifi_cfg_shim.c` 中用目标工程的 IDF 头文件完成字段读取并转换为固定布局、无填充的 44 字节 `wa_ap_record_t` / `TWaApRecord`（全 1 字节成员，由 `_Static_assert(sizeof(wa_ap_record_t) == 44)` 保证）：

```text
sizeof(wa_ap_record_t) = 44  (all 1-byte fields, zero padding)
bssid[6]               @ 0
ssid[33]               @ 6
primary                @ 39
second_chan            @ 40  (0=none, 1=above, 2=below)
rssi                   @ 41  (int8_t)
width_mhz              @ 42  (20, 40, 80, 160)
authmode               @ 43
```

Pascal 侧 `c_wifi.pas` 直接使用强类型 `TWaApRecord` 成员访问，不再硬编码 IDF 内部字段偏移。

### 6.2 链接闭包

`idf.py pas` 固化了 display_lvgl、板包运行时、button/camera/video/codec/bq27220/i2c_bus/sccb、ledc/i2s/cam/ppa/spi、`esp_hal_*` peripheral signal、`esp_pm` 和完整 WiFi 栈的链接闭包。

普通归档由 L1 Pascal 单元使用 `{$linklib}` 放入 FPC 后对象组；`gen_bmgr_codes` 生成的 board runtime/factory 和 6 个 active subtype registration 对象由 CMake 按对象显式链接，避免 whole-archive 过早选中 BMGR 弱 fallback。

NVS C++ 侧只缺 3 个 `libstdc++` 符号，由 `wifi_cfg_shim.c` 以 asm 名转发 `malloc/free` 提供；不得为此链接 multilib `libstdc++`。

## 7. 构建与烧录

### 7.1 构建

```sh
# IDF 构建：产出归档树
. /mnt/storage/esp-idf-v6.1/export.sh
idf.py --preview build

# Pascal 构建：产出 src/wifi_analyzer.{elf,bin}
. /mnt/storage/fpc-cross/esp-cfg/env-6.1.sh && esp-env-esp32s31
idf.py --preview pas
```

工具链路径来自环境，不应写入项目脚本。`esp-env-esp32s31` 设置 `ESP_FPC_ROOT`、`ESP_TOOLCHAIN_BIN`、`ESP32_SDK_PROJECT`；`ESP_IDF_PATH` 用于定位每芯片 vendor blob（包括 `libcoexist.a`）。首次自举：

```sh
idf.py --preview set-target esp32s31
idf.py --preview bmgr -b esp_mosaico
```

### 7.2 烧录

```sh
esptool --chip esp32s31 --no-stub --port /dev/serial/by-id/<mosaico-port> \
  write-flash 0x8000 build/partition_table/partition-table.bin \
              0x10000 src/wifi_analyzer.bin
```

硬件纪律：

- `--no-stub` 必须保留，stub 上传在该链路会失败。
- 端口必须使用 `/dev/serial/by-id/`，且只能操作 Mosaico；应用态和 download 态名称不同，但都包含 eFuse MAC。
- 串口抓取使用 raw-fd，不要操作 DTR/RTS，避免触发 `usb_hs_console` 自动下载复位。
- 分段写入必须保留 NVS/PHY 数据；不要用填充合并镜像覆盖 `0x9000..0xffff`。

## 8. 已确定的设计决策

- 圆角屏：画布从 `(0,44)` 到 `(480,480)`，图表自身留出边距。
- UI 不阻塞：扫描在独立任务中运行，绘制由 revision 门控。
- 扫描不绑核：除非真机 profiling 证明需要，否则保持 FreeRTOS 自行调度。
- 新增 app 侧 L1 绑定（例如 `c_wifi`、LVGL timer/event-user-data 外部声明）放在 `src/`，不改子模块实现。
- 应用不会调用全局 `esp_board_manager_init()`；`boardlvgl` 只初始化 display_lcd、lcd_touch 和可选 brightness。
- Mosaico 是默认交付设备，源码可迁移到其他 ESP32 + ESP-IDF 工程；迁移时由使用者手动完成设备和构建适配，不把 Mosaico 细节泄漏到 UI/WiFi 核心模块。
- UI 交互态优先于所有后台工作，空闲态才让渡执行机会给扫描和建模。

## 9. 当前范围与后续方向

当前未完成：

- 历史视图仍只绘制最强 AP，尚未提供多 AP 选择或切换。
- 尚未接入 2.4/5/6 GHz 波段切换。
- 尚未接入点击信道后聚焦虚线。

这些事项属于产品输入范围的已知缺口；具体执行进度、验证结果和踩坑记录写入 `AGENTS.md`。
