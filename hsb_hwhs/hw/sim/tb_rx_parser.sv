// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// tb_rx_parser: HSB's rx_parser, with patches/ applied, beside NVIDIA's unpatched one (rx_parser_ref,
// renamed by run.sh) on the same random frames: sensor-TX, bridge, low-speed and PTP frames, bad
// IPv4 checksums, FCS errors, frames for other hosts, gaps between and inside frames. Every output
// stream must carry the same beats in the same order; only the timing may differ. +busy: one to
// three idle cycles between frames and none inside them.
`timescale 1ns / 1ps

module rx_side #(parameter bit REF = 0) (
  input  logic         clk, rst,
  input  logic         in_valid, in_last, in_user,
  input  logic [511:0] in_data,
  input  logic [63:0]  in_keep,
  input  logic         btx_ready,
  output logic         stx_v, stx_l, output logic [511:0] stx_d, output logic [63:0] stx_k,
  output logic [71:0]  dest,
  output logic         btx_v, btx_l, output logic [511:0] btx_d, output logic [63:0] btx_k,
  output logic [1:0]   btx_u,
  output logic         ls_v, ls_l, output logic [7:0] ls_d, output logic [22:0] ls_u,
  output logic         ptp_v, ptp_l, output logic [511:0] ptp_d,
  output logic         sync
);
  import apb_pkg::*;
  localparam logic [47:0] MY_MAC = 48'h0293_C648_4D8E;
  localparam logic [31:0] MY_IP  = 32'hC0A8_0002;
  apb_m2s m2s = '0;
  apb_s2m s2m, s2m_qp;

  `define RX_PARSER_PORTS \
    .host_clk (clk), .host_rst (rst), .apb_clk (clk), .apb_rst (rst), \
    .i_dev_mac_addr (MY_MAC), .i_dev_ip_addr (MY_IP), .i_apb_m2s (m2s), .o_apb_s2m (s2m), \
    .i_apb_m2s_qp_ram (m2s), .o_apb_s2m_qp_ram (s2m_qp), .o_dest_info (dest), .o_ptp_sync_msg (sync), \
    .i_stx_ready (1'b1), \
    .i_axis_rx_tvalid (in_valid), .i_axis_rx_tdata (in_data), .i_axis_rx_tlast (in_last), \
    .i_axis_rx_tuser (in_user), .i_axis_rx_tkeep (in_keep), \
    .o_stx_axis_tvalid (stx_v), .o_stx_axis_tdata (stx_d), .o_stx_axis_tlast (stx_l), \
    .o_stx_axis_tuser (), .o_stx_axis_tkeep (stx_k), \
    .o_ptp_axis_tvalid (ptp_v), .o_ptp_axis_tdata (ptp_d), .o_ptp_axis_tlast (ptp_l), \
    .o_ptp_axis_tuser (), .o_ptp_axis_tkeep (), \
    .o_ls_axis_tvalid (ls_v), .o_ls_axis_tdata (ls_d), .o_ls_axis_tlast (ls_l), \
    .o_ls_axis_tuser (ls_u), .o_ls_axis_tkeep (), .i_ls_axis_tready (1'b1), \
    .o_btx_axis_tvalid (btx_v), .o_btx_axis_tdata (btx_d), .o_btx_axis_tlast (btx_l), \
    .o_btx_axis_tuser (btx_u), .o_btx_axis_tkeep (btx_k), .i_btx_axis_tready (btx_ready), \
    .o_ack_axis_tvalid (), .o_ack_axis_tdata (), .o_ack_axis_tlast (), .o_ack_axis_tuser (), \
    .o_ack_axis_tkeep (), .i_ack_axis_tready (1'b1)
  `define RX_PARSER_PARAMS \
    .AXI_DWIDTH (512), .AXI_LS_DWIDTH (8), .MTU (1500), .USER_WIDTH (17), .VLAN_DISABLE (1), \
    .NUM_LS_INST (6), .N_QP (1), .ENABLE_ROCE_ACK (0), .SYNC_CLK (1)

  if (REF) begin: g
    rx_parser_ref #(`RX_PARSER_PARAMS) u (`RX_PARSER_PORTS);
  end
  else begin: g
    rx_parser #(`RX_PARSER_PARAMS) u (`RX_PARSER_PORTS);
  end
endmodule

module tb_rx_parser;
  localparam int N = 3000;                           // frames
  localparam logic [47:0] MY_MAC    = 48'h0293_C648_4D8E;
  localparam logic [47:0] OTHER_MAC = 48'h0293_C648_4D90;
  localparam logic [47:0] PTP_MAC   = 48'h011B_1900_0000;
  localparam logic [31:0] MY_IP     = 32'hC0A8_0002;

  logic clk = 0, rst = 1;
  always #1.5625 clk = ~clk;

  logic         in_valid = 0, in_last = 0, in_user = 0;
  logic [511:0] in_data = '0;
  logic [63:0]  in_keep = '0;
  logic         btx_ready = 1;

  // outputs of the patched parser (d_) and the reference (r_)
  logic         d_stx_v, d_stx_l, d_btx_v, d_btx_l, d_ls_v, d_ls_l, d_ptp_v, d_ptp_l, d_sync;
  logic         r_stx_v, r_stx_l, r_btx_v, r_btx_l, r_ls_v, r_ls_l, r_ptp_v, r_ptp_l, r_sync;
  logic [511:0] d_stx_d, r_stx_d, d_btx_d, r_btx_d, d_ptp_d, r_ptp_d;
  logic [63:0]  d_stx_k, r_stx_k, d_btx_k, r_btx_k;
  logic [71:0]  d_dest, r_dest;
  logic [1:0]   d_btx_u, r_btx_u;
  logic [7:0]   d_ls_d, r_ls_d;
  logic [22:0]  d_ls_u, r_ls_u;

  rx_side #(.REF(0)) dut (
    .clk, .rst, .in_valid, .in_last, .in_user, .in_data, .in_keep, .btx_ready,
    .stx_v (d_stx_v), .stx_l (d_stx_l), .stx_d (d_stx_d), .stx_k (d_stx_k), .dest (d_dest),
    .btx_v (d_btx_v), .btx_l (d_btx_l), .btx_d (d_btx_d), .btx_k (d_btx_k), .btx_u (d_btx_u),
    .ls_v (d_ls_v), .ls_l (d_ls_l), .ls_d (d_ls_d), .ls_u (d_ls_u),
    .ptp_v (d_ptp_v), .ptp_l (d_ptp_l), .ptp_d (d_ptp_d), .sync (d_sync));
  rx_side #(.REF(1)) ref_ (
    .clk, .rst, .in_valid, .in_last, .in_user, .in_data, .in_keep, .btx_ready,
    .stx_v (r_stx_v), .stx_l (r_stx_l), .stx_d (r_stx_d), .stx_k (r_stx_k), .dest (r_dest),
    .btx_v (r_btx_v), .btx_l (r_btx_l), .btx_d (r_btx_d), .btx_k (r_btx_k), .btx_u (r_btx_u),
    .ls_v (r_ls_v), .ls_l (r_ls_l), .ls_d (r_ls_d), .ls_u (r_ls_u),
    .ptp_v (r_ptp_v), .ptp_l (r_ptp_l), .ptp_d (r_ptp_d), .sync (r_sync));

  // Each stream: beats from both sides queue up and are compared in order.
  typedef logic [663:0] beat_t;
  beat_t dq [4][$], rq [4][$];
  int    beats [4], errors = 0, kinds [10];
  string names [4] = '{"sensor-TX", "bridge", "low-speed", "PTP"};

  always @(posedge clk) if (!rst) begin
    if (d_stx_v)              dq[0].push_back({d_dest, d_stx_l, d_stx_k, d_stx_d});
    if (r_stx_v)              rq[0].push_back({r_dest, r_stx_l, r_stx_k, r_stx_d});
    if (d_btx_v && btx_ready) dq[1].push_back({d_btx_u, d_btx_l, d_btx_k, d_btx_d});
    if (r_btx_v && btx_ready) rq[1].push_back({r_btx_u, r_btx_l, r_btx_k, r_btx_d});
    if (d_ls_v)               dq[2].push_back({d_ls_u, d_ls_l, d_ls_d});
    if (r_ls_v)               rq[2].push_back({r_ls_u, r_ls_l, r_ls_d});
    // PTP frames also go to the bridge port and move only when it is ready
    if (d_ptp_v && btx_ready) dq[3].push_back({d_ptp_l, d_ptp_d});
    if (r_ptp_v && btx_ready) rq[3].push_back({r_ptp_l, r_ptp_d});
    for (int s = 0; s < 4; s++)
      while (dq[s].size() && rq[s].size()) begin
        automatic beat_t d = dq[s].pop_front(), r = rq[s].pop_front();
        beats[s]++;
        if (d !== r) begin
          errors++;
          if (errors < 6) $display("FAIL: %s beat %0d differs from the reference", names[s], beats[s]);
        end
      end
  end

  // PTP sync pulses come from the header stage, which the patch leaves alone: they must line up.
  always @(posedge clk) if (!rst && d_sync !== r_sync) begin
    errors++;
    if (errors < 6) $display("FAIL: PTP sync pulse differs at %0t", $time);
  end

  // ---- frames
  byte unsigned f [512];

  function automatic logic [15:0] csum(int off);
    logic [19:0] s = 0;
    for (int i = 0; i < 20; i += 2) s += {f[off+i], f[off+i+1]};
    s = s[15:0] + s[19:16];
    s = s[15:0] + s[16];
    return ~s[15:0];
  endfunction

  // kind: 0 sensor-TX, 1 bad IPv4 checksum, 2 FCS error, 3 bridge, 4 not IPv4, 5 ECB (low speed),
  // 6 RoCE ECB (low speed), 7 PTP, 8 other IP, 9 one-beat sensor-TX
  function automatic int build(int kind);
    int unsigned len = (kind == 9) ? $urandom_range(58, 64)
                     : (kind == 5 || kind == 6) ? $urandom_range(64, 100) : $urandom_range(58, 330);
    logic [47:0] dmac = (kind == 3) ? OTHER_MAC : (kind == 7) ? PTP_MAC : MY_MAC;
    logic [31:0] dip  = (kind == 8) ? 32'hC0A8_0099 : MY_IP;
    logic [15:0] port = (kind == 5) ? 16'h2000 : 16'h12B7;
    logic [23:0] qp   = (kind == 6) ? 24'h001000 : 24'h000002;
    logic [15:0] etype = (kind == 4) ? 16'h86DD : (kind == 7) ? 16'h88F7 : 16'h0800;
    logic [15:0] l;
    for (int i = 0; i < len; i++) f[i] = $urandom;
    for (int i = 0; i < 6; i++) begin
      f[i]     = dmac[47 - 8*i -: 8];
      f[6 + i] = OTHER_MAC[47 - 8*i -: 8];
    end
    f[12] = etype[15:8]; f[13] = etype[7:0];
    if (kind == 7) begin
      f[14] = 8'($urandom_range(0, 1) ? 0 : 8);   // PTP message type: Sync or Follow_Up
      return len;
    end
    l = 16'(len - 14);
    f[14] = 8'h45; f[15] = 0; f[16] = l[15:8]; f[17] = l[7:0];
    f[20] = 8'h40; f[21] = 0; f[22] = 64; f[23] = 8'h11; f[24] = 0; f[25] = 0;
    for (int i = 0; i < 4; i++) begin
      f[26 + i] = 8'(32'hC0A8_0001 >> (24 - 8*i));
      f[30 + i] = 8'(dip >> (24 - 8*i));
    end
    l = 16'(len - 34);
    f[34] = 8'h12; f[35] = 8'h34; f[36] = port[15:8]; f[37] = port[7:0]; f[38] = l[15:8]; f[39] = l[7:0];
    f[40] = 0; f[41] = 0;
    f[42] = $urandom_range(0, 1) ? 8'h24 : 8'h2A;   // UC SEND only or UC RDMA WRITE only
    f[47] = qp[23:16]; f[48] = qp[15:8]; f[49] = qp[7:0];
    {f[24], f[25]} = csum(14);
    if (kind == 1) f[25] ^= 8'(1 << $urandom_range(0, 7));
    return len;
  endfunction

  task automatic send(int len, bit fcs_err, bit gaps);
    for (int b = 0; b * 64 < len; b++) begin
      for (int i = 0; i < 64; i++) begin
        in_data[i*8 +: 8] = (b*64 + i < len) ? f[b*64 + i] : 8'h00;
        in_keep[i]        = (b*64 + i < len);
      end
      in_valid = 1;
      in_last  = ((b + 1) * 64 >= len);
      in_user  = in_last && fcs_err;
      @(negedge clk);
      in_valid = 0; in_last = 0; in_user = 0;
      if (gaps && $urandom_range(0, 5) == 0) repeat ($urandom_range(1, 3)) @(negedge clk);
    end
  endtask

  bit busy;
  initial begin
    busy = $test$plusargs("busy");
    repeat (20) @(posedge clk);
    rst <= 0;
    repeat (40) @(negedge clk);
    for (int n = 0; n < N; n++) begin
      automatic int r = $urandom_range(0, 99);
      automatic int kind = (r < 40) ? 0 : (r < 47) ? 1 : (r < 54) ? 2 : (r < 66) ? 3 : (r < 70) ? 4 :
                 (r < 72) ? 5 : (r < 74) ? 6 : (r < 78) ? 7 : (r < 82) ? 8 : 9;
      automatic int len = build(kind);
      kinds[kind]++;
      send(len, kind == 2, !busy);
      if (kind == 5 || kind == 6) repeat (2 * len) @(negedge clk);   // let the 8-bit low-speed port drain
      else repeat (busy ? $urandom_range(1, 3) : $urandom_range(0, 12)) @(negedge clk);
    end
    repeat (3000) @(posedge clk);
    for (int s = 0; s < 4; s++)
      if (dq[s].size() || rq[s].size()) begin
        errors++;
        $display("FAIL: %s: %0d beats left from the patched parser, %0d from the reference", names[s],
                 dq[s].size(), rq[s].size());
      end
    if (dut.g.u.parser_ipv4_chksum_err_cnt !== ref_.g.u.parser_ipv4_chksum_err_cnt || kinds[1] == 0) begin
      errors++;
      $display("FAIL: IPv4 checksum error count %0d, reference %0d", dut.g.u.parser_ipv4_chksum_err_cnt,
               ref_.g.u.parser_ipv4_chksum_err_cnt);
    end
    if (beats[0] == 0 || beats[1] == 0 || beats[2] == 0 || beats[3] == 0) begin
      errors++;
      $display("FAIL: a stream carried nothing");
    end
    $display("%0d frames: %0d sensor-TX, %0d bridge, %0d low-speed, %0d PTP beats matched%s", N,
             beats[0], beats[1], beats[2], beats[3], busy ? " (+busy)" : "");
    if (errors) $fatal(1, "FAILED: %0d error(s)", errors);
    $display("PASS");
    $finish;
  end

  // bridge port backpressure, light enough that the input buffer never fills
  always @(posedge clk) btx_ready <= ($urandom_range(0, 9) != 0);
endmodule
