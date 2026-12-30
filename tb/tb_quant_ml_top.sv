// Self-Checking SystemVerilog Testbench for quant_ml_top
// Verifies:
//   1. AXI4-Lite register R/W and hardware metadata
//   2. Deterministic 8-cycle pipeline latency (zero jitter)
//   3. 10,693 bit-exact vectors (0 LSB mismatch vs Python FixedPointOracle)
//      under randomized m_axis_tready backpressure and s_axis_tvalid bubbles
//   4. Runtime hot-update of Ridge bias/alpha via AXI4-Lite + saturation flag verification
`timescale 1ns / 1ps

module tb_quant_ml_top;
    import quant_pkg::*;

    localparam int NUM_VECTORS = 10693;
    localparam int CLK_PERIOD  = 10; // 100 MHz

    logic        clk = 1'b0;
    logic        rst_n = 1'b0;

    always #(CLK_PERIOD/2) clk = ~clk;

    // AXI4-Stream In
    logic [319:0] s_axis_tdata;
    logic         s_axis_tvalid;
    logic         s_axis_tready;
    logic         s_axis_tlast;

    // AXI4-Stream Out
    logic [63:0]  m_axis_tdata;
    logic         m_axis_tvalid;
    logic         m_axis_tready;
    logic         m_axis_tlast;

    // AXI4-Lite
    logic [7:0]   s_axil_awaddr;
    logic         s_axil_awvalid;
    logic         s_axil_awready;
    logic [31:0]  s_axil_wdata;
    logic [3:0]   s_axil_wstrb;
    logic         s_axil_wvalid;
    logic         s_axil_wready;
    logic [1:0]   s_axil_bresp;
    logic         s_axil_bvalid;
    logic         s_axil_bready;
    logic [7:0]   s_axil_araddr;
    logic         s_axil_arvalid;
    logic         s_axil_arready;
    logic [31:0]  s_axil_rdata;
    logic [1:0]   s_axil_rresp;
    logic         s_axil_rvalid;
    logic         s_axil_rready;

    quant_ml_top #(
        .N_TREES(32)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tready (s_axis_tready),
        .s_axis_tlast  (s_axis_tlast),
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

    // Vector memories loaded from hex files
    logic [319:0] stim_mem [0:NUM_VECTORS-1];
    logic [79:0]  exp_mem  [0:NUM_VECTORS-1];

    // AXI4-Lite helper tasks
    task automatic axil_write(input logic [7:0] addr, input logic [31:0] data);
        begin
            @(posedge clk);
            s_axil_awaddr  <= addr;
            s_axil_awvalid <= 1'b1;
            s_axil_wdata   <= data;
            s_axil_wstrb   <= 4'hF;
            s_axil_wvalid  <= 1'b1;
            s_axil_bready  <= 1'b1;
            wait (s_axil_awready && s_axil_wready);
            @(posedge clk);
            s_axil_awvalid <= 1'b0;
            s_axil_wvalid  <= 1'b0;
            wait (s_axil_bvalid);
            @(posedge clk);
            s_axil_bready  <= 1'b0;
        end
    endtask

    task automatic axil_read(input logic [7:0] addr, output logic [31:0] data);
        begin
            @(posedge clk);
            s_axil_araddr  <= addr;
            s_axil_arvalid <= 1'b1;
            s_axil_rready  <= 1'b1;
            wait (s_axil_arready);
            @(posedge clk);
            s_axil_arvalid <= 1'b0;
            wait (s_axil_rvalid);
            data = s_axil_rdata;
            @(posedge clk);
            s_axil_rready  <= 1'b0;
        end
    endtask

    int tx_idx;
    int rx_idx;
    int stall_cnt;
    int errors;
    int lfsr;
    int lat_cycles;
    logic [31:0] reg_val;

    // Simple deterministic LFSR for repeatable backpressure stress
    function automatic int next_lfsr(input int cur);
        logic fb;
        fb = cur[31] ^ cur[21] ^ cur[1] ^ cur[0];
        return {cur[30:0], fb};
    endfunction

    initial begin
        $readmemh("sim/vectors/stimulus.hex", stim_mem);
        $readmemh("sim/vectors/expected.hex", exp_mem);

        s_axis_tdata   = '0;
        s_axis_tvalid  = 1'b0;
        s_axis_tlast   = 1'b0;
        m_axis_tready  = 1'b1;

        s_axil_awaddr  = '0;
        s_axil_awvalid = 1'b0;
        s_axil_wdata   = '0;
        s_axil_wstrb   = 4'hF;
        s_axil_wvalid  = 1'b0;
        s_axil_bready  = 1'b0;
        s_axil_araddr  = '0;
        s_axil_arvalid = 1'b0;
        s_axil_rready  = 1'b0;

        errors = 0;
        lfsr   = 32'hACE1_1234;

        // Release reset
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // ------------------------------------------------------------
        // Test 1: AXI4-Lite Status & Config Readback
        // ------------------------------------------------------------
        axil_read(REG_STATUS, reg_val);
        $display("[TB] REG_STATUS = 0x%08x (Nf=%0d, Ntrees=%0d, Lat=%0d, SatSticky=%0d)",
                 reg_val, reg_val[31:24], reg_val[23:16], reg_val[15:8], reg_val[0]);
        if (reg_val[31:24] !== 8'd19 || reg_val[23:16] !== 8'd32 || reg_val[15:8] !== 8'(PIPE_LATENCY)) begin
            $display("[TB][FAIL] Unexpected REG_STATUS metadata!");
            errors = errors + 1;
        end

        // ------------------------------------------------------------
        // Test 2: Deterministic Latency Check (expect exact 8 cycles)
        // ------------------------------------------------------------
        @(posedge clk);
        m_axis_tready <= 1'b1;
        s_axis_tdata  <= stim_mem[0];
        s_axis_tvalid <= 1'b1;
        s_axis_tlast  <= 1'b1;
        @(posedge clk);
        s_axis_tvalid <= 1'b0;
        s_axis_tlast  <= 1'b0;

        lat_cycles = 0;
        while (!m_axis_tvalid) begin
            @(posedge clk);
            lat_cycles = lat_cycles + 1;
        end
        $display("[TB] Measured deterministic pipeline latency = %0d cycles", lat_cycles);
        if (lat_cycles !== PIPE_LATENCY) begin
            $display("[TB][FAIL] Expected latency %0d, got %0d", PIPE_LATENCY, lat_cycles);
            errors = errors + 1;
        end
        // Wait 1 cycle to consume beat, then clear EMA state & counters for full regression
        @(posedge clk);
        axil_write(REG_CTRL, 32'h0000_0035); // ema_en=1, k=2, ema_clear=1, cnt_clear=1
        repeat (2) @(posedge clk);

        // ------------------------------------------------------------
        // Test 3: 10,693-Vector Bit-Exact Regression w/ Random Backpressure
        // ------------------------------------------------------------
        tx_idx    = 0;
        rx_idx    = 0;
        stall_cnt = 0;
        s_axis_tvalid <= 1'b0;
        m_axis_tready <= 1'b1;

        while (rx_idx < NUM_VECTORS) begin
            @(posedge clk);

            // Check output beat if accepted on this rising edge
            if (m_axis_tvalid && m_axis_tready) begin
                logic signed [15:0] got_score, got_blend;
                logic [9:0]         got_sym;
                logic               got_sat;
                logic signed [15:0] exp_score, exp_blend;
                logic [9:0]         exp_sym;
                logic               exp_sat;
                logic               exp_last;

                got_score = signed'(m_axis_tdata[15:0]);
                got_blend = signed'(m_axis_tdata[31:16]);
                got_sym   = m_axis_tdata[41:32];
                got_sat   = m_axis_tdata[48];

                exp_blend = signed'(exp_mem[rx_idx][47:32]);
                exp_score = signed'(exp_mem[rx_idx][63:48]);
                exp_sat   = exp_mem[rx_idx][64];
                exp_sym   = stim_mem[rx_idx][313:304];
                exp_last  = (rx_idx == NUM_VECTORS - 1);

                if (got_score !== exp_score || got_blend !== exp_blend ||
                    got_sym !== exp_sym || got_sat !== exp_sat || m_axis_tlast !== exp_last) begin
                    if (errors < 20) begin
                        $display("[TB][MISMATCH] idx=%0d sym=%0d(exp %0d) score=%0d(exp %0d) blend=%0d(exp %0d) sat=%0b(exp %0b) last=%0b(exp %0b)",
                                 rx_idx, got_sym, exp_sym, got_score, exp_score, got_blend, exp_blend, got_sat, exp_sat, m_axis_tlast, exp_last);
                    end
                    errors = errors + 1;
                end
                rx_idx = rx_idx + 1;
            end

            // Advance TX pointer if input beat was accepted
            if (s_axis_tvalid && s_axis_tready) begin
                tx_idx = tx_idx + 1;
            end

            // Pseudo-random backpressure & valid bubbles (keep AXI4-Stream rule:
            // once tvalid is asserted, hold tvalid/tdata stable until tready=1!)
            lfsr = next_lfsr(lfsr);
            // ~75% ready probability, plus periodic multi-cycle stalls
            if (rx_idx == 500 && stall_cnt < 40) begin
                m_axis_tready <= 1'b0; // 40-cycle continuous stall!
                stall_cnt = stall_cnt + 1;
            end else if (rx_idx > 100 && rx_idx < 500) begin
                m_axis_tready <= (lfsr[1:0] != 2'b00); // heavy backpressure window
            end else begin
                m_axis_tready <= (lfsr[2:0] != 3'b000);
            end

            if (!s_axis_tvalid || s_axis_tready) begin
                if (tx_idx < NUM_VECTORS && (lfsr[4:3] != 2'b00 || tx_idx < 64)) begin
                    s_axis_tvalid <= 1'b1;
                    s_axis_tdata  <= stim_mem[tx_idx];
                    s_axis_tlast  <= (tx_idx == NUM_VECTORS - 1);
                end else begin
                    s_axis_tvalid <= 1'b0;
                    s_axis_tlast  <= 1'b0;
                end
            end
        end

        s_axis_tvalid <= 1'b0;
        m_axis_tready <= 1'b1;
        repeat (5) @(posedge clk);

        axil_read(REG_PERF_SAMPLE, reg_val);
        $display("[TB] Regression finished: rx_idx=%0d, REG_PERF_SAMPLE=%0d, errors=%0d",
                 rx_idx, reg_val, errors);
        if (reg_val !== NUM_VECTORS) begin
            $display("[TB][FAIL] PERF_SAMPLE counter mismatch: got %0d expected %0d", reg_val, NUM_VECTORS);
            errors = errors + 1;
        end

        // ------------------------------------------------------------
        // Test 4: Runtime Hot-Weight Update & Saturation Flag Test
        // ------------------------------------------------------------
        axil_write(REG_BLEND_ALPHA, 32'd32768);   // alpha = 1.0 (100% Ridge)
        axil_write(REG_RIDGE_BIAS,  32'd32767);   // bias = +32767 (max Q4.12)
        axil_write(REG_RIDGE_W0,    32'd16384);   // w[0] = +0.5
        axil_write(REG_CTRL,        32'h0000_0030); // ema_en=0, clear ema & counters
        repeat (2) @(posedge clk);

        @(posedge clk);
        s_axis_tdata        <= '0;
        s_axis_tdata[15:0]  <= 16'sd16384; // x[0] = +0.5 -> dot > 0 + bias 32767 -> saturates!
        s_axis_tvalid       <= 1'b1;
        s_axis_tlast        <= 1'b1;
        @(posedge clk);
        s_axis_tvalid       <= 1'b0;
        s_axis_tlast        <= 1'b0;

        wait (m_axis_tvalid);
        @(posedge clk);
        if (signed'(m_axis_tdata[15:0]) !== 16'sd32767 || m_axis_tdata[48] !== 1'b1) begin
            $display("[TB][FAIL] Saturation test failed: score=%0d sat=%0b",
                     signed'(m_axis_tdata[15:0]), m_axis_tdata[48]);
            errors = errors + 1;
        end else begin
            $display("[TB] Saturation & hot-update test PASSED: score=%0d sat=%0b",
                     signed'(m_axis_tdata[15:0]), m_axis_tdata[48]);
        end

        axil_read(REG_STATUS, reg_val);
        if (reg_val[0] !== 1'b1) begin
            $display("[TB][FAIL] Expected sat_sticky=1 in REG_STATUS");
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("========================================================");
            $display("  GATE G2 PASSED: %0d vectors, 0 LSB errors!", NUM_VECTORS);
            $display("========================================================");
        end else begin
            $display("========================================================");
            $display("  GATE G2 FAILED: %0d errors!", errors);
            $display("========================================================");
            $fatal(1, "Simulation failed with %0d errors", errors);
        end

        $finish;
    end

endmodule
