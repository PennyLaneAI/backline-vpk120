// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_mrmac_tx_cdc_rst.sv - reset test of mrmac_tx_cdc: after a few frames have gone out, one side's
// reset pulses for 1, 2, 4 or 8 of its clocks, four times each at drifting clock phases; with
// nothing sent since, no beat may come out.

`timescale 1ns/1ps

module tb_mrmac_tx_cdc_rst;
    logic s_clk = 0, m_clk = 0, s_rst = 1, m_rst = 1;
    always #1.5625 s_clk = ~s_clk;   // 320 MHz
    initial begin
        #0.4;
        forever #0.7758 m_clk = ~m_clk;   // 644.53 MHz
    end

    logic [511:0] s_tdata = '0;
    logic [63:0]  s_tkeep = '1;
    logic         s_tlast = 0, s_tvalid = 0, s_tready;
    logic [255:0] m_tdata;
    logic [31:0]  m_tkeep;
    logic         m_tlast, m_tvalid;
    wire          m_tready = 1'b1;

    mrmac_tx_cdc #(.AW(5)) dut (.*);

    int  errors = 0, extra = 0;
    always @(posedge m_clk) if (m_tvalid && !m_rst) extra++;

    initial begin
        for (int side = 0; side < 2; side++) for (int k = 0; k < 4; k++) for (int n = 0; n < 4; n++) begin
            automatic int pulse = 1 << k;
            s_rst = 1;
            m_rst = 1;
            repeat (10) @(negedge s_clk);
            s_rst = 0;
            m_rst = 0;
            repeat (10) @(negedge s_clk);
            for (int f = 0; f < 5; f++) begin   // five frames of two words
                for (int w = 0; w < 2; w++) begin
                    s_tvalid = 1;
                    s_tlast  = (w == 1);
                    s_tdata  = {16{$urandom}};
                    @(negedge s_clk);
                    while (!s_tready) @(negedge s_clk);
                end
                s_tvalid = 0;
                repeat (4) @(negedge s_clk);
            end
            repeat (60) @(negedge m_clk);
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
            repeat (80) @(negedge m_clk);
            if (extra != 0) begin
                errors++;
                $display("FAIL: %s reset for %0d clocks: %0d beats out with nothing sent",
                         side ? "write side" : "read side", pulse, extra);
            end
        end
        if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
        $display("PASS");
        $finish;
    end
endmodule
