// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// mrmac_rx_cdc.sv - MRMAC's received frames, 32-byte beats on its 644.53 MHz receive clock, to
// HSB's 64-byte words on HSB's clock. Two beats make a word; a frame's last beat ends its word.
// Words go into a 16-word RAM; the word count crosses in Gray code, and the read side sends one
// word per clock while any is waiting. HSB never pauses its receive side once it is up, and
// MRMAC's rate (100G) is below one word per HSB clock @ 320MHz, so there is no backpressure.

`timescale 1ps/1ps
`default_nettype none

module mrmac_rx_cdc (
    input  wire          s_clk,      // MRMAC receive clock
    input  wire          s_rst,
    input  wire [255:0]  s_tdata,
    input  wire [31:0]   s_tkeep,
    input  wire          s_tlast,
    input  wire          s_tuser,    // frame error, on the last beat
    input  wire          s_tvalid,

    input  wire          m_clk,      // HSB's clock
    input  wire          m_rst,
    output logic [511:0] m_tdata,
    output logic [63:0]  m_tkeep,
    output logic         m_tlast,
    output logic [63:0]  m_tuser,    // frame error on every byte of the last word
    output logic         m_tvalid
);
    localparam int AW = 4;           // 16 words

    // Each side resets when either does: assertion is immediate, release is synchronous. The read
    // side leaves reset 6 of its clocks after the write side, once the write side's word count of 0
    // has crossed, so it never sees a count from before the reset.
    wire  m_rst_s, s_rst_m;
    wire  s_any = s_rst || m_rst_s;
    logic srst, mrst;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(1)) u_m2s (
        .src_arst(m_rst), .dest_clk(s_clk), .dest_arst(m_rst_s));
    xpm_cdc_async_rst #(.DEST_SYNC_FF(6), .RST_ACTIVE_HIGH(1)) u_s2m (
        .src_arst(s_any || srst), .dest_clk(m_clk), .dest_arst(s_rst_m));

    // Both resets registered on their own clock
    always_ff @(posedge s_clk) srst <= s_any;
    always_ff @(posedge m_clk) mrst <= m_rst || s_rst_m;

    //------------------------------------------------------------------------------------------//
    // Write side: MRMAC's outputs registered first, then the low beat of a word into lo, the
    // high beat (zeros for a last word with no high beat) and the last and error bits into hi.
    //------------------------------------------------------------------------------------------//
    logic         r_v, r_l, r_e;
    logic [255:0] r_d;
    logic [31:0]  r_k;
    always_ff @(posedge s_clk) begin
        r_v <= !srst && s_tvalid;
        r_d <= s_tdata;
        r_k <= s_tkeep;
        r_l <= s_tlast;
        r_e <= s_tuser;
    end

    (* max_fanout = 48 *) logic half;   // the low beat of word wp is in
    logic [AW:0]  wp;
    (* ram_style = "distributed" *) logic [287:0] lo_ram [1 << AW];
    (* ram_style = "distributed" *) logic [289:0] hi_ram [1 << AW];
    wire          lo_we = r_v && !half;
    wire          hi_we = r_v && (half || r_l);     // the word is finished

    always_ff @(posedge s_clk) begin
        if (lo_we) lo_ram[wp[AW-1:0]] <= {r_k, r_d};
        if (hi_we) hi_ram[wp[AW-1:0]] <= {r_l && r_e, r_l, half ? r_k : 32'd0, half ? r_d : 256'd0};
    end

    always_ff @(posedge s_clk) begin
        if (srst) begin
            half <= 1'b0;
            wp   <= '0;
        end else begin
            if (r_v) half <= !half && !r_l;
            if (hi_we) wp <= wp + 1'b1;
        end
    end

    // The macro's source register takes wp's next value, so it changes on the clock the word is
    // written. The read side reads a word two clocks or more after its count arrives.
    wire [AW:0] wp_m;
    xpm_cdc_gray #(.DEST_SYNC_FF(2), .REG_OUTPUT(0), .WIDTH(AW + 1)) u_wp (
        .src_clk(s_clk), .src_in_bin(wp + (AW + 1)'(hi_we)), .dest_clk(m_clk), .dest_out_bin(wp_m));

    //------------------------------------------------------------------------------------------//
    // Read side: one word per clock while the write side is ahead
    //------------------------------------------------------------------------------------------//
    logic [AW:0] rp;
    logic        m_err;
    wire         ready = rp != wp_m;

    always_ff @(posedge m_clk) begin
        if (mrst) begin
            rp       <= '0;
            m_tvalid <= 1'b0;
        end else begin
            m_tvalid <= ready;
            if (ready) rp <= rp + 1'b1;
        end
        {m_err, m_tlast, m_tkeep[63:32], m_tdata[511:256]} <= hi_ram[rp[AW-1:0]];
        {m_tkeep[31:0], m_tdata[255:0]}                    <= lo_ram[rp[AW-1:0]];
    end
    assign m_tuser = {64{m_err}};
endmodule

`default_nettype wire
