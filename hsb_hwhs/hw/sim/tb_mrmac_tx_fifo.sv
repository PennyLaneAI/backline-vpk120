// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_mrmac_tx_fifo.sv - random test of mrmac_tx_fifo. Sends 3000 frames with random lengths,
// pauses and output stalls, and checks that:
//   - every beat comes out, in order and unchanged
//   - a frame starts going out only after its last beat went in
//   - once a frame starts, it comes out without gaps

`timescale 1ns/1ps

module tb_mrmac_tx_fifo;
    localparam int DW = 256, DEPTH = 256, FRAMES = 3000;

    logic clk = 0, rst = 1;
    always #0.776 clk = ~clk;

    logic [DW-1:0]   s_tdata = '0, m_tdata;
    logic [DW/8-1:0] s_tkeep = '0, m_tkeep;
    logic            s_tlast = 0, s_tvalid = 0, s_tready;
    logic            m_tlast, m_tvalid, m_tready = 0;

    mrmac_tx_fifo #(.DW(DW), .DEPTH(DEPTH)) dut (.*);

    int errors = 0;
    int in_beats = 0, out_beats = 0, in_frames = 0, out_frames = 0;
    bit fired = 0, out_in_frame = 0;

    // Input: mostly 1-6 beat frames, some up to 200. Half the frames wait first, long enough for
    // the FIFO to empty. Beat number n carries the value n.
    int len = 0, sent = 0, made = 0, idle = 0;
    always @(posedge clk) fired <= s_tvalid && s_tready;
    always @(negedge clk) begin
        if (!rst) begin
            if (s_tvalid && fired) begin
                sent++;
                if (s_tlast) begin len = 0; sent = 0; end
                s_tvalid = 0;
            end
            if (len == 0 && made < FRAMES) begin
                len = ($urandom_range(0, 9) == 0) ? $urandom_range(1, 200) : $urandom_range(1, 6);
                idle = ($urandom_range(0, 1) == 0) ? $urandom_range(1, 400) : 0;
                made++;
            end
            if (idle > 0) idle--;
            else if (!s_tvalid && len > 0 && $urandom_range(0, 3) != 0) begin
                s_tvalid = 1;
                s_tdata  = DW'(in_beats);
                s_tlast  = (sent == len - 1);
                s_tkeep  = s_tlast ? ((DW / 8)'($urandom) | (DW / 8)'(1)) : '1;
            end
            // Output: ready on about 60% of clocks, like MRMAC, with a rare long stall
            m_tready = ($urandom_range(0, 99) < 60) && ($urandom_range(0, 499) != 0);
        end
    end

    always @(posedge clk) begin
        if (s_tvalid && s_tready) begin
            in_beats++;
            if (s_tlast) in_frames++;
        end
        if (out_in_frame && !m_tvalid) begin
            errors++;
            if (errors < 10) $display("FAIL: gap inside frame %0d at beat %0d", out_frames, out_beats);
        end
        if (m_tvalid && m_tready) begin
            if (m_tdata != DW'(out_beats)) begin
                errors++;
                if (errors < 10) $display("FAIL: beat %0d carries %0d", out_beats, m_tdata[31:0]);
            end
            if (!out_in_frame && out_frames >= in_frames) begin
                errors++;
                if (errors < 10) $display("FAIL: frame %0d started before its last beat went in", out_frames);
            end
            out_beats++;
            out_in_frame = !m_tlast;
            if (m_tlast) out_frames++;
        end
    end

    initial begin
        repeat (5) @(negedge clk);
        rst = 0;
        wait (out_frames == FRAMES);
        repeat (10) @(posedge clk);
        if (out_beats != in_beats) begin
            errors++;
            $display("FAIL: %0d beats in, %0d out", in_beats, out_beats);
        end
        $display("%0d frames, %0d beats", out_frames, out_beats);
        if (errors == 0) begin
            $display("PASS");
            $finish;
        end else begin
            $fatal(1, "FAILED: %0d check(s)", errors);
        end
    end
    initial begin
        #10ms;
        $fatal(1, "FAILED: timeout, %0d of %0d frames out", out_frames, FRAMES);
    end
endmodule
