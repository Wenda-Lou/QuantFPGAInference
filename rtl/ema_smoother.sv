// Zero-Multiplier Causal Shift-Add EMA Smoother with 1024-Entry Per-Symbol BRAM
// Optimized for 150-200 MHz on Artix-7:
//   - Stage 7a: Synchronous RAMB18E1 read (rd_sym = sym_pipe[5])
//   - Stage 7b: Internal BRAM output register (DO_REG) -> cuts BRAM Tco from 2.45 ns to 0.88 ns
//   - Stage 8:  3-deep write-to-read forwarding bypass (fwd1 > fwd2 > fwd3 > bram_rdata),
//               shift-add convex update (mathematically overflow-free for int16, k >= 1),
//               registered output + registered BRAM writeback on the following cycle.
`timescale 1ns / 1ps

module ema_smoother
    import quant_pkg::*;
(
    input  logic clk,
    input  logic rst_n,
    input  logic pipe_en,

    // Runtime controls
    input  logic       ema_enable,
    input  logic [2:0] ema_shift_k,
    input  logic       ema_clear_pulse,

    // Stage 7a lookahead read address (aligned 2 cycles before x_in arrives at Stage 8)
    input  logic [SYM_W-1:0] rd_sym,
    // Stage 7b symbol (aligned 1 cycle before x_in arrives at Stage 8, for pre-registering forwarding hits)
    input  logic [SYM_W-1:0] s7b_sym,

    // Stage 8 inputs (from Stage 7b Blend output)
    input  logic               in_valid,
    input  logic               in_last,
    input  logic [SYM_W-1:0]   in_sym,
    input  logic signed [15:0] x_in,
    input  logic               in_sat,

    // Stage 8 registered outputs
    output logic               out_valid,
    output logic               out_last,
    output logic [SYM_W-1:0]   out_sym,
    output logic signed [15:0] out_blend,
    output logic signed [15:0] out_score,
    output logic               out_sat
);

    // Per-symbol state table (infers single RAMB18E1 with output register on Artix-7)
    (* ram_style = "block" *)
    logic signed [15:0] ema_mem [0:NUM_SYMBOLS-1];

    // Single-cycle clearable initialized bitmask
    logic [NUM_SYMBOLS-1:0] ema_init;

    // 2-stage registered BRAM read path (Stage 7a -> Stage 7b)
    logic signed [15:0] bram_rdata_s7a;
    logic signed [15:0] bram_rdata_s7b;
    logic               init_rdata_s7a;
    logic               init_rdata_s7b;

    // 3-deep forwarding pipeline (fwd1 = 1 cycle ago = out_score/out_sym, fwd2 = 2 cycles ago, fwd3 = 3 cycles ago)
    logic               fwd1_valid, fwd2_valid, fwd3_valid;
    logic [SYM_W-1:0]   fwd1_sym,   fwd2_sym,   fwd3_sym;
    logic signed [15:0] fwd1_val,   fwd2_val,   fwd3_val;

    // Pre-registered 1-bit forwarding match flags (removes 10-bit comparator from Stage 8 critical path!)
    logic               hit_fwd1, hit_fwd2, hit_fwd3;

    // Combinational Stage 8 EMA update
    logic signed [15:0] y_prev;
    logic               is_init;
    logic signed [16:0] diff_q12;
    logic signed [16:0] delta_q12;
    logic signed [16:0] sum_q12;
    logic signed [15:0] y_next;

    always_comb begin
        if (hit_fwd1) begin
            y_prev  = fwd1_val;
            is_init = 1'b1;
        end else if (hit_fwd2) begin
            y_prev  = fwd2_val;
            is_init = 1'b1;
        end else if (hit_fwd3) begin
            y_prev  = fwd3_val;
            is_init = 1'b1;
        end else begin
            y_prev  = bram_rdata_s7b;
            is_init = init_rdata_s7b;
        end

        diff_q12 = 17'(x_in) - 17'(y_prev);
        case (ema_shift_k)
            3'd1:    delta_q12 = diff_q12 >>> 1;
            3'd2:    delta_q12 = diff_q12 >>> 2;
            3'd3:    delta_q12 = diff_q12 >>> 3;
            3'd4:    delta_q12 = diff_q12 >>> 4;
            default: delta_q12 = diff_q12 >>> 4;
        endcase

        // Convex update y_prev + floor((x_in - y_prev) / 2^k) is provably within [-32768, 32767]
        sum_q12 = 17'(y_prev) + delta_q12;

        if (!ema_enable || (ema_shift_k == 3'd0) || !is_init) begin
            y_next = x_in;
        end else begin
            y_next = sum_q12[15:0];
        end
    end

    // Synchronous BRAM read (Stage 7a), output register (Stage 7b), and registered writeback (from fwd1)
    always_ff @(posedge clk) begin
        if (pipe_en) begin
            bram_rdata_s7a <= ema_mem[rd_sym];
            bram_rdata_s7b <= bram_rdata_s7a;
            if (fwd1_valid) begin
                ema_mem[fwd1_sym] <= fwd1_val;
            end
        end
    end

    // Control, init mask, forwarding chain, and registered output stage
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ema_init       <= '0;
            init_rdata_s7a <= 1'b0;
            init_rdata_s7b <= 1'b0;
            fwd1_valid     <= 1'b0;
            fwd1_sym       <= '0;
            fwd1_val       <= 16'sd0;
            fwd2_valid     <= 1'b0;
            fwd2_sym       <= '0;
            fwd2_val       <= 16'sd0;
            fwd3_valid     <= 1'b0;
            fwd3_sym       <= '0;
            fwd3_val       <= 16'sd0;
            hit_fwd1       <= 1'b0;
            hit_fwd2       <= 1'b0;
            hit_fwd3       <= 1'b0;
            out_valid      <= 1'b0;
            out_last       <= 1'b0;
            out_sym        <= '0;
            out_blend      <= 16'sd0;
            out_score      <= 16'sd0;
            out_sat        <= 1'b0;
        end else if (ema_clear_pulse) begin
            ema_init       <= '0;
            init_rdata_s7a <= 1'b0;
            init_rdata_s7b <= 1'b0;
            fwd1_valid     <= 1'b0;
            fwd2_valid     <= 1'b0;
            fwd3_valid     <= 1'b0;
            hit_fwd1       <= 1'b0;
            hit_fwd2       <= 1'b0;
            hit_fwd3       <= 1'b0;
        end else if (pipe_en) begin
            init_rdata_s7a <= ema_init[rd_sym];
            init_rdata_s7b <= init_rdata_s7a;

            // Pre-compute forwarding hits for the symbol entering Stage 8 next cycle (s7b_sym)
            hit_fwd1 <= in_valid   && (in_sym   == s7b_sym);
            hit_fwd2 <= fwd1_valid && (fwd1_sym == s7b_sym);
            hit_fwd3 <= fwd2_valid && (fwd2_sym == s7b_sym);

            // Shift forwarding chain
            fwd3_valid <= fwd2_valid;
            fwd3_sym   <= fwd2_sym;
            fwd3_val   <= fwd2_val;
            fwd2_valid <= fwd1_valid;
            fwd2_sym   <= fwd1_sym;
            fwd2_val   <= fwd1_val;

            if (fwd1_valid) begin
                ema_init[fwd1_sym] <= 1'b1;
            end

            fwd1_valid <= in_valid;
            fwd1_sym   <= in_sym;
            fwd1_val   <= y_next;

            out_valid <= in_valid;
            out_last  <= in_last;
            out_sym   <= in_sym;
            out_blend <= x_in;
            out_score <= y_next;
            out_sat   <= in_sat;
        end
    end

endmodule
