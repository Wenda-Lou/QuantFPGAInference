// Self-checking testbench for 64-bit AXI-DMA wrapper (quant_ml_zcu102_axis64)
`timescale 1ns / 1ps

module tb_quant_ml_zcu102_axis64;
    import quant_pkg::*;

    localparam int NUM_VECTORS = 10693;
    localparam int CLK_PERIOD  = 4; // 250 MHz

    logic        clk   = 1'b0;
    logic        rst_n = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    logic [63:0] s_axis_tdata;
    logic [7:0]  s_axis_tkeep;
    logic        s_axis_tvalid;
    logic        s_axis_tready;
    logic        s_axis_tlast;

    logic [63:0] m_axis_tdata;
    logic [7:0]  m_axis_tkeep;
    logic        m_axis_tvalid;
    logic        m_axis_tready;
    logic        m_axis_tlast;

    logic [7:0]  s_axil_awaddr = '0;
    logic        s_axil_awvalid = 1'b0;
    logic        s_axil_awready;
    logic [31:0] s_axil_wdata = '0;
    logic [3:0]  s_axil_wstrb = 4'hF;
    logic        s_axil_wvalid = 1'b0;
    logic        s_axil_wready;
    logic [1:0]  s_axil_bresp;
    logic        s_axil_bvalid;
    logic        s_axil_bready = 1'b0;
    logic [7:0]  s_axil_araddr = '0;
    logic        s_axil_arvalid = 1'b0;
    logic        s_axil_arready;
    logic [31:0] s_axil_rdata;
    logic [1:0]  s_axil_rresp;
    logic        s_axil_rvalid;
    logic        s_axil_rready = 1'b0;

    quant_ml_zcu102_bd_wrap #(
        .N_TREES(32)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tkeep  (s_axis_tkeep),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tready (s_axis_tready),
        .s_axis_tlast  (s_axis_tlast),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tkeep  (m_axis_tkeep),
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

    logic [319:0] stim_mem [0:NUM_VECTORS-1];
    logic [79:0]  exp_mem  [0:NUM_VECTORS-1];

    int tx_vec, tx_beat, rx_vec, errors, lfsr;

    function automatic int next_lfsr(input int cur);
        logic fb;
        fb = cur[31] ^ cur[21] ^ cur[1] ^ cur[0];
        return {cur[30:0], fb};
    endfunction

    initial begin
        $readmemh("sim/vectors/stimulus.hex", stim_mem);
        $readmemh("sim/vectors/expected.hex", exp_mem);

        s_axis_tdata  = 64'd0;
        s_axis_tkeep  = 8'hFF;
        s_axis_tvalid = 1'b0;
        s_axis_tlast  = 1'b0;
        m_axis_tready = 1'b1;

        tx_vec  = 0;
        tx_beat = 0;
        rx_vec  = 0;
        errors  = 0;
        lfsr    = 32'hBEEF_2026;

        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        while (rx_vec < NUM_VECTORS) begin
            @(posedge clk);

            if (m_axis_tvalid && m_axis_tready) begin
                logic signed [15:0] got_score, got_blend, exp_score, exp_blend;
                logic [9:0]         got_sym, exp_sym;
                logic               got_sat, exp_sat, exp_last;

                got_score = signed'(m_axis_tdata[15:0]);
                got_blend = signed'(m_axis_tdata[31:16]);
                got_sym   = m_axis_tdata[41:32];
                got_sat   = m_axis_tdata[48];

                exp_blend = signed'(exp_mem[rx_vec][47:32]);
                exp_score = signed'(exp_mem[rx_vec][63:48]);
                exp_sat   = exp_mem[rx_vec][64];
                exp_sym   = stim_mem[rx_vec][313:304];
                exp_last  = (rx_vec == NUM_VECTORS - 1);

                if (got_score !== exp_score || got_blend !== exp_blend ||
                    got_sym !== exp_sym || got_sat !== exp_sat ||
                    m_axis_tlast !== exp_last || m_axis_tkeep !== 8'hFF) begin
                    if (errors < 10) begin
                        $display("[TB64][FAIL] idx=%0d score=%0d(exp %0d) blend=%0d(exp %0d) last=%0b(exp %0b)",
                                 rx_vec, got_score, exp_score, got_blend, exp_blend, m_axis_tlast, exp_last);
                    end
                    errors = errors + 1;
                end
                rx_vec = rx_vec + 1;
            end

            if (s_axis_tvalid && s_axis_tready) begin
                if (tx_beat == 4) begin
                    tx_beat = 0;
                    tx_vec  = tx_vec + 1;
                end else begin
                    tx_beat = tx_beat + 1;
                end
            end

            lfsr = next_lfsr(lfsr);
            m_axis_tready <= (lfsr[1:0] != 2'b00);

            if (!s_axis_tvalid || s_axis_tready) begin
                if (tx_vec < NUM_VECTORS) begin
                    s_axis_tvalid <= 1'b1;
                    s_axis_tdata  <= stim_mem[tx_vec][tx_beat * 64 +: 64];
                    s_axis_tlast  <= (tx_vec == NUM_VECTORS - 1) && (tx_beat == 4);
                end else begin
                    s_axis_tvalid <= 1'b0;
                    s_axis_tlast  <= 1'b0;
                end
            end
        end

        if (errors == 0) begin
            $display("========================================================");
            $display("  ZCU102 64-BIT DMA WRAPPER PASSED: %0d vectors, 0 errs!", NUM_VECTORS);
            $display("========================================================");
        end else begin
            $fatal(1, "ZCU102 64-bit wrapper failed with %0d errors", errors);
        end
        $finish;
    end

endmodule
