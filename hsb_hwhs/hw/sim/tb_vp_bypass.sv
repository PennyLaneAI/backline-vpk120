// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_vp_bypass: HSB's virtual_port with BYPASS_SINGLE_BEAT (patches/0006) against random packets of
// 1 to 5 beats, random gaps and a sink that stalls at random. Every beat must come out once, in
// order, with its tlast. +busy: back-to-back packets and a sink that stalls more.
`timescale 1ns / 1ps
module tb_vp_bypass #(parameter int BYPASS = 1);
  localparam int W = 512;
  localparam int N = 4000;  // packets

  logic clk = 0, rst = 1;
  always #1.5625 clk = ~clk;

  logic [W-1:0] din;
  logic         din_valid, din_tlast;
  logic         afull, empty;
  logic         o_tvalid, o_tlast, o_tready;
  logic [W-1:0] o_tdata;

  virtual_port #(
    .DIN_WIDTH ( W ), .VP_SIZE ( W ), .DOUT_WIDTH ( W ), .CTRL_WIDTH ( 1 ), .DYNAMIC_VP ( 0 ),
    .SINGLE_CLOCK ( 1 ), .BYPASS_SINGLE_BEAT ( BYPASS ), .MTU ( 1500 )
  ) dut (
    .i_sclk ( clk ), .i_srst ( rst ), .i_pclk ( clk ), .i_prst ( rst ),
    .din ( din ), .din_valid ( din_valid ), .din_tlast ( din_tlast ), .ctrl ( din_valid ),
    .is_empty ( empty ), .almost_full ( afull ),
    .o_axis_tvalid ( o_tvalid ), .o_axis_tlast ( o_tlast ), .o_axis_tdata ( o_tdata ),
    .o_axis_tkeep ( ), .o_axis_tuser ( ), .i_axis_tready ( o_tready )
  );

  bit busy;
  int errors = 0, sent = 0, got = 0, bypassed = 0;
  logic [W:0] expect_q [$];   // {tlast, data}

  // source: packets of 1 to 5 beats, each beat holding its packet and beat number. Driven on the
  // falling edge, so the DUT samples settled inputs.
  initial begin
    busy = $test$plusargs("busy");
    din_valid = 0; din_tlast = 0; din = '0;
    repeat (10) @(posedge clk);
    rst <= 0;
    repeat (10) @(negedge clk);
    for (int p = 0; p < N; p++) begin
      automatic int len = (p % 3 == 0) ? 1 : $urandom_range(1, 5);
      for (int b = 0; b < len; b++) begin
        while (afull) begin
          din_valid = 0;
          @(negedge clk);
        end
        din       = {$urandom, $urandom, 32'(p), 32'(b), {(W - 128){1'b0}}};
        din_valid = 1;
        din_tlast = (b == len - 1);
        expect_q.push_back({din_tlast, din});
        sent++;
        @(negedge clk);
        din_valid = 0;
        if (!busy && $urandom_range(0, 3) == 0) repeat ($urandom_range(1, 12)) @(negedge clk);
      end
      if (!busy) repeat ($urandom_range(0, 20)) @(negedge clk);
    end
    repeat (400) @(posedge clk);
    if (got != sent || expect_q.size() != 0) begin
      errors++;
      $display("FAIL: sent %0d beats, got %0d, %0d left", sent, got, expect_q.size());
    end
    if (BYPASS && bypassed == 0) begin
      errors++;
      $display("FAIL: no beat took the bypass");
    end
    $display("%0d packets, %0d beats, %0d bypassed%s", N, sent, bypassed, busy ? " (+busy)" : "");
    if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
    $display("PASS");
    $finish;
  end

  // sink: stalls at random
  always @(posedge clk) o_tready <= rst ? 0 : ($urandom_range(0, 99) >= (busy ? 50 : 20));

  always @(posedge clk) begin
    if (!rst && dut.byp_take) bypassed++;
    if (!rst && o_tvalid && o_tready) begin
      automatic logic [W:0] e;
      if (expect_q.size() == 0) begin
        errors++;
        $display("FAIL: beat out with none expected");
      end else begin
        e = expect_q.pop_front();
        if ({o_tlast, o_tdata} !== e) begin
          errors++;
          if (errors < 5) $display("FAIL: beat %0d: got last %0d pkt %0d beat %0d, expected last %0d pkt %0d beat %0d",
                                   got, o_tlast, o_tdata[W-65 -: 32], o_tdata[W-97 -: 32], e[W], e[W-65 -: 32], e[W-97 -: 32]);
        end
      end
      got++;
    end
  end
endmodule
