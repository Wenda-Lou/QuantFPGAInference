// AXI4-Lite Control, Runtime Ridge Weights, Blend/EMA Config, and Performance Counters
`timescale 1ns / 1ps

module axi_lite_regs
    import quant_pkg::*;
#(
    parameter int N_TREES = 32
) (
    input  logic        clk,
    input  logic        rst_n,

    // AXI4-Lite Slave Write Address Channel
    input  logic [7:0]  s_axil_awaddr,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,

    // AXI4-Lite Slave Write Data Channel
    input  logic [31:0] s_axil_wdata,
    input  logic [3:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,

    // AXI4-Lite Slave Write Response Channel
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,

    // AXI4-Lite Slave Read Address Channel
    input  logic [7:0]  s_axil_araddr,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,

    // AXI4-Lite Slave Read Data Channel
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready,

    // Runtime configuration outputs to datapath
    output logic        cfg_ema_enable,
    output logic [2:0]  cfg_ema_shift_k,
    output logic        cfg_ema_clear_pulse,
    output logic [15:0] cfg_blend_alpha,
    output logic [15:0] cfg_one_minus_alpha,
    output logic signed [15:0] cfg_ridge_bias,
    output logic signed [15:0] cfg_ridge_weights [0:NUM_FEATURES-1],

    // Status & performance counter pulses from datapath
    input  logic        sample_done_pulse,
    input  logic        sample_sat_pulse
);

    `include "ridge_params.svh"

    // Write address / data handshake latches
    logic       aw_latched;
    logic [7:0] aw_addr_reg;
    logic       w_latched;
    logic [31:0] w_data_reg;

    // Performance counters & sticky status
    logic [31:0] perf_cycles;
    logic [31:0] perf_samples;
    logic [31:0] perf_sat_cnt;
    logic        sat_sticky;

    logic        cnt_clear_pulse;

    assign s_axil_awready = !aw_latched && !s_axil_bvalid;
    assign s_axil_wready  = !w_latched  && !s_axil_bvalid;
    assign s_axil_bresp   = 2'b00; // OKAY

    logic do_write;
    assign do_write = (aw_latched || (s_axil_awvalid && s_axil_awready)) &&
                      (w_latched  || (s_axil_wvalid  && s_axil_wready));

    logic [7:0]  wr_addr;
    logic [31:0] wr_data;
    assign wr_addr = aw_latched ? aw_addr_reg : s_axil_awaddr;
    assign wr_data = w_latched  ? w_data_reg  : s_axil_wdata;

    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_latched          <= 1'b0;
            aw_addr_reg         <= 8'h00;
            w_latched           <= 1'b0;
            w_data_reg          <= 32'h0;
            s_axil_bvalid       <= 1'b0;

            cfg_ema_enable      <= 1'b1;
            cfg_ema_shift_k     <= DEFAULT_EMA_SHIFT_K;
            cfg_ema_clear_pulse <= 1'b0;
            cnt_clear_pulse     <= 1'b0;
            cfg_blend_alpha     <= DEFAULT_BLEND_ALPHA;
            cfg_one_minus_alpha <= 16'(17'd32768 - {1'b0, DEFAULT_BLEND_ALPHA});
            cfg_ridge_bias      <= DEFAULT_RIDGE_BIAS;
            for (i = 0; i < NUM_FEATURES; i = i + 1) begin
                cfg_ridge_weights[i] <= DEFAULT_RIDGE_WEIGHTS[i];
            end
        end else begin
            // Default single-cycle pulses low
            cfg_ema_clear_pulse <= 1'b0;
            cnt_clear_pulse     <= 1'b0;

            if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end

            if (s_axil_awvalid && s_axil_awready && !do_write) begin
                aw_latched  <= 1'b1;
                aw_addr_reg <= s_axil_awaddr;
            end
            if (s_axil_wvalid && s_axil_wready && !do_write) begin
                w_latched  <= 1'b1;
                w_data_reg <= s_axil_wdata;
            end

            if (do_write) begin
                aw_latched    <= 1'b0;
                w_latched     <= 1'b0;
                s_axil_bvalid <= 1'b1;

                case (wr_addr)
                    REG_CTRL: begin
                        cfg_ema_enable      <= wr_data[0];
                        cfg_ema_shift_k     <= wr_data[3:1];
                        cfg_ema_clear_pulse <= wr_data[4];
                        cnt_clear_pulse     <= wr_data[5];
                    end
                    REG_BLEND_ALPHA: begin
                        if (wr_data[15:0] > 16'd32768) begin
                            cfg_blend_alpha     <= 16'd32768;
                            cfg_one_minus_alpha <= 16'd0;
                        end else begin
                            cfg_blend_alpha     <= wr_data[15:0];
                            cfg_one_minus_alpha <= 16'(17'd32768 - {1'b0, wr_data[15:0]});
                        end
                    end
                    REG_RIDGE_BIAS: begin
                        cfg_ridge_bias <= signed'(wr_data[15:0]);
                    end
                    default: begin
                        if (wr_addr >= REG_RIDGE_W0 && wr_addr < (REG_RIDGE_W0 + 8'(NUM_FEATURES * 4))) begin
                            cfg_ridge_weights[(wr_addr - REG_RIDGE_W0) >> 2] <= signed'(wr_data[15:0]);
                        end
                    end
                endcase
            end
        end
    end

    // Performance counters
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            perf_cycles  <= 32'd0;
            perf_samples <= 32'd0;
            perf_sat_cnt <= 32'd0;
            sat_sticky   <= 1'b0;
        end else if (cnt_clear_pulse) begin
            perf_cycles  <= 32'd0;
            perf_samples <= 32'd0;
            perf_sat_cnt <= 32'd0;
            sat_sticky   <= 1'b0;
        end else begin
            perf_cycles <= perf_cycles + 32'd1;
            if (sample_done_pulse) begin
                perf_samples <= perf_samples + 32'd1;
                if (sample_sat_pulse) begin
                    perf_sat_cnt <= perf_sat_cnt + 32'd1;
                    sat_sticky   <= 1'b1;
                end
            end
        end
    end

    // Read channel
    assign s_axil_arready = !s_axil_rvalid;
    assign s_axil_rresp   = 2'b00; // OKAY

    logic [4:0] wr_w_idx;
    logic [4:0] rd_w_idx;
    assign wr_w_idx = 5'((wr_addr - REG_RIDGE_W0) >> 2);
    assign rd_w_idx = 5'((s_axil_araddr - REG_RIDGE_W0) >> 2);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axil_rvalid <= 1'b0;
            s_axil_rdata  <= 32'h0;
        end else begin
            if (s_axil_rvalid && s_axil_rready) begin
                s_axil_rvalid <= 1'b0;
            end
            if (s_axil_arvalid && s_axil_arready) begin
                s_axil_rvalid <= 1'b1;
                case (s_axil_araddr)
                    REG_CTRL:        s_axil_rdata <= {28'd0, cfg_ema_shift_k, cfg_ema_enable};
                    REG_STATUS:      s_axil_rdata <= {8'(NUM_FEATURES), 8'(N_TREES), 8'(PIPE_LATENCY), 7'd0, sat_sticky};
                    REG_BLEND_ALPHA: s_axil_rdata <= {16'd0, cfg_blend_alpha};
                    REG_RIDGE_BIAS:  s_axil_rdata <= {{16{cfg_ridge_bias[15]}}, cfg_ridge_bias};
                    REG_PERF_CYCLES: s_axil_rdata <= perf_cycles;
                    REG_PERF_SAMPLE: s_axil_rdata <= perf_samples;
                    REG_PERF_SAT:    s_axil_rdata <= perf_sat_cnt;
                    default: begin
                        if (s_axil_araddr >= REG_RIDGE_W0 && s_axil_araddr < (REG_RIDGE_W0 + 8'(NUM_FEATURES * 4))) begin
                            s_axil_rdata <= {{16{cfg_ridge_weights[rd_w_idx][15]}}, cfg_ridge_weights[rd_w_idx]};
                        end else begin
                            s_axil_rdata <= 32'hDEAD_BEEF;
                        end
                    end
                endcase
            end
        end
    end

endmodule
