// QuantFPGAInference Top-Level Accelerator
// 19-D Q1.15 Ridge + 32-Tree Depth-3 XGBoost + Fixed-Point Blend + Per-Symbol Causal EMA
// Interfaces: AXI4-Stream (320-bit in / 64-bit out, full tvalid/tready backpressure) + AXI4-Lite
// Deterministic Latency: 9 clock cycles, Initiation Interval (II) = 1
`timescale 1ns / 1ps

module quant_ml_top
    import quant_pkg::*;
#(
    parameter int N_TREES = 32
) (
    input  logic        clk,
    input  logic        rst_n,

    // AXI4-Stream Input: {6'b0, symbol_id[9:0], x[18], x[17], ..., x[0]} (320 bits)
    input  logic [319:0] s_axis_tdata,
    input  logic         s_axis_tvalid,
    output logic         s_axis_tready,
    input  logic         s_axis_tlast,

    // AXI4-Stream Output: {15'b0, sat_flag, 6'b0, symbol_id[9:0], blend_q12[15:0], score_q12[15:0]} (64 bits)
    output logic [63:0]  m_axis_tdata,
    output logic         m_axis_tvalid,
    input  logic         m_axis_tready,
    output logic         m_axis_tlast,

    // AXI4-Lite Control & Config Slave
    input  logic [7:0]   s_axil_awaddr,
    input  logic         s_axil_awvalid,
    output logic         s_axil_awready,
    input  logic [31:0]  s_axil_wdata,
    input  logic [3:0]   s_axil_wstrb,
    input  logic         s_axil_wvalid,
    output logic         s_axil_wready,
    output logic [1:0]   s_axil_bresp,
    output logic         s_axil_bvalid,
    input  logic         s_axil_bready,
    input  logic [7:0]   s_axil_araddr,
    input  logic         s_axil_arvalid,
    output logic         s_axil_arready,
    output logic [31:0]  s_axil_rdata,
    output logic [1:0]   s_axil_rresp,
    output logic         s_axil_rvalid,
    input  logic         s_axil_rready
);

    // Global backpressure stall: pipeline advances iff output register can accept next beat
    logic pipe_en;
    assign pipe_en       = !m_axis_tvalid || m_axis_tready;
    assign s_axis_tready = pipe_en;

    // Unpack AXI4-Stream input features & symbol_id
    logic signed [15:0] x_in [0:NUM_FEATURES-1];
    logic [SYM_W-1:0]   sym_in;
    genvar g;
    generate
        for (g = 0; g < NUM_FEATURES; g = g + 1) begin : gen_unpack
            assign x_in[g] = signed'(s_axis_tdata[g*16 +: 16]);
        end
    endgenerate
    assign sym_in = s_axis_tdata[304 +: SYM_W];

    // Configuration wires from AXI4-Lite register file
    logic               cfg_ema_enable;
    logic [2:0]         cfg_ema_shift_k;
    logic               cfg_ema_clear_pulse;
    logic [15:0]        cfg_blend_alpha;
    logic [15:0]        cfg_one_minus_alpha;
    logic signed [15:0] cfg_ridge_bias;
    logic signed [15:0] cfg_ridge_weights [0:NUM_FEATURES-1];

    logic sample_done_pulse;
    logic sample_sat_pulse;

    axi_lite_regs #(
        .N_TREES(N_TREES)
    ) u_regs (
        .clk                (clk),
        .rst_n              (rst_n),
        .s_axil_awaddr      (s_axil_awaddr),
        .s_axil_awvalid     (s_axil_awvalid),
        .s_axil_awready     (s_axil_awready),
        .s_axil_wdata       (s_axil_wdata),
        .s_axil_wstrb       (s_axil_wstrb),
        .s_axil_wvalid      (s_axil_wvalid),
        .s_axil_wready      (s_axil_wready),
        .s_axil_bresp       (s_axil_bresp),
        .s_axil_bvalid      (s_axil_bvalid),
        .s_axil_bready      (s_axil_bready),
        .s_axil_araddr      (s_axil_araddr),
        .s_axil_arvalid     (s_axil_arvalid),
        .s_axil_arready     (s_axil_arready),
        .s_axil_rdata       (s_axil_rdata),
        .s_axil_rresp       (s_axil_rresp),
        .s_axil_rvalid      (s_axil_rvalid),
        .s_axil_rready      (s_axil_rready),
        .cfg_ema_enable     (cfg_ema_enable),
        .cfg_ema_shift_k    (cfg_ema_shift_k),
        .cfg_ema_clear_pulse(cfg_ema_clear_pulse),
        .cfg_blend_alpha    (cfg_blend_alpha),
        .cfg_one_minus_alpha(cfg_one_minus_alpha),
        .cfg_ridge_bias     (cfg_ridge_bias),
        .cfg_ridge_weights  (cfg_ridge_weights),
        .sample_done_pulse  (sample_done_pulse),
        .sample_sat_pulse   (sample_sat_pulse)
    );

    // Sideband pipelines (symbol_id, tlast) aligned with 6-stage Ridge/XGB branches
    logic [SYM_W-1:0] sym_pipe  [0:5];
    logic             last_pipe [0:5];
    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < 6; i = i + 1) begin
                sym_pipe[i]  <= '0;
                last_pipe[i] <= 1'b0;
            end
        end else if (pipe_en) begin
            sym_pipe[0]  <= sym_in;
            last_pipe[0] <= s_axis_tlast;
            for (i = 1; i < 6; i = i + 1) begin
                sym_pipe[i]  <= sym_pipe[i-1];
                last_pipe[i] <= last_pipe[i-1];
            end
        end
    end

    // Branch A: 6-stage Ridge Linear Scorer
    logic               ridge_valid_s6;
    logic signed [15:0] ridge_score_s6;
    logic               ridge_sat_s6;

    ridge_scorer u_ridge (
        .clk       (clk),
        .rst_n     (rst_n),
        .pipe_en   (pipe_en),
        .in_valid  (s_axis_tvalid),
        .x_in      (x_in),
        .w_in      (cfg_ridge_weights),
        .bias_in   (cfg_ridge_bias),
        .out_valid (ridge_valid_s6),
        .score_out (ridge_score_s6),
        .sat_out   (ridge_sat_s6)
    );

    // Branch B: 6-stage Auto-Generated XGBoost Parallel Comparator Forest
    logic               xgb_valid_s6;
    logic signed [15:0] xgb_score_s6;
    logic               xgb_sat_s6;

    xgb_forest #(
        .N_TREES(N_TREES)
    ) u_xgb (
        .clk       (clk),
        .rst_n     (rst_n),
        .pipe_en   (pipe_en),
        .in_valid  (s_axis_tvalid),
        .x_in      (x_in),
        .out_valid (xgb_valid_s6),
        .score_out (xgb_score_s6),
        .sat_out   (xgb_sat_s6)
    );

    // Stage 7a: Pipelined Fixed-Point Blend Multiplies (infers registered DSP48E1)
    logic signed [16:0] alpha_s;
    logic signed [16:0] one_minus_alpha_s;
    assign alpha_s           = {1'b0, cfg_blend_alpha};
    assign one_minus_alpha_s = {1'b0, cfg_one_minus_alpha};

    logic               valid_s7a;
    logic               last_s7a;
    logic [SYM_W-1:0]   sym_s7a;
    logic               sat_s7a;
    logic signed [32:0] prod_r_s7a;
    logic signed [32:0] prod_x_s7a;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_s7a  <= 1'b0;
            last_s7a   <= 1'b0;
            sym_s7a    <= '0;
            sat_s7a    <= 1'b0;
            prod_r_s7a <= 33'sd0;
            prod_x_s7a <= 33'sd0;
        end else if (pipe_en) begin
            valid_s7a  <= ridge_valid_s6 & xgb_valid_s6;
            last_s7a   <= last_pipe[5];
            sym_s7a    <= sym_pipe[5];
            sat_s7a    <= ridge_sat_s6 | xgb_sat_s6;
            prod_r_s7a <= alpha_s * ridge_score_s6;
            prod_x_s7a <= one_minus_alpha_s * xgb_score_s6;
        end
    end

    // Stage 7b: Blend Sum + Round-Half-Up (>>> 15) + Sat16
    logic signed [36:0] blend_acc;
    logic signed [36:0] blend_shifted;

    always_comb begin
        blend_acc     = 37'(prod_r_s7a) + 37'(prod_x_s7a);
        blend_shifted = (blend_acc + 37'sd16384) >>> 15; // round-half-up (1 << 14)
    end

    logic               valid_s7;
    logic               last_s7;
    logic [SYM_W-1:0]   sym_s7;
    logic signed [15:0] blend_s7;
    logic               sat_s7;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_s7 <= 1'b0;
            last_s7  <= 1'b0;
            sym_s7   <= '0;
            blend_s7 <= 16'sd0;
            sat_s7   <= 1'b0;
        end else if (pipe_en) begin
            valid_s7 <= valid_s7a;
            last_s7  <= last_s7a;
            sym_s7   <= sym_s7a;
            blend_s7 <= sat16_val(blend_shifted);
            sat_s7   <= sat_s7a | sat16_flag(blend_shifted);
        end
    end

    // Stage 8: Per-Symbol Causal Shift-Add EMA Smoother (reads BRAM in Stage 7a via sym_pipe[5])
    logic               ema_out_valid;
    logic               ema_out_last;
    logic [SYM_W-1:0]   ema_out_sym;
    logic signed [15:0] ema_out_blend;
    logic signed [15:0] ema_out_score;
    logic               ema_out_sat;

    ema_smoother u_ema (
        .clk             (clk),
        .rst_n           (rst_n),
        .pipe_en         (pipe_en),
        .ema_enable      (cfg_ema_enable),
        .ema_shift_k     (cfg_ema_shift_k),
        .ema_clear_pulse (cfg_ema_clear_pulse),
        .rd_sym          (sym_pipe[5]),
        .s7b_sym         (sym_s7a),
        .in_valid        (valid_s7),
        .in_last         (last_s7),
        .in_sym          (sym_s7),
        .x_in            (blend_s7),
        .in_sat          (sat_s7),
        .out_valid       (ema_out_valid),
        .out_last        (ema_out_last),
        .out_sym         (ema_out_sym),
        .out_blend       (ema_out_blend),
        .out_score       (ema_out_score),
        .out_sat         (ema_out_sat)
    );

    // Pack AXI4-Stream output
    assign m_axis_tvalid = ema_out_valid;
    assign m_axis_tlast  = ema_out_last;
    assign m_axis_tdata  = {15'd0, ema_out_sat, 6'd0, ema_out_sym, ema_out_blend, ema_out_score};

    // Performance counter handshake pulses
    assign sample_done_pulse = m_axis_tvalid && m_axis_tready;
    assign sample_sat_pulse  = ema_out_sat;

endmodule
