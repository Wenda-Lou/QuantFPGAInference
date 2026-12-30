"""PYNQ / Linux Host Verification & Benchmark Script for ZCU102 Hardware.

Copy `zcu102_deploy/` (`quant_ml_zcu102.bit`, `quant_ml_zcu102.hwh`) and
`sim/vectors/` (`stimulus.hex`, `expected.hex`) to the ZCU102 board, then run:
    sudo python3 run_pynq_zcu102.py
"""

from __future__ import annotations

import time
from pathlib import Path

import numpy as np
from pynq import Overlay, allocate

REG_CTRL        = 0x00
REG_STATUS      = 0x04
REG_BLEND_ALPHA = 0x08
REG_RIDGE_BIAS  = 0x0C
REG_PERF_CYCLES = 0x10
REG_PERF_SAMPLE = 0x14
REG_PERF_SAT    = 0x18


def load_hex_vectors(stim_path: Path, exp_path: Path) -> tuple[np.ndarray, np.ndarray]:
    stim_lines = [ln.strip() for ln in stim_path.read_text().splitlines() if ln.strip()]
    exp_lines = [ln.strip() for ln in exp_path.read_text().splitlines() if ln.strip()]
    n = len(stim_lines)
    assert n == len(exp_lines)

    # Each 320-bit stimulus line = 5 x uint64 words (little-endian word order matching SV slice)
    tx_u64 = np.zeros((n, 5), dtype=np.uint64)
    exp_score = np.zeros(n, dtype=np.int16)
    exp_blend = np.zeros(n, dtype=np.int16)
    exp_sat = np.zeros(n, dtype=np.uint8)

    for i, (s_hex, e_hex) in enumerate(zip(stim_lines, exp_lines)):
        val_s = int(s_hex, 16)
        for b in range(5):
            tx_u64[i, b] = (val_s >> (b * 64)) & 0xFFFFFFFFFFFFFFFF
        val_e = int(e_hex, 16)
        exp_blend[i] = np.int16(np.uint16((val_e >> 32) & 0xFFFF))
        exp_score[i] = np.int16(np.uint16((val_e >> 48) & 0xFFFF))
        exp_sat[i] = (val_e >> 64) & 0x1

    return tx_u64.reshape(-1), np.stack([exp_score, exp_blend, exp_sat], axis=1)


def main() -> None:
    ol = Overlay("quant_ml_zcu102.bit")
    dma = ol.axi_dma_0
    regs = ol.quant_ml_0

    status = regs.read(REG_STATUS)
    nf = (status >> 24) & 0xFF
    nt = (status >> 16) & 0xFF
    lat = (status >> 8) & 0xFF
    print(f"[ZCU102] Connected! STATUS=0x{status:08x} (Nf={nf}, Ntrees={nt}, Latency={lat} cyc)")

    tx_data, exp = load_hex_vectors(Path("stimulus.hex"), Path("expected.hex"))
    n_vec = len(exp)

    in_buf = allocate(shape=(len(tx_data),), dtype=np.uint64)
    out_buf = allocate(shape=(n_vec,), dtype=np.uint64)
    in_buf[:] = tx_data

    # Reset EMA state & perf counters (ema_en=1, k=2, ema_clear=1, cnt_clear=1)
    regs.write(REG_CTRL, 0x35)

    t0 = time.perf_counter()
    dma.recvchannel.transfer(out_buf)
    dma.sendchannel.transfer(in_buf)
    dma.sendchannel.wait()
    dma.recvchannel.wait()
    t1 = time.perf_counter()

    hw_cycles = regs.read(REG_PERF_CYCLES)
    hw_samples = regs.read(REG_PERF_SAMPLE)
    hw_sat = regs.read(REG_PERF_SAT)

    got_score = (out_buf & np.uint64(0xFFFF)).astype(np.uint16).view(np.int16)
    got_blend = ((out_buf >> np.uint64(16)) & np.uint64(0xFFFF)).astype(np.uint16).view(np.int16)
    got_sat = ((out_buf >> np.uint64(48)) & np.uint64(0x1)).astype(np.uint8)

    mismatches = int(
        np.sum((got_score != exp[:, 0]) | (got_blend != exp[:, 1]) | (got_sat != exp[:, 2]))
    )
    elapsed_us = (t1 - t0) * 1e6
    eff_msps = n_vec / (t1 - t0) / 1e6

    print(f"[ZCU102] Verified {n_vec} vectors | Mismatches = {mismatches}")
    print(f"[ZCU102] End-to-End DMA Batch Time = {elapsed_us:.1f} us ({eff_msps:.2f} M scores/s incl. PS DMA)")
    print(f"[ZCU102] HW Counters: samples={hw_samples}, sat={hw_sat}, cycles={hw_cycles}")
    assert mismatches == 0, f"Bit-exact check failed with {mismatches} mismatches!"
    print("[ZCU102] PASS — 100% Bit-Exact on Real UltraScale+ Hardware!")


if __name__ == "__main__":
    main()
