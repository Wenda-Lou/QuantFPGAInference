// 6-Stage Pipelined Parallel Ridge Dot-Product Scorer (Balanced Adder Tree)
// Matches the 6-cycle latency of 32-tree xgb_forest.sv for zero-skew blending.
// Arithmetic: Q1.15 * Q1.15 -> Q2.30 -> 5-level balanced sum -> round-half-up (>>> 18) + Q4.12 bias -> sat16
`timescale 1ns / 1ps

module ridge_scorer
    import quant_pkg::*;
(
    input  logic clk,
    input  logic rst_n,
    input  logic pipe_en,
    input  logic in_valid,
    input  logic signed [15:0] x_in [0:NUM_FEATURES-1],
    input  logic signed [15:0] w_in [0:NUM_FEATURES-1],
    input  logic signed [15:0] bias_in,
    output logic out_valid,
    output logic signed [15:0] score_out,
    output logic sat_out
);

    localparam int LATENCY = 6;

    logic valid_pipe [0:LATENCY-1];
    logic signed [15:0] bias_pipe [0:LATENCY-2]; // align bias_in with Stage 6

    // Stage 1: 19 parallel signed 16x16 multiplies -> Q2.30
    logic signed [31:0] prod_s1 [0:NUM_FEATURES-1];
    // Stage 2: 19 -> 10
    logic signed [32:0] sum_l1  [0:9];
    // Stage 3: 10 -> 5
    logic signed [33:0] sum_l2  [0:4];
    // Stage 4: 5 -> 3
    logic signed [34:0] sum_l3  [0:2];
    // Stage 5: 3 -> 2
    logic signed [35:0] sum_l4  [0:1];

    // Stage 6 combinational final sum, round, bias add
    logic signed [36:0] acc_s6;
    logic signed [36:0] acc_rnd_s6;
    logic signed [36:0] dot_q12_s6;
    logic signed [36:0] total_s6;

    always_comb begin
        acc_s6     = 37'(sum_l4[0]) + 37'(sum_l4[1]);
        acc_rnd_s6 = acc_s6 + 37'sd131072; // + (1 << 17) for round-half-up
        dot_q12_s6 = acc_rnd_s6 >>> 18;    // Q2.30 -> Q4.12
        total_s6   = dot_q12_s6 + 37'(bias_pipe[LATENCY-2]);
    end

    logic signed [15:0] score_reg;
    logic sat_reg;

    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < LATENCY; i = i + 1)      valid_pipe[i] <= 1'b0;
            for (i = 0; i < LATENCY-1; i = i + 1)    bias_pipe[i]  <= 16'sd0;
            for (i = 0; i < NUM_FEATURES; i = i + 1) prod_s1[i]    <= 32'sd0;
            for (i = 0; i < 10; i = i + 1)           sum_l1[i]     <= 33'sd0;
            for (i = 0; i < 5;  i = i + 1)           sum_l2[i]     <= 34'sd0;
            for (i = 0; i < 3;  i = i + 1)           sum_l3[i]     <= 35'sd0;
            for (i = 0; i < 2;  i = i + 1)           sum_l4[i]     <= 36'sd0;
            score_reg <= 16'sd0;
            sat_reg   <= 1'b0;
        end else if (pipe_en) begin
            valid_pipe[0] <= in_valid;
            for (i = 1; i < LATENCY; i = i + 1) valid_pipe[i] <= valid_pipe[i-1];

            bias_pipe[0] <= bias_in;
            for (i = 1; i < LATENCY-1; i = i + 1) bias_pipe[i] <= bias_pipe[i-1];

            // Stage 1: Parallel MAC products
            for (i = 0; i < NUM_FEATURES; i = i + 1) begin
                prod_s1[i] <= x_in[i] * w_in[i];
            end

            // Stage 2: 19 -> 10
            for (i = 0; i < 9; i = i + 1) begin
                sum_l1[i] <= 33'(prod_s1[2*i]) + 33'(prod_s1[2*i + 1]);
            end
            sum_l1[9] <= 33'(prod_s1[18]);

            // Stage 3: 10 -> 5
            for (i = 0; i < 5; i = i + 1) begin
                sum_l2[i] <= 34'(sum_l1[2*i]) + 34'(sum_l1[2*i + 1]);
            end

            // Stage 4: 5 -> 3
            sum_l3[0] <= 35'(sum_l2[0]) + 35'(sum_l2[1]);
            sum_l3[1] <= 35'(sum_l2[2]) + 35'(sum_l2[3]);
            sum_l3[2] <= 35'(sum_l2[4]);

            // Stage 5: 3 -> 2
            sum_l4[0] <= 36'(sum_l3[0]) + 36'(sum_l3[1]);
            sum_l4[1] <= 36'(sum_l3[2]);

            // Stage 6: Saturate final Q4.12 score
            score_reg <= sat16_val(total_s6);
            sat_reg   <= sat16_flag(total_s6);
        end
    end

    assign out_valid = valid_pipe[LATENCY-1];
    assign score_out = score_reg;
    assign sat_out   = sat_reg;

endmodule
