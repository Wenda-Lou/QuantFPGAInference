// Fixed-point parameters, saturation helpers, and AXI4-Lite register map
`timescale 1ns / 1ps

package quant_pkg;

    localparam int NUM_FEATURES = 19;
    localparam int FEAT_W       = 16;   // Q1.15 signed
    localparam int SCORE_W      = 16;   // Q4.12 signed
    localparam int NUM_SYMBOLS  = 1024;
    localparam int SYM_W        = 10;   // log2(NUM_SYMBOLS)
    localparam int PIPE_LATENCY = 9;    // 6 (Ridge/XGB) + 2 (Blend Mul + Add/Sat) + 1 (EMA)

    localparam logic signed [15:0] SAT16_MAX =  16'sd32767;
    localparam logic signed [15:0] SAT16_MIN = -16'sd32768;

    // AXI4-Lite byte address map
    localparam logic [7:0] REG_CTRL        = 8'h00;
    localparam logic [7:0] REG_STATUS      = 8'h04;
    localparam logic [7:0] REG_BLEND_ALPHA = 8'h08;
    localparam logic [7:0] REG_RIDGE_BIAS  = 8'h0C;
    localparam logic [7:0] REG_PERF_CYCLES = 8'h10;
    localparam logic [7:0] REG_PERF_SAMPLE = 8'h14;
    localparam logic [7:0] REG_PERF_SAT    = 8'h18;
    localparam logic [7:0] REG_RIDGE_W0    = 8'h20; // 0x20 .. 0x68 (19 regs, stride 4)

    function automatic logic signed [15:0] sat16_val(input logic signed [36:0] val);
        if (val > 37'sd32767) begin
            return SAT16_MAX;
        end else if (val < -37'sd32768) begin
            return SAT16_MIN;
        end else begin
            return val[15:0];
        end
    endfunction

    function automatic logic sat16_flag(input logic signed [36:0] val);
        return (val > 37'sd32767) || (val < -37'sd32768);
    endfunction

endpackage
