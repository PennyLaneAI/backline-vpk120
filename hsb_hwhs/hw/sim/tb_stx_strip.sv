// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_stx_strip: HSB's sensor_tx_pkt_proc, with patches/ applied, and NVIDIA's unpatched one
// (sensor_tx_pkt_proc_ref, renamed by run.sh) on the same random RoCE frames of 55 to 400 bytes.
// Each must deliver every frame's payload (the 54 header bytes and 4 ICRC bytes dropped) byte for
// byte, with tlast on its last beat, and nothing for a frame without payload. Frames go back to
// back or with gaps between them; +gaps also puts idle cycles inside frames, which only the
// patched module is checked against.
`timescale 1ns / 1ps
module tb_stx_strip;
  localparam int W = 512, K = W / 8, N = 4000;

  logic clk = 0, rst = 1;
  always #1.5625 clk = ~clk;

  logic         in_v = 0, in_l = 0;
  logic [W-1:0] in_d [1];
  logic [K-1:0] in_k [1];
  logic [71:0]  dest [1];
  logic         d_v, d_l, r_v, r_l;
  logic [W-1:0] d_d [1], r_d [1];
  logic [K-1:0] d_k [1], r_k [1];

  sensor_tx_pkt_proc #(.AXI_DWIDTH(W), .NUM_HOST(1), .NUM_SENSOR(1)) dut (
    .host_clk (clk), .host_rst (rst), .i_dest_info (dest),
    .i_axis_tvalid (in_v), .i_axis_tdata (in_d), .i_axis_tlast (in_l), .i_axis_tuser (1'b0), .i_axis_tkeep (in_k),
    .o_axis_tvalid (d_v), .o_axis_tdata (d_d), .o_axis_tlast (d_l), .o_axis_tuser (), .o_axis_tkeep (d_k));
  sensor_tx_pkt_proc_ref #(.AXI_DWIDTH(W), .NUM_HOST(1), .NUM_SENSOR(1)) ref_ (
    .host_clk (clk), .host_rst (rst), .i_dest_info (dest),
    .i_axis_tvalid (in_v), .i_axis_tdata (in_d), .i_axis_tlast (in_l), .i_axis_tuser (1'b0), .i_axis_tkeep (in_k),
    .o_axis_tvalid (r_v), .o_axis_tdata (r_d), .o_axis_tlast (r_l), .o_axis_tuser (), .o_axis_tkeep (r_k));

  // expected payload beats, {last, keep, data}, one queue per checked module
  typedef logic [W+K:0] beat_t;
  beat_t exp_q [2][$];
  int    errors = 0, beats [2], frames = 0;
  bit    gaps;

  task automatic check(int m, logic v, logic l, logic [K-1:0] k, logic [W-1:0] d);
    beat_t e;
    if (!v || (m == 1 && gaps)) return;
    if (exp_q[m].size() == 0) begin
      errors++;
      if (errors < 6) $display("FAIL: %s: beat with none expected", m ? "reference" : "patched");
      return;
    end
    e = exp_q[m].pop_front();
    beats[m]++;
    for (int i = 0; i < K; i++)
      if (e[W + i] && d[i*8 +: 8] !== e[i*8 +: 8]) begin
        errors++;
        if (errors < 6) $display("FAIL: %s beat %0d byte %0d", m ? "reference" : "patched", beats[m], i);
        break;
      end
    if ({l, k} !== e[W+K:W]) begin
      errors++;
      if (errors < 6) $display("FAIL: %s beat %0d: last %0d keep %h, expected last %0d keep %h",
                               m ? "reference" : "patched", beats[m], l, k, e[W+K], e[W+K-1:W]);
    end
  endtask

  always @(posedge clk) if (!rst) begin
    check(0, d_v, d_l, d_k[0], d_d[0]);
    check(1, r_v, r_l, r_k[0], r_d[0]);
  end

  byte unsigned f [512];

  task automatic send(int len);
    // expected: bytes 54 .. len-5 in 64-byte beats
    int p = 0, n = len - 58;
    while (p < n) begin
      beat_t e = '0;
      for (int i = 0; i < K && p + i < n; i++) begin
        e[i*8 +: 8] = f[54 + p + i];
        e[W + i]    = 1'b1;
      end
      p += K;
      e[W+K] = (p >= n);
      exp_q[0].push_back(e);
      exp_q[1].push_back(e);
    end
    dest[0] = 72'(1) << 49;
    for (int b = 0; b * K < len; b++) begin
      for (int i = 0; i < K; i++) begin
        in_d[0][i*8 +: 8] = (b*K + i < len) ? f[b*K + i] : 8'h00;
        in_k[0][i]        = (b*K + i < len);
      end
      in_v = 1;
      in_l = ((b + 1) * K >= len);
      @(negedge clk);
      in_v = 0; in_l = 0;
      if (gaps && $urandom_range(0, 3) == 0) repeat ($urandom_range(1, 3)) @(negedge clk);
    end
    frames++;
  endtask

  initial begin
    gaps = $test$plusargs("gaps");
    in_d[0] = '0; in_k[0] = '0; dest[0] = '0;
    repeat (10) @(posedge clk);
    rst <= 0;
    repeat (10) @(negedge clk);
    for (int n = 0; n < N; n++) begin
      automatic int r = $urandom_range(0, 9);
      automatic int len = (r < 3) ? $urandom_range(55, 64) : (r < 6) ? $urandom_range(65, 140) : $urandom_range(141, 400);
      for (int i = 0; i < len; i++) f[i] = $urandom;
      send(len);
      if ($urandom_range(0, 1)) repeat ($urandom_range(1, 6)) @(negedge clk);
    end
    repeat (50) @(posedge clk);
    for (int m = 0; m < 2; m++)
      if (exp_q[m].size() && !(m == 1 && gaps)) begin
        errors++;
        $display("FAIL: %s: %0d payload beats never came out", m ? "reference" : "patched", exp_q[m].size());
      end
    $display("%0d frames: %0d payload beats from the patched module, %0d from the reference%s", frames,
             beats[0], beats[1], gaps ? " (+gaps, reference not checked)" : "");
    if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
    $display("PASS");
    $finish;
  end
endmodule
