// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_mrmac_rx_cdc.sv - random test of mrmac_rx_cdc: frames of 2 to 50 beats (64 bytes or more) at
// 644.53 MHz, with gaps between and inside frames and random frame errors, into 64-byte words at
// 320 MHz. Checks every word's data, keep, last and error, in order, and prints how long after a
// frame's last beat its last word comes out. +busy: frames as fast as a 100G link delivers them
// (20 bytes of preamble and gap each).

`timescale 1ps/1ps

module tb_mrmac_rx_cdc;
    localparam int FRAMES = 4000;

    logic clk = 0, clk2 = 0, rst = 1;
    bit   busy;
    initial busy = $test$plusargs("busy");
    always #776 clk = ~clk;                  // 644.33 MHz, close enough
    initial begin
        #($urandom_range(0, 3124));          // unrelated phase
        forever #1562 clk2 = ~clk2;          // 320 MHz, close enough
    end

    logic [255:0] s_tdata = '0;
    logic [31:0]  s_tkeep = '0;
    logic         s_tlast = 0, s_tuser = 0, s_tvalid = 0;
    logic [511:0] m_tdata;
    logic [63:0]  m_tkeep, m_tuser;
    logic         m_tlast, m_tvalid;

    mrmac_rx_cdc dut (.s_clk(clk), .s_rst(rst), .s_tdata, .s_tkeep, .s_tlast, .s_tuser, .s_tvalid,
                      .m_clk(clk2), .m_rst(rst), .m_tdata, .m_tkeep, .m_tlast, .m_tuser, .m_tvalid);

    typedef struct packed {
        logic [511:0] data;
        logic [63:0]  keep;
        logic         last;
        logic         err;
    } word_t;
    word_t expect_q[$];
    int errors = 0, words = 0, frames_out = 0, frames_in = 0;
    realtime last_in [$];
    realtime lat_min = 1e9, lat_max = 0, lat_sum = 0;
    real credit = 0;

    // Source, on the falling edge of clk
    initial begin
        repeat (20) @(negedge clk);
        rst = 0;
        repeat (20) @(negedge clk);
        for (int f = 0; f < FRAMES; f++) begin
            automatic int beats = ($urandom_range(0, 3) == 0) ? $urandom_range(2, 50) : $urandom_range(2, 6);
            automatic int last_bytes = $urandom_range(1, 32);
            automatic bit err = ($urandom_range(0, 9) == 0);
            automatic word_t w = '0;
            for (int b = 0; b < beats; b++) begin
                automatic logic [255:0] d;
                automatic logic [31:0]  k = (b == beats - 1) ? 32'((33'd1 << last_bytes) - 1) : '1;
                for (int i = 0; i < 8; i++) d[32 * i +: 32] = $urandom;
                s_tdata  = d;
                s_tkeep  = k;
                s_tlast  = (b == beats - 1);
                s_tuser  = (b == beats - 1) ? err : $urandom_range(0, 1);
                s_tvalid = 1;
                if (b == beats - 1) last_in.push_back($realtime + 776);
                if (b % 2 == 0) begin
                    w = '0;
                    w.data[255:0] = d;
                    w.keep[31:0]  = k;
                end else begin
                    w.data[511:256] = d;
                    w.keep[63:32]   = k;
                end
                if (b % 2 == 1 || b == beats - 1) begin
                    w.last = (b == beats - 1);
                    w.err  = w.last && err;
                    expect_q.push_back(w);
                end
                @(negedge clk);
                s_tvalid = 0;
                credit -= 32.0;
                if (b == beats - 1) credit -= 20.0;
                while (credit < 0) begin             // 100G: 19.39 bytes of line time per clock
                    @(negedge clk);
                    credit += 19.39;
                end
                if (!busy && $urandom_range(0, 7) == 0) repeat ($urandom_range(1, 3)) @(negedge clk);
            end
            frames_in++;
            if (!busy && $urandom_range(0, 1)) repeat ($urandom_range(1, 8)) @(negedge clk);
        end
        repeat (40) @(negedge clk);
        if (expect_q.size() != 0 || frames_out != frames_in) begin
            errors++;
            $display("FAIL: %0d words never came out, %0d of %0d frames", expect_q.size(), frames_out, frames_in);
        end
        $display("%0d frames, %0d words%s", frames_out, words, busy ? " (+busy)" : "");
        $display("last word out after the last beat in: %.2f to %.2f ns, mean %.2f",
                 lat_min / 1000, lat_max / 1000, lat_sum / frames_out / 1000);
        if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
        $display("PASS");
        $finish;
    end

    // A word finished while the previous one still waits would be lost
    always @(posedge clk) if (!rst && dut.hi_we && dut.wp - dut.rp >= 5'd15) begin
        errors++;
        $display("FAIL: word lost at %0t", $time);
    end

    always @(posedge clk2) if (!rst && m_tvalid) begin
        word_t want;
        if (expect_q.size() == 0) begin
            errors++;
            if (errors < 10) $display("FAIL: word %0d with nothing sent", words);
        end else begin
            want = expect_q.pop_front();
            if (m_tdata !== want.data || m_tkeep !== want.keep || m_tlast !== want.last ||
                m_tuser !== {64{want.err}}) begin
                errors++;
                if (errors < 10) $display("FAIL: word %0d: last %b keep %h err %b, want %b %h %b", words,
                                          m_tlast, m_tkeep, m_tuser[0], want.last, want.keep, want.err);
            end
        end
        words++;
        if (m_tlast) begin
            automatic realtime l = $realtime - last_in.pop_front();
            lat_min = (l < lat_min) ? l : lat_min;
            lat_max = (l > lat_max) ? l : lat_max;
            lat_sum += l;
            frames_out++;
        end
    end
endmodule
