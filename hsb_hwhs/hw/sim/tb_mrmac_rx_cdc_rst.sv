// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_mrmac_rx_cdc_rst.sv - reset test of mrmac_rx_cdc: after a few frames have gone through, one
// side's reset pulses for 1, 2, 4 or 8 of its clocks, four times each at drifting clock phases;
// with nothing received since, no word may come out.

`timescale 1ps/1ps

module tb_mrmac_rx_cdc_rst;
    logic s_clk = 0, m_clk = 0, s_rst = 1, m_rst = 1;
    always #776 s_clk = ~s_clk;          // 644.33 MHz
    initial begin
        #400;
        forever #1562 m_clk = ~m_clk;    // 320 MHz
    end

    logic [255:0] s_tdata = '0;
    logic [31:0]  s_tkeep = '1;
    logic         s_tlast = 0, s_tuser = 0, s_tvalid = 0;
    logic [511:0] m_tdata;
    logic [63:0]  m_tkeep, m_tuser;
    logic         m_tlast, m_tvalid;

    mrmac_rx_cdc dut (.*);

    int errors = 0, extra = 0;
    always @(posedge m_clk) if (m_tvalid && !m_rst) extra++;

    initial begin
        for (int side = 0; side < 2; side++) for (int k = 0; k < 4; k++) for (int n = 0; n < 4; n++) begin
            automatic int pulse = 1 << k;
            s_rst = 1;
            m_rst = 1;
            repeat (10) @(negedge m_clk);
            s_rst = 0;
            m_rst = 0;
            repeat (10) @(negedge m_clk);
            @(negedge s_clk);
            for (int f = 0; f < 5; f++) begin   // five frames of three beats: two words each
                for (int b = 0; b < 3; b++) begin
                    s_tvalid = 1;
                    s_tlast  = (b == 2);
                    s_tdata  = {8{$urandom}};
                    @(negedge s_clk);
                end
                s_tvalid = 0;
                repeat (4) @(negedge s_clk);
            end
            repeat (40) @(negedge m_clk);
            extra = 0;
            if (side == 0) begin
                m_rst = 1;
                repeat (pulse) @(negedge m_clk);
                m_rst = 0;
            end else begin
                @(negedge s_clk);
                s_rst = 1;
                repeat (pulse) @(negedge s_clk);
                s_rst = 0;
            end
            repeat (60) @(negedge m_clk);
            if (extra != 0) begin
                errors++;
                $display("FAIL: %s reset for %0d clocks: %0d words out with nothing received",
                         side ? "write side" : "read side", pulse, extra);
            end
        end
        if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
        $display("PASS");
        $finish;
    end
endmodule
