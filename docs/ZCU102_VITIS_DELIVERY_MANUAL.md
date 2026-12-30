# QuantFPGAInference — ZCU102 Vitis 交付与测试手册

> 适用场景：**在笔记本上使用 Vitis 构建裸机测试程序（Standalone Application），通过 JTAG + UART 部署到 Lab 的 Xilinx ZCU102（`xczu9eg-ffvb1156-2-e`）上运行与验收**。  
> 数据合规说明：工程全部使用 **100% 合成横截面排名数据**，零包含任何 CRSP 或专有数据。

---

## 一、 交付物清单

| 类别 | 文件路径 / 获取方式 | 用途 | 大小 / 备注 |
| :--- | :--- | :--- | :--- |
| **Vitis 硬件平台（必选）** | `zcu102_deploy/quant_ml_zcu102.xsa`（从 GitHub Release 下载，或本机重新运行 TCL 生成） | 包含完整 PS+PL 硬件拓扑、SmartConnect、64-bit AXI DMA、`quant_ml_0` **及内嵌比特流（`-include_bit`）** | ~1.4 MB，`250 MHz` 零违例签核（`WNS = +0.445 ns`） |
| **FPGA 比特流（可选）** | `zcu102_deploy/quant_ml_zcu102.bit` | 若使用 Vivado Hardware Manager 单独烧录或 PYNQ 使用 | ~26.5 MB |
| **PYNQ 硬件描述（可选）** | `zcu102_deploy/quant_ml_zcu102.hwh` | 仅在 ZCU102 跑 PYNQ/Linux 时需要 | ~330 KB |
| **Vitis 裸机测试代码（必选）** | [zcu102_host/vitis_baremetal_main.c](../zcu102_host/vitis_baremetal_main.c) | Cortex-A53 PS 端 AXI-DMA 批处理与性能计数器测试程序 | 仓库内自带 |
| **PYNQ 回环脚本（可选）** | [zcu102_host/run_pynq_zcu102.py](../zcu102_host/run_pynq_zcu102.py) | 仅 Linux/PYNQ 环境跑 10,693 向量 bit-exact 回环时使用 | 仓库内自带 |
| **RTL 与仿真验证** | `rtl/`、`tb/`、`python/`、`tests/` | 完整可综合 SystemVerilog 源码、Python Oracle、自检 TB | 仓库内自带 |
| **Vivado 签核报告** | `vivado/reports/` | Artix-7 (`125 MHz`)、ZCU102 OOC (`300 MHz`)、ZCU102 Full BD (`250 MHz`) | 仓库内自带 |
| **一键构建脚本** | [vivado/build_zcu102_bd.tcl](../vivado/build_zcu102_bd.tcl) | 若需在 Vivado 中重新生成 `.xsa` / `.bit` / `.hwh` | 仓库内自带 |

> **建议带去 Lab 的最小文件包**：从仓库下载 `zcu102_host/vitis_baremetal_main.c` 与 GitHub Release 中的 `quant_ml_zcu102.xsa`（`.xsa` 已内嵌 `.bit`，Vitis 构建时无需单独拷 `.bit`）。

---

## 二、 笔记本与 Lab 硬件环境准备

### 2.1 软件环境（笔记本）
- **AMD Vitis™ 2026.1**（或同系列 Vitis Unified IDE；需包含 Zynq UltraScale+ `psu_cortexa53_0` Standalone BSP）
- 串口终端工具（任意其一）：Vitis 内置 Serial Terminal、Tera Term、PuTTY、MobaXterm 或 `screen`

### 2.2 硬件连接（Lab ZCU102）
1. **确认拨码开关 `SW6` 为 JTAG 启动模式**（ZCU102 丝印标有 `ON` / `OFF`）：
   - `SW6[1..4]` = **`ON, ON, ON, ON`**（`MODE[3:0] = 0000`，JTAG Boot）
   - 若 Lab 板卡默认是 SD 卡启动（`1110`），请先断电再拨到 JTAG 模式，记录原位置以便实验结束还原。
2. 连接 **电源适配器（12V）**，暂不打开电源开关。
3. 连接两根 USB 线到笔记本：
   - **JTAG 口**：`J2`（Digilent USB-to-JTAG Micro-USB）
   - **USB-UART 口**：`J83`（CP2108 四路 USB-to-UART Micro-USB）
4. 打开 ZCU102 电源开关，等待 `DONE`/电源指示灯稳定。
5. 在笔记本设备管理器查看新增的 **4 个 COM 口**，通常**最小编号或第 1 个接口（Interface 0）**为 PS `UART0`（`psu_uart_0`）。
6. 打开串口终端，参数配置为：
   - 波特率：**`115200`**
   - 数据位：`8` / 停止位：`1` / 校验位：`None` / 流控：`None`

---

## 三、 笔记本 Vitis Build 与运行流程

> 以下步骤适用于 **Vitis Unified IDE (2024.x–2026.1)**。

### Step 1：创建工作空间与 Platform 工程
1. 启动 Vitis，选择一个新的英文路径工作空间（如 `C:\vitis_ws\quant_ml`）。
2. 点击 **File → New Component → Platform**。
3. 设置组件名：`zcu102_quant_platform`，点击 **Next**。
4. 在 **Hardware Design** 选择 **Browse**，选中交付包中的 **`quant_ml_zcu102.xsa`**。
5. 系统自动识别：
   - Operating System: **`standalone`**
   - Processor: **`psu_cortexa53_0`**
6. 点击 **Finish**。
7. 在左侧 Flow 面板点击 **Build** 构建 Platform 组件，确认底部控制台显示 `Build Finished successfully`。

### Step 2：创建 Standalone Application 工程
1. 点击 **File → New Component → Application**。
2. 设置组件名：`quant_ml_app`，点击 **Next**。
3. **Select Platform** 选择刚刚构建好的 `zcu102_quant_platform`，点击 **Next**。
4. Domain 选择 `standalone_psu_cortexa53_0`，点击 **Next**。
5. 模板选择 **Empty Application (C)**，点击 **Finish**。

### Step 3：导入测试源码并确认 BSP/宏兼容
1. 将仓库中的 **`zcu102_host/vitis_baremetal_main.c`** 复制到 `quant_ml_app/src/` 目录下（或右键 `src` → **Import → Files**）。
2. > **提示（Vitis Unified SDT 兼容性）**：`vitis_baremetal_main.c` 已内置 `#ifdef SDT` 自动兼容逻辑，会优先使用 `XPAR_XAXIDMA_0_BASEADDR`（Unified IDE / SDT），在旧版 Classic Vitis 下自动回退至 `XPAR_AXIDMA_0_DEVICE_ID`。只需确认 `XPAR_QUANT_ML_0_BASEADDR` 与 Platform `xparameters.h` 中导出值一致（默认回退为 `0xA0010000U`）。
3. 确认 `quant_ml_app` 链接器脚本（`lscript.ld`）的 `.bss` / `.data` 放在 **DDR (`psu_ddr_0_MEM_0`)** 中（默认已满足，`tx_buf` + `rx_buf` 共约 `196 KB`）。
4. 在左侧 Flow 面板点击 **Build**，确认 0 Error。

### Step 4：通过 JTAG 下载并运行
1. 在左侧 Flow 面板选中 `quant_ml_app`，点击 **Run**（或 **Debug**）旁的设置图标打开 **Launch Configuration**：
   - Target Connection: **`Local`**（确保能看到 ZCU102 的 JTAG 链路）
   - 勾选 **`Reset entire system`**
   - 勾选 **`Program FPGA`**（自动加载 `.xsa` 内嵌的 `quant_ml_zcu102.bit`）
   - 勾选 **`Run psu_init`**
   - Application: 指向 `quant_ml_app/build/quant_ml_app.elf`
2. 先确保串口终端已连接，再点击 **Run**。

---

## 四、 完整测试与验收流程

### 4.1 预期 UART 输出（冒烟 + DMA 批处理）

正常运行时，UART 串口（`115200 8N1`）会打印类似以下内容：

```text
[ZCU102] quant_ml_0 STATUS=0x13200900 (Nf=19, Ntrees=32, Lat=9 cyc)
[ZCU102] DMA Done: 4096 samples in XX.XX us (XX.XX M scores/s) | cycles=XXXX | sat=0 | score[0]=...
```

### 4.2 逐项验收清单（Acceptance Checklist）

| 编号 | 测试项 | 操作方法 | 通过标准（Pass Criteria） |
| :--- | :--- | :--- | :--- |
| **T1** | **本地 Python 单测与量化门禁 G1** | 笔记本/开发机执行 `python python/train_synthetic_model.py && python python/quantize_and_oracle.py && python python/compile_xgb_to_sv.py && pytest -v` | `pytest` 3/3 passed；Blend Spearman **`> 0.998`**（实测 `1.000000`），IC 保留率 **`> 99.5%`**（实测 `100.000%`） |
| **T2** | **RTL Bit-Exact 仿真门禁 G2** | 运行 GitHub Actions CI（Verilator）或本地 Vivado XSim（`tb_quant_ml_top` & `tb_quant_ml_zcu102_axis64`） | **`10,693` 组向量 `0` LSB mismatches**，含随机反压与 40 拍连续停顿 |
| **T3** | **ZCU102 硬件识别与寄存器冒烟** | 上板运行 `quant_ml_app.elf`，检查串口首行 `STATUS` | `STATUS = 0x13200900`：`Nf=19`, `Ntrees=32`, `Lat=9 cyc`, `sat_sticky=0` |
| **T4** | **AXI-DMA 4096 样本批处理测试** | 同上，检查串口第二行 | **不卡死**、`hw_samples == 4096`、`sat == 0`、`DMA Done` 正常打印有效吞吐率（受 64-bit DMA 5-beat/样本限制，理论上限 `50 M scores/s @ 250 MHz`，含 cache/DMA 启动开销实测会略低） |
| **T5** | **硬件计数器一致性检查（进阶）** | 在 `vitis_baremetal_main.c` 中读出 `REG_PERF_CYCLES` (`0x10`)、`REG_PERF_SAMPLE` (`0x14`)、`REG_PERF_SAT` (`0x18`) | 每次写 `REG_CTRL = 0x35U` 清零后重新跑批，`PERF_SAMPLE` 严格等于 `N_SAMPLES`（4096） |
| **T6** | **AXI4-Lite 热更新与饱和标志测试（进阶）** | 通过 `Xil_Out32` 写 `BLEND_ALPHA = 32768`、`RIDGE_BIAS = 32767`、`RIDGE_W0 = 16384`、`CTRL = 0x30`，送入 `x[0] = 16384` | 输出 `score == 32767`、输出 bit 48 `sat_flag == 1`、`REG_STATUS[0] == 1` (`sat_sticky`) |
| **T7** | **10,693 向量真机 Bit-Exact 回环（可选/PYNQ）** | 若 Lab 板卡运行 PYNQ/Linux，拷贝 `.bit`、`.hwh`、`stimulus.hex`、`expected.hex` 和 `run_pynq_zcu102.py` 后执行 `sudo python3 run_pynq_zcu102.py` | 打印 `Verified 10693 vectors | Mismatches = 0` |

### 4.3 寄存器速查（用于 Debug / 进阶测试）

| 偏移 | 名称 | 权限 | 字段说明 |
| :--- | :--- | :---: | :--- |
| `0x00` | `CTRL` | R/W | `[0]` `ema_enable`, `[3:1]` `ema_shift_k`, `[4]` `ema_clear` (W1P), `[5]` `cnt_clear` (W1P) |
| `0x04` | `STATUS` | RO | `[0]` `sat_sticky`, `[15:8]` `PIPE_LATENCY (9)`, `[23:16]` `N_TREES (32)`, `[31:24]` `NUM_FEATURES (19)` |
| `0x08` | `BLEND_ALPHA` | R/W | `[15:0]` unsigned `Q1.15` 融合权重 `α ∈ [0, 32768]` |
| `0x0C` | `RIDGE_BIAS` | R/W | `[15:0]` signed `Q4.12` Ridge 偏置 |
| `0x10` | `PERF_CYCLES` | RO | 32-bit 自由运行周期计数器 |
| `0x14` | `PERF_SAMPLES` | RO | 32-bit 已完成 `m_axis` 输出样本计数 |
| `0x18` | `PERF_SAT` | RO | 32-bit 饱和输出计数 |
| `0x20..0x68` | `RIDGE_W[0..18]` | R/W | `[15:0]` signed `Q1.15` Ridge 权重（步长 4 字节） |

---

## 五、 常见故障排查（Troubleshooting）

| 现象 | 可能原因 | 解决方法 |
| :--- | :--- | :--- |
| 编译报 `XPAR_AXIDMA_0_DEVICE_ID` 未定义 | Vitis 2024+ / 2026.1 Unified IDE 使用 SDT 流程 | 改用 `XAxiDma_LookupConfig(XPAR_XAXIDMA_0_BASEADDR)` |
| 读出 `STATUS = 0x00000000` 或总线挂死 | FPGA 未正确烧录 / `quant_ml_0` 基地址不匹配 | 确认 Launch Config 勾选了 **Program FPGA** 与 **Run psu_init**；核对 Platform 生成的 `xparameters.h` 中的 `XPAR_QUANT_ML_0_BASEADDR` |
| `XAxiDma_Busy` 一直卡死 | 输入字节数不是 40 字节（5×8B）整数倍，或未正确触发 `tlast` | 确认 `tx_buf` 长度为 `N_SAMPLES * 5` 个 `uint64_t`（`N_SAMPLES * 40` 字节），且每次 `SimpleTransfer` 先启动 `DEVICE_TO_DMA` 再启动 `DMA_TO_DEVICE` |
| 串口没有任何输出 | 选错 COM 口 / 波特率非 `115200` / 启动模式非 JTAG | 检查 4 个新增 COM 口中的 `UART0`；确认 `SW6` 全 `ON`（JTAG）；重新运行并勾选 `Reset entire system` |
| DMA 回来数据全为 0 或旧数据 | ARM Cortex-A53 DCache 未刷新/失效 | 确保传输前调用 `Xil_DCacheFlushRange`（tx）与 `Xil_DCacheInvalidateRange`（rx），传输完成后再调用一次 `Xil_DCacheInvalidateRange`（rx） |

---

## 六、 附录：如需重新生成 `.xsa` / `.bit` / `.hwh`

```bash
# 1. 重新训练合成模型并生成 SV 与测试向量
python python/train_synthetic_model.py
python python/quantize_and_oracle.py
python python/compile_xgb_to_sv.py

# 2. 重新生成 ZCU102 完整 PS+PL Bitstream + XSA + HWH（默认 250 MHz）
vivado -mode batch -nojournal -nolog -source vivado/build_zcu102_bd.tcl -tclargs 250
```

产出文件将自动写入 `zcu102_deploy/`。

---

## 七、 实验结果回填模板（跑完后可填入 README）

- 日期 / 操作人：`<YYYY-MM-DD>` / `<Name>`
- Vitis 版本：`<e.g. Vitis 2026.1>`
- ZCU102 串口 `STATUS`：`0x________`
- `DMA Done`：`____ samples in ____ us (____ M scores/s) | sat=___ | score[0]=___`
- 是否通过 T3–T5：`[ ] PASS  [ ] FAIL`
- 备注 / 遇到的问题：`<Notes>`
