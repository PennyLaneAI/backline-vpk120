// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_mrmac_tx_cdc.sv - random test of mrmac_tx_cdc, 64-byte words at 320 MHz in, 32-byte beats at
// 644.53 MHz out, at a random phase between the clocks. Sends 4000 frames of random length,
// last-word size, input pauses and MRMAC stalls, and checks that:
//   - every beat comes out in order with the right data, keep and last
//   - a frame starts going out only after its last word went in
//   - once a frame starts, it comes out without gaps
// +busy sends words back to back and keeps m_tready high, so frames follow each other closely.
// Also prints how long after its last word went in a frame that found the FIFO empty reaches
// MRMAC's port.

`timescale 1ns/1ps

module tb_mrmac_tx_cdc;
    localparam int AW = 5, FRAMES = 4000, MAXW = 1 << AW;

    logic s_clk = 0, m_clk = 0, s_rst = 1, m_rst = 1;
    always #1.5625 s_clk = ~s_clk;   // 320 MHz
    initial begin
        #($urandom_range(0, 1551) / 1000.0);   // unrelated phase
        forever #0.7758 m_clk = ~m_clk;       // 644.53 MHz
    end

    logic [511:0] s_tdata = '0;
    logic [63:0]  s_tkeep = '0;
    logic         s_tlast = 0, s_tvalid = 0, s_tready;
    logic [255:0] m_tdata;
    logic [31:0]  m_tkeep;
    logic         m_tlast, m_tvalid, m_tready = 0;

    mrmac_tx_cdc #(.AW(AW)) dut (.*);

    typedef struct packed {
        logic [255:0] data;
        logic [31:0]  keep;
        logic         last;
    } beat_t;
    beat_t expect_q[$];

    int errors = 0;
    realtime last_in [$];                // when each frame's last word went in, not yet started
    realtime lat_min = 1e9, lat_max = 0, lat_sum = 0;
    int      lat_n = 0;
    logic    m_tvalid_d = 0;
    int in_words = 0, in_frames = 0, out_beats = 0, out_frames = 0;
    bit fired = 0, out_in_frame = 0;

    // Input: frames of 1-4 words mostly, up to MAXW; a random last-word size; pauses between and
    // inside frames, and now and then a long one that lets the FIFO empty.
    int len = 0, sent = 0, made = 0, idle = 0;
    bit busy_run = $test$plusargs("busy");
    always @(posedge s_clk) fired <= s_tvalid && s_tready;
    always @(negedge s_clk) begin
        if (!s_rst) begin
            if (s_tvalid && fired) begin
                sent++;
                if (s_tlast) begin len = 0; sent = 0; end
                s_tvalid = 0;
            end
            if (len == 0 && made < FRAMES) begin
                len = ($urandom_range(0, 7) == 0) ? $urandom_range(1, MAXW) : $urandom_range(1, 4);
                idle = (!busy_run && $urandom_range(0, 9) == 0) ? $urandom_range(1, 300) : 0;
                made++;
            end
            if (idle > 0) idle--;
            else if (!s_tvalid && len > 0 && (busy_run || $urandom_range(0, 4) != 0)) begin
                s_tvalid = 1;
                for (int i = 0; i < 16; i++) s_tdata[32 * i +: 32] = $urandom;
                s_tlast = (sent == len - 1);
                s_tkeep = s_tlast ? 64'((65'd1 << $urandom_range(1, 64)) - 1) : '1;
            end
        end
    end

    always @(posedge s_clk) begin
        if (s_tvalid && s_tready) begin
            beat_t lo, hi;
            lo = '{data: s_tdata[255:0], keep: s_tkeep[31:0], last: s_tlast && s_tkeep[63:32] == '0};
            hi = '{data: s_tdata[511:256], keep: s_tkeep[63:32], last: s_tlast};
            expect_q.push_back(lo);
            if (s_tkeep[63:32] != '0) expect_q.push_back(hi);
            in_words++;
            if (s_tlast) begin
                in_frames++;
                last_in.push_back($realtime);
            end
        end
    end

    // MRMAC: ready on about 80% of clocks, with a rare long stall
    always @(negedge m_clk)
        m_tready = busy_run || (($urandom_range(0, 99) < 80) && ($urandom_range(0, 999) != 0));

    // Latency: m_tvalid rising from idle is a frame becoming ready
    always @(posedge m_clk) begin
        if (m_tvalid && !m_tvalid_d && last_in.size() > 0) begin
            automatic realtime l = $realtime - last_in[0];
            lat_min = (l < lat_min) ? l : lat_min;
            lat_max = (l > lat_max) ? l : lat_max;
            lat_sum += l;
            lat_n++;
        end
        if (m_tvalid && m_tready && !out_in_frame && last_in.size() > 0) void'(last_in.pop_front());
        m_tvalid_d <= m_tvalid;
    end

    always @(posedge m_clk) begin
        if (out_in_frame && !m_tvalid) begin
            errors++;
            if (errors < 10) $display("FAIL: gap inside frame %0d at beat %0d", out_frames, out_beats);
        end
        if (m_tvalid && m_tready) begin
            beat_t got, want;
            got = '{data: m_tdata, keep: m_tkeep, last: m_tlast};
            if (expect_q.size() == 0) begin
                errors++;
                if (errors < 10) $display("FAIL: beat %0d with nothing sent", out_beats);
            end else begin
                want = expect_q.pop_front();
                if (got != want) begin
                    errors++;
                    if (errors < 10)
                        $display("FAIL: beat %0d: data %h keep %h last %b, want %h %h %b", out_beats,
                                 got.data[31:0], got.keep, got.last, want.data[31:0], want.keep, want.last);
                end
            end
            if (!out_in_frame && out_frames >= in_frames) begin
                errors++;
                if (errors < 10) $display("FAIL: frame %0d started before its last word went in", out_frames);
            end
            out_beats++;
            out_in_frame = !m_tlast;
            if (m_tlast) out_frames++;
        end
    end

    initial begin
        repeat (6) @(negedge m_clk);
        m_rst = 0;
        repeat (5) @(negedge s_clk);
        s_rst = 0;
        wait (out_frames == FRAMES);
        repeat (20) @(posedge m_clk);
        if (expect_q.size() != 0) begin
            errors++;
            $display("FAIL: %0d beats never came out", expect_q.size());
        end
        $display("%0d frames, %0d words in, %0d beats out", out_frames, in_words, out_beats);
        if (lat_n > 0)
            $display("start after the last word went in, from empty: %.2f to %.2f ns, mean %.2f (%0d frames)",
                     lat_min, lat_max, lat_sum / lat_n, lat_n);
        if (errors == 0) begin
            $display("PASS");
            $finish;
        end else begin
            $fatal(1, "FAILED: %0d check(s)", errors);
        end
    end
    initial begin
        #20ms;
        $fatal(1, "FAILED: timeout, %0d of %0d frames out", out_frames, FRAMES);
    end
endmodule
