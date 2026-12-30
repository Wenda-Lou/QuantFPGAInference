// 64-bit AXI-DMA Stream Wrapper for quant_ml_top (ZCU102 PS-PL AXI DMA Ready)
// Unpacks 5 x 64-bit MM2S beats -> 1 x 320-bit sample into quant_ml_top,
// outputs 1 x 64-bit S2MM beat with tkeep=8'hFF and tlast preserved.
`timescale 1ns / 1ps

module quant_ml_zcu102_axis64
    import quant_pkg::*;
#(
    parameter int N_TREES = 32
) (
    input  logic        clk,
    input  logic        rst_n,

    // 64-bit AXI4-Stream Slave (from AXI DMA MM2S)
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic        s_axis_tlast,

    // 64-bit AXI4-Stream Master (to AXI DMA S2MM)
    output logic [63:0] m_axis_tdata,
    output logic [7:0]  m_axis_tkeep,
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    output logic        m_axis_tlast,

    // 32-bit AXI4-Lite Slave (from Zynq PS M_AXI_HPM0_FPD)
    input  logic [7:0]  s_axil_awaddr,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,
    input  logic [3:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [7:0]  s_axil_araddr,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready
);

    logic [2:0]   beat_cnt;
    logic [255:0] buf_words; // stores beats 0..3 (4 * 64 = 256 bits)

    logic [319:0] core_s_tdata;
    logic         core_s_tvalid;
    logic         core_s_tready;
    logic         core_s_tlast;

    // Accept beats 0..3 freely; on beat 4, forward complete 320b vector directly to core
    assign s_axis_tready = (beat_cnt < 3'd4) ? 1'b1 : core_s_tready;
    assign core_s_tvalid = s_axis_tvalid && (beat_cnt == 3'd4);
    assign core_s_tdata  = {s_axis_tdata, buf_words};
    assign core_s_tlast  = s_axis_tlast;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            beat_cnt  <= 3'd0;
            buf_words <= 256'd0;
        end else if (s_axis_tvalid && s_axis_tready) begin
            if (beat_cnt == 3'd4) begin
                beat_cnt <= 3'd0;
            end else begin
                buf_words[beat_cnt * 64 +: 64] <= s_axis_tdata;
                beat_cnt <= beat_cnt + 3'd1;
            end
        end
    end

    quant_ml_top #(
        .N_TREES(N_TREES)
    ) u_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (core_s_tdata),
        .s_axis_tvalid (core_s_tvalid),
        .s_axis_tready (core_s_tready),
        .s_axis_tlast  (core_s_tlast),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tready (m_axis_tready),
        .m_axis_tlast  (m_axis_tlast),
        .s_axil_awaddr (s_axil_awaddr),
        .s_axil_awvalid(s_axil_awvalid),
        .s_axil_awready(s_axil_awready),
        .s_axil_wdata  (s_axil_wdata),
        .s_axil_wstrb  (s_axil_wstrb),
        .s_axil_wvalid (s_axil_wvalid),
        .s_axil_wready (s_axil_wready),
        .s_axil_bresp  (s_axil_bresp),
        .s_axil_bvalid (s_axil_bvalid),
        .s_axil_bready (s_axil_bready),
        .s_axil_araddr (s_axil_araddr),
        .s_axil_arvalid(s_axil_arvalid),
        .s_axil_arready(s_axil_arready),
        .s_axil_rdata  (s_axil_rdata),
        .s_axil_rresp  (s_axil_rresp),
        .s_axil_rvalid (s_axil_rvalid),
        .s_axil_rready (s_axil_rready)
    );

    assign m_axis_tkeep = 8'hFF;

endmodule
