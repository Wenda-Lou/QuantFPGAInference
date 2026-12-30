/*
 * Bare-Metal Vitis Standalone Host Test for ZCU102 (Cortex-A53 PS + AXI DMA + quant_ml_0)
 * Build in Vitis using exported `zcu102_deploy/quant_ml_zcu102.xsa`.
 */
#include <stdint.h>
#include <stdio.h>
#include "xaxidma.h"
#include "xil_cache.h"
#include "xil_io.h"
#include "xparameters.h"
#include "xtime_l.h"

#ifndef XPAR_QUANT_ML_0_BASEADDR
#define XPAR_QUANT_ML_0_BASEADDR 0xA0010000U
#endif

#define REG_CTRL        0x00U
#define REG_STATUS      0x04U
#define REG_PERF_CYCLES 0x10U
#define REG_PERF_SAMPLE 0x14U
#define REG_PERF_SAT    0x18U

#define N_SAMPLES 4096U

static uint64_t tx_buf[N_SAMPLES * 5U] __attribute__((aligned(64)));
static uint64_t rx_buf[N_SAMPLES]      __attribute__((aligned(64)));

int main(void) {
    XAxiDma dma;
#ifdef SDT
    XAxiDma_Config *cfg = XAxiDma_LookupConfig(XPAR_XAXIDMA_0_BASEADDR);
#elif defined(XPAR_AXIDMA_0_DEVICE_ID)
    XAxiDma_Config *cfg = XAxiDma_LookupConfig(XPAR_AXIDMA_0_DEVICE_ID);
#else
    XAxiDma_Config *cfg = XAxiDma_LookupConfig(XPAR_XAXIDMA_0_BASEADDR);
#endif
    if (!cfg || XAxiDma_CfgInitialize(&dma, cfg) != XST_SUCCESS) {
        printf("[ERR] AXI DMA init failed\r\n");
        return -1;
    }

    uint32_t status = Xil_In32(XPAR_QUANT_ML_0_BASEADDR + REG_STATUS);
    printf("[ZCU102] quant_ml_0 STATUS=0x%08lx (Nf=%lu, Ntrees=%lu, Lat=%lu cyc)\r\n",
           (unsigned long)status,
           (unsigned long)((status >> 24) & 0xFFU),
           (unsigned long)((status >> 16) & 0xFFU),
           (unsigned long)((status >> 8) & 0xFFU));

    /* Populate synthetic Q1.15 rank features */
    uint32_t s = 0x12345678U;
    for (uint32_t i = 0; i < N_SAMPLES; ++i) {
        int16_t f[19];
        for (int j = 0; j < 19; ++j) {
            s = s * 1664525U + 1013904223U;
            f[j] = (int16_t)((int32_t)(s >> 17) - 16384);
        }
        uint16_t sym = (uint16_t)(i & 1023U);
        tx_buf[i * 5 + 0] = ((uint64_t)(uint16_t)f[0]) | ((uint64_t)(uint16_t)f[1] << 16) |
                            ((uint64_t)(uint16_t)f[2] << 32) | ((uint64_t)(uint16_t)f[3] << 48);
        tx_buf[i * 5 + 1] = ((uint64_t)(uint16_t)f[4]) | ((uint64_t)(uint16_t)f[5] << 16) |
                            ((uint64_t)(uint16_t)f[6] << 32) | ((uint64_t)(uint16_t)f[7] << 48);
        tx_buf[i * 5 + 2] = ((uint64_t)(uint16_t)f[8]) | ((uint64_t)(uint16_t)f[9] << 16) |
                            ((uint64_t)(uint16_t)f[10] << 32) | ((uint64_t)(uint16_t)f[11] << 48);
        tx_buf[i * 5 + 3] = ((uint64_t)(uint16_t)f[12]) | ((uint64_t)(uint16_t)f[13] << 16) |
                            ((uint64_t)(uint16_t)f[14] << 32) | ((uint64_t)(uint16_t)f[15] << 48);
        tx_buf[i * 5 + 4] = ((uint64_t)(uint16_t)f[16]) | ((uint64_t)(uint16_t)f[17] << 16) |
                            ((uint64_t)(uint16_t)f[18] << 32) | ((uint64_t)sym << 48);
    }

    Xil_DCacheFlushRange((UINTPTR)tx_buf, sizeof(tx_buf));
    Xil_DCacheInvalidateRange((UINTPTR)rx_buf, sizeof(rx_buf));

    /* Clear EMA & perf counters */
    Xil_Out32(XPAR_QUANT_ML_0_BASEADDR + REG_CTRL, 0x35U);

    XTime t0, t1;
    XTime_GetTime(&t0);
    XAxiDma_SimpleTransfer(&dma, (UINTPTR)rx_buf, sizeof(rx_buf), XAXIDMA_DEVICE_TO_DMA);
    XAxiDma_SimpleTransfer(&dma, (UINTPTR)tx_buf, sizeof(tx_buf), XAXIDMA_DMA_TO_DEVICE);
    while (XAxiDma_Busy(&dma, XAXIDMA_DMA_TO_DEVICE)) {}
    while (XAxiDma_Busy(&dma, XAXIDMA_DEVICE_TO_DMA)) {}
    XTime_GetTime(&t1);

    Xil_DCacheInvalidateRange((UINTPTR)rx_buf, sizeof(rx_buf));

    double elapsed_us = 1.0e6 * (double)(t1 - t0) / (double)COUNTS_PER_SECOND;
    uint32_t hw_cycles  = Xil_In32(XPAR_QUANT_ML_0_BASEADDR + REG_PERF_CYCLES);
    uint32_t hw_samples = Xil_In32(XPAR_QUANT_ML_0_BASEADDR + REG_PERF_SAMPLE);
    uint32_t hw_sat     = Xil_In32(XPAR_QUANT_ML_0_BASEADDR + REG_PERF_SAT);
    int16_t first_score = (int16_t)(rx_buf[0] & 0xFFFFU);

    printf("[ZCU102] DMA Done: %lu samples in %.2f us (%.2f M scores/s) | cycles=%lu | sat=%lu | score[0]=%d\r\n",
           (unsigned long)hw_samples, elapsed_us, (double)N_SAMPLES / elapsed_us,
           (unsigned long)hw_cycles, (unsigned long)hw_sat, (int)first_score);
    return 0;
}
