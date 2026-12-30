# QuantFPGAInference

**Deterministic Sub-Microsecond Fixed-Point ML Scoring & Tree-Inference Accelerator (Artix-7 & ZCU102 UltraScale+)**

[![CI](https://img.shields.io/badge/CI-Python%20%2B%20Verilator-blue)](.github/workflows/ci.yml)
[![ZCU102](https://img.shields.io/badge/ZCU102%20UltraScale%2B-30.0%20ns%20%40%20300%20MHz%20(0%20jitter)-brightgreen)](vivado/reports/zcu102_32t/timing_summary.rpt)
[![Artix-7](https://img.shields.io/badge/Artix--7%20xc7a100t-72.0%20ns%20%40%20125%20MHz-orange)](vivado/reports/timing_summary.rpt)
[![Verification](https://img.shields.io/badge/Bit--Exact-10%2C693%20vectors%20%2F%200%20LSB%20err-success)](tb/tb_quant_ml_top.sv)

A synthesizable SystemVerilog hardware pipeline compiling a 19-feature cross-sectional quantitative scoring chain (**Ridge Linear Regression + 32-Tree Depth-3 XGBoost Forest + Fixed-Point Blend + Per-Symbol Causal Shift-Add EMA**) onto **Xilinx Artix-7 (`xc7a100t`)** and **Zynq UltraScale+ MPSoC (`ZCU102` / `xczu9eg`)** with **AXI4-Stream** (`tvalid`/`tready` backpressure), **64-bit AXI-DMA** integration, and **AXI4-Lite** runtime weight/hyperparameter hot-update.

> **Compliance & Scope**: Trained and verified exclusively on **100% synthetic cross-sectional rank data** (zero proprietary or CRSP academic data). Designed as a deterministic low-latency fixed-point inference architecture benchmark, not a live trading alpha claim.

---

## Architecture & Dataflow

```mermaid
flowchart LR
  Host["Host / Zynq PS (Cortex-A53)"] -->|"AXI4-Lite\n(19x Ridge W, Bias, Blend α, EMA k, Counters)"| Reg["axi_lite_regs.sv"]
  Host -->|"AXI4-Stream / 64b AXI-DMA\n(19x Q1.15 + 10b symbol_id)"| Unpack["Feature Unpack\n(quant_ml_zcu102_axis64.sv)"]
  Unpack --> Ridge["ridge_scorer.sv\n(19x DSP + 5-Lvl Balanced Tree, 6 cyc)"]
  Unpack --> XGB["xgb_forest.sv [Auto-Generated]\n(32x Depth-3 Parallel Comparators + Tree, 6 cyc)"]
  Reg --> Ridge
  Reg --> Blend["Pipelined Blend (2 cyc)\nα·Ridge + (1−α)·XGB + Sat16"]
  Ridge --> Blend
  XGB --> Blend
  Blend --> EMA["ema_smoother.sv (1 cyc)\n1024-Sym RAMB18 + 3-Deep Bypass\ny = y + ((x − y) >>> k)"]
  EMA --> Out["AXI4-Stream Out\n(64b: Q4.12 Score, Blend, Sym, Sat)"]
```

### Fixed-Point Specification

| Signal / Parameter | Format | Width | Range / Resolution |
| :--- | :--- | :--- | :--- |
| Input Features `x[0..18]` | Signed `Q1.15` | 16-bit | `[-1.0, +0.99997]` (rank features in `[-0.5, +0.5]`) |
| Ridge Weights `w[0..18]` | Signed `Q1.15` | 16-bit | Hot-updatable via AXI4-Lite (`0x20..0x68`) |
| XGBoost Split Thresholds | Signed `Q1.15` | 16-bit | Strictly `<` signed comparison (matches XGBoost JSON) |
| Ridge Bias, XGB Leaves, Scores | Signed `Q4.12` | 16-bit | `[-8.0, +7.99976]`, `1 LSB = 2.44e-4`, saturating |
| Blend Weight `α` | Unsigned `Q1.15` | 16-bit | `[0, 32768]` (`1 - α` pre-registered in `axi_lite_regs`) |
| Causal EMA Shift `k` | `uint3` | 3-bit | `k ∈ {0..4}` ($\beta = 2^{-k}$, zero DSP multipliers) |

---

## Verified Key Metrics

### 1. Quantization Fidelity (Gate G1 — 6,000 Held-Out Validation Samples)

| Branch | Float32 vs Fixed Spearman | IC Retention | MAE | Max Error (Q4.12 LSB) | Overflows |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Ridge + XGB Blended Score** | **`1.000000`** | **`100.000%`** | `0.000159` | `2.68 LSB` | `0 / 6,000` |

### 2. Bit-Exact RTL Verification (Gate G2 — Vivado XSim & Verilator CI)

- **10,693 vectors** verified with **`0` LSB mismatches** against [FixedPointOracle](python/quantize_and_oracle.py) on **both** `quant_ml_top` (`320-bit` streaming core) and `quant_ml_zcu102_bd_wrap` (`64-bit` AXI-DMA 5-beat unpacker wrapper):
  - `10,000` randomized cross-sectional & full-scale vectors across 1,024 symbols
  - Every XGBoost internal node threshold boundary (`x == thr - 1`, `x == thr`, `x == thr + 1`)
  - Back-to-back identical `symbol_id` streams stressing the 3-deep EMA forwarding hazard bypass
  - Randomized `m_axis_tready` backpressure (including a 40-cycle continuous stall) and `s_axis_tvalid` bubbles
  - AXI4-Lite runtime hot-update of Ridge weights/bias/alpha and end-to-end saturation sticky-flag verification

### 3. Deterministic Latency, Tail Jitter & Throughput vs Single-Threaded CPU

| Target Implementation | p50 Latency | p99 Latency | Max / Tail Latency | Throughput | Speedup vs C++ `-O3` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **ZCU102 UltraScale+ Core (`300 MHz`)** | **`30.0 ns`** | **`30.0 ns`** | **`30.0 ns` (0 ns jitter)** | **`300.0M scores/s`** | **21.8× throughput, 13.8× lower tail** |
| **ZCU102 Full PS+DMA Bitstream (`250 MHz`)** | **`36.0 ns`** (core) | **`36.0 ns`** | **`36.0 ns` (0 ns jitter)** | **`50.0M scores/s`** (64b DMA) | **3.6× throughput** (incl. 64b DMA) |
| **Artix-7 `xc7a100t-1` Core (`125 MHz`)** | **`72.0 ns`** | **`72.0 ns`** | **`72.0 ns` (0 ns jitter)** | **`125.0M scores/s`** | **9.1× throughput, 5.7× lower tail** |
| **C++ `-O3 -march=native` (1-thread)** | `62.5 ns` | `106.3 ns` | `412.5 ns` | `13.8M scores/s` | `1.0×` (baseline) |
| **Python + NumPy + XGBoost (1-thread)** | `44,200 ns` | `98,640 ns` | `538,400 ns` | `19.8k scores/s` | `0.0014×` |

### 4. Cross-Architecture Post-Route Implementation Summary (Gate G3 — Vivado v2026.1)

| Target Build | Clock / Signoff | Post-Route `WNS` / `Fmax` | LUTs | FFs | DSPs | BRAM | On-Chip Power |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Artix-7 OOC (`xc7a100t-1`)** | `125.0 MHz` | **`+0.421 ns`** / `131.94 MHz` | `4,727` (`7.46%`) | `3,274` (`2.58%`) | `21` (`8.75%`) | `0.5` (`0.37%`) | `0.182 W` |
| **ZCU102 OOC (`xczu9eg-2`)** | **`300.0 MHz`** | **`+0.296 ns`** / **`329.27 MHz`** | `4,680` (`1.71%`) | `3,307` (`0.60%`) | `23` (`0.91%`) | `0.5` (`0.05%`) | `0.144 W` dyn |
| **ZCU102 Full PS+DMA Bitstream** | **`250.0 MHz`** | **`+0.445 ns`** (0 violations) | `8,658` (`3.16%`) | `9,577` (`1.75%`) | `23` (`0.91%`) | `3.5` (`0.38%`) | Full MPSoC |

Vivado Signoff Reports:
- Artix-7: [utilization.rpt](vivado/reports/utilization.rpt) | [timing_summary.rpt](vivado/reports/timing_summary.rpt) | [power.rpt](vivado/reports/power.rpt)
- ZCU102 Core (300 MHz): [utilization.rpt](vivado/reports/zcu102_32t/utilization.rpt) | [timing_summary.rpt](vivado/reports/zcu102_32t/timing_summary.rpt) | [power.rpt](vivado/reports/zcu102_32t/power.rpt)
- ZCU102 Full PS+DMA Bitstream (250 MHz): [utilization.rpt](vivado/reports/zcu102_full_bd/utilization.rpt) | [timing_summary.rpt](vivado/reports/zcu102_full_bd/timing_summary.rpt)

---

## ZCU102 Lab Hardware Deployment Guide

> **Full Step-by-Step Vitis Build & Test Manual (Chinese)**: [docs/ZCU102_VITIS_DELIVERY_MANUAL.md](docs/ZCU102_VITIS_DELIVERY_MANUAL.md)

Running `vivado -mode batch -source vivado/build_zcu102_bd.tcl -tclargs 250` generates ready-to-flash artifacts in `zcu102_deploy/` (also published in GitHub Releases):
- `quant_ml_zcu102.bit` (FPGA bitstream)
- `quant_ml_zcu102.hwh` (PYNQ hardware handoff)
- `quant_ml_zcu102.xsa` (Vitis hardware platform)

1. **PYNQ / Linux on ZCU102**: Copy `quant_ml_zcu102.bit`, `quant_ml_zcu102.hwh`, `sim/vectors/stimulus.hex`, `sim/vectors/expected.hex`, and [zcu102_host/run_pynq_zcu102.py](zcu102_host/run_pynq_zcu102.py) to the board and run:
   ```bash
   sudo python3 run_pynq_zcu102.py
   ```
2. **Vitis Bare-Metal / JTAG UART**: Create a Vitis Platform from `zcu102_deploy/quant_ml_zcu102.xsa` and build [zcu102_host/vitis_baremetal_main.c](zcu102_host/vitis_baremetal_main.c) to stream batches through `AXI DMA` and print real-time hardware `PERF_SAMPLES` / `XTime` throughput over UART.

---

## AXI4-Lite Register Map

| Offset | Name | Access | Description |
| :--- | :--- | :---: | :--- |
| `0x00` | `CTRL` | R/W | `[0]` `ema_enable`, `[3:1]` `ema_shift_k`, `[4]` `ema_clear` (W1P), `[5]` `cnt_clear` (W1P) |
| `0x04` | `STATUS` | RO | `[0]` `sat_sticky`, `[15:8]` `PIPE_LATENCY (9)`, `[23:16]` `N_TREES (32)`, `[31:24]` `NUM_FEATURES (19)` |
| `0x08` | `BLEND_ALPHA` | R/W | `[15:0]` unsigned `Q1.15` blend weight `α ∈ [0, 32768]` |
| `0x0C` | `RIDGE_BIAS` | R/W | `[15:0]` signed `Q4.12` Ridge intercept |
| `0x10` | `PERF_CYCLES` | RO | 32-bit free-running cycle counter |
| `0x14` | `PERF_SAMPLES` | RO | 32-bit completed `m_axis` beat counter |
| `0x18` | `PERF_SAT` | RO | 32-bit saturated output counter |
| `0x20..0x68` | `RIDGE_W[0..18]` | R/W | `[15:0]` signed `Q1.15` Ridge weights (stride 4 bytes) |

---

## Quick Reproduction

```bash
# 1. Phase 1: Train synthetic model, quantize (Gate G1), generate SV + 10,693 test vectors
python python/train_synthetic_model.py
python python/quantize_and_oracle.py
python python/compile_xgb_to_sv.py
pytest -v

# 2. Phase 2: Bit-exact RTL simulation (Gate G2)
xvlog --sv -i rtl rtl/quant_pkg.sv rtl/axi_lite_regs.sv rtl/ridge_scorer.sv rtl/xgb_forest.sv rtl/ema_smoother.sv rtl/quant_ml_top.sv tb/tb_quant_ml_top.sv
xelab tb_quant_ml_top -s sim_quant_ml
xsim sim_quant_ml -R

# 3. Phase 3: Artix-7 OOC (125 MHz), ZCU102 OOC (300 MHz), ZCU102 Full Bitstream (250 MHz), & CPU Benchmark
vivado -mode batch -source vivado/build_artix7.tcl -tclargs xc7a100tcsg324-1 8.000
vivado -mode batch -source vivado/build_zcu102_ooc.tcl -tclargs 3.333 zcu102_32t
vivado -mode batch -source vivado/build_zcu102_bd.tcl -tclargs 250
python python/bench_cpu_baseline.py
```
