// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// mrmac_tx_cdc.sv - HSB's transmit frames into MRMAC: 64-byte words on HSB's clock in, 32-byte
// beats on MRMAC's 644.53 MHz transmit clock out, from registers straight into MRMAC. A frame
// starts going out only once all of it is in, because MRMAC cannot pause inside a frame. A frame
// can be at most 2**AW words.
//
// The write side counts whole frames; that count and the read pointer cross in Gray code. At
// 644.53 MHz the read side registers the RAM at the read pointer and the next address on every
// clock and moves one beat per clock towards MRMAC; a beat that moves while MRMAC is not ready
// waits in a spare register, so m_tready only reaches the output and spare registers. The RAM,
// its read registers, the spare and the output are cut into slices of SW bits, each with its own
// copies of the reset and of the state the beat needs, so no control signal crosses the whole beat.

`timescale 1ps/1ps
`default_nettype none

module mrmac_tx_cdc #(
    parameter int AW = 5
) (
    input  wire          s_clk,
    input  wire          s_rst,
    input  wire [511:0]  s_tdata,
    input  wire [63:0]   s_tkeep,
    input  wire          s_tlast,
    input  wire          s_tvalid,
    output logic         s_tready,

    input  wire          m_clk,      // MRMAC's transmit clock
    input  wire          m_rst,
    output wire  [255:0] m_tdata,    // MRMAC's transmit port
    output wire  [31:0]  m_tkeep,
    output wire          m_tlast,
    output logic         m_tvalid,
    input  wire          m_tready
);
    localparam int DEPTH = 1 << AW;
    localparam int BW    = 256 + 32 + 1;       // one beat: data, keep, last
    localparam int SW    = 28;                 // bits per slice: two 14-bit LUTRAMs per half word
    localparam int SL    = (BW + SW - 1) / SW; // slices

    // Each side resets when either does: assertion is immediate, release is synchronous. The read
    // side leaves reset 6 of its clocks after the write side, once the write side's frame count of
    // 0 has crossed, so it never sees a count from before the reset.
    wire  m_rst_s, s_rst_m;
    wire  s_any = s_rst || m_rst_s;
    logic srst, mrst;
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(1)) u_m2s (
        .src_arst(m_rst), .dest_clk(s_clk), .dest_arst(m_rst_s));
    xpm_cdc_async_rst #(.DEST_SYNC_FF(6), .RST_ACTIVE_HIGH(1)) u_s2m (
        .src_arst(s_any || srst), .dest_clk(m_clk), .dest_arst(s_rst_m));

    // Both resets registered on their own clock; the read side's also in every slice
    always_ff @(posedge s_clk) srst <= s_any;
    always_ff @(posedge m_clk) mrst <= m_rst || s_rst_m;

    //------------------------------------------------------------------------------------------//
    // Write side
    //------------------------------------------------------------------------------------------//
    (* max_fanout = 24 *) logic [AW:0] wp;
    logic [AW:0] fc;                  // whole frames written
    wire  [AW:0] rp_s;                // read pointer, in s_clk
    wire         wr = s_tvalid && s_tready;

    // A word is {high beat, low beat}. The low beat's last bit is set for a last word whose high
    // half is empty, which then goes out as one beat.
    wire [BW-1:0] w_hi = {s_tdata[511:256], s_tkeep[63:32], s_tlast};
    wire [BW-1:0] w_lo = {s_tdata[255:0], s_tkeep[31:0], s_tlast && s_tkeep[63:32] == '0};

    always_ff @(posedge s_clk) begin
        if (srst) begin
            wp       <= '0;
            fc       <= '0;
            s_tready <= 1'b0;
        end else begin
            if (wr) wp <= wp + 1'b1;
            if (wr && s_tlast) fc <= fc + 1'b1;
            s_tready <= (AW + 1)'(wp + (AW + 1)'(wr) - rp_s) < (AW + 1)'(DEPTH);
        end
    end

    //------------------------------------------------------------------------------------------//
    // Pointers across: each changes by at most 1 per source clock
    //------------------------------------------------------------------------------------------//
    logic [AW:0] rp, rp1;             // rp1 = rp + 1
    wire  [AW:0] fc_m;                // fc, in m_clk

    // The macro's source register takes fc's next value, so it changes on the clock fc does.
    xpm_cdc_gray #(.DEST_SYNC_FF(2), .REG_OUTPUT(0), .WIDTH(AW + 1)) u_fc (
        .src_clk(s_clk), .src_in_bin(fc + (AW + 1)'(wr && s_tlast)), .dest_clk(m_clk), .dest_out_bin(fc_m));
    xpm_cdc_gray #(.DEST_SYNC_FF(2), .REG_OUTPUT(0), .WIDTH(AW + 1)) u_rp (
        .src_clk(m_clk), .src_in_bin(rp), .dest_clk(s_clk), .dest_out_bin(rp_s));

    //------------------------------------------------------------------------------------------//
    // Read side: the state, kept once here; the slices keep copies of what the beat needs
    //------------------------------------------------------------------------------------------//
    logic [AW:0] fs, fs1, fs2;  // frames started, fs + 1, fs + 2
    logic        c0, c1, c2;    // fc_m was not fs, fs + 1, fs + 2 on the last clock
    logic        start_r;       // a frame started on the last clock
    logic        pend;          // a whole frame is waiting to start
    logic        busy;          // inside a frame
    logic        hi;            // the beat is the current word's high half (the word is wa)
    logic        lo_end;        // the current word goes out as one beat and ends its frame
    logic        sv;            // a beat waits in the spare
    wire         lo_rd, lo_rd1; // mem[rp] and mem[rp1] go out as one beat (from slice 0)
    wire         hi_last;       // wa's high beat ends its frame (from slice 0)

    wire ne0   = start_r ? c1 : c0;     // a whole frame not started, as of the last clock
    wire ne1   = start_r ? c2 : c1;     // two, when there is one
    wire bv    = busy || pend;          // there is a beat to move
    wire fire  = bv && !sv;             // it moves, to the output or the spare
    wire step  = fire && (hi || lo_end);
    wire start = fire && !busy;
    wire hi_n  = fire ? !step : hi;
    wire ld    = !m_tvalid || m_tready; // the output registers take a beat
    wire sv_n  = !ld && (sv || bv);
    wire [AW:0] rp_n  = rp + (AW + 1)'(step);
    wire [AW:0] rp1_n = rp1 + (AW + 1)'(step);

    always_ff @(posedge m_clk) begin
        if (mrst) begin
            rp       <= '0;
            rp1      <= (AW + 1)'(1);
            fs       <= '0;
            fs1      <= (AW + 1)'(1);
            fs2      <= (AW + 1)'(2);
            c0       <= 1'b0;
            c1       <= 1'b0;
            c2       <= 1'b0;
            lo_end   <= 1'b0;
            start_r  <= 1'b0;
            pend     <= 1'b0;
            busy     <= 1'b0;
            hi       <= 1'b0;
            sv       <= 1'b0;
            m_tvalid <= 1'b0;
        end else begin
            rp  <= rp_n;
            rp1 <= rp1_n;
            c0  <= fc_m != fs;
            c1  <= fc_m != fs1;
            c2  <= fc_m != fs2;
            lo_end <= step ? lo_rd1 : lo_rd;
            if (start) begin
                fs  <= fs + 1'b1;
                fs1 <= fs1 + 1'b1;
                fs2 <= fs2 + 1'b1;
            end
            start_r <= start;
            pend    <= start ? ne1 : ne0;
            if (fire) busy <= hi ? !hi_last : !lo_end;
            hi      <= hi_n;
            sv      <= sv_n;
            if (ld) m_tvalid <= sv || bv;
        end
    end

    //------------------------------------------------------------------------------------------//
    // Slices: RAM, read registers, spare and output, SW bits each
    //------------------------------------------------------------------------------------------//
    wire [BW-1:0] beat_out;
    for (genvar j = 0; j < SL; j++) begin : g_slice
        localparam int LO = j * SW;
        localparam int N  = (LO + SW <= BW) ? SW : BW - LO;

        (* ram_style = "distributed" *) logic [2*N-1:0] mem [DEPTH];   // {high, low}
        always_ff @(posedge s_clk) begin
            if (wr) mem[wp[AW-1:0]] <= {w_hi[LO +: N], w_lo[LO +: N]};
        end

        // Copies of mrst, rp, rp1, hi, the last step, sv and m_tvalid
        (* dont_touch = "true" *) logic          rst_c, hi_c, nxt_c, sv_c, ov_c;
        (* dont_touch = "true" *) logic [AW-1:0] rp_c, rp1_c;
        wire ld_c = !ov_c || m_tready;
        always_ff @(posedge m_clk) begin
            rst_c <= m_rst || s_rst_m;
            if (rst_c) begin
                rp_c  <= '0;
                rp1_c <= AW'(1);
                hi_c  <= 1'b0;
                nxt_c <= 1'b0;
                sv_c  <= 1'b0;
                ov_c  <= 1'b0;
            end else begin
                rp_c  <= rp_n[AW-1:0];
                rp1_c <= rp1_n[AW-1:0];
                hi_c  <= hi_n;
                nxt_c <= step;
                sv_c  <= !ld_c && (sv_c || bv);
                if (ld_c) ov_c <= sv_c || bv;
            end
        end

        // wa and wb hold mem[rp] and mem[rp + 1] as of the last clock. The current word is
        // mem[rp]: wb on the clock after rp moves on, wa after that.
        logic [2*N-1:0] wa;
        logic [N-1:0]   wb, spare, o;
        always_ff @(posedge m_clk) begin
            wa <= mem[rp_c];
            wb <= mem[rp1_c][N-1:0];
        end

        wire [N-1:0] beat = hi_c ? wa[N +: N] : nxt_c ? wb : wa[N-1:0];
        always_ff @(posedge m_clk) begin
            if (!sv_c) spare <= beat;
            if (ld_c)  o     <= sv_c ? spare : beat;
        end
        assign beat_out[LO +: N] = o;

        if (j == 0) begin : g_first
            assign lo_rd   = mem[rp_c][0];
            assign lo_rd1  = mem[rp1_c][0];
            assign hi_last = wa[N];
        end
    end

    assign {m_tdata, m_tkeep, m_tlast} = beat_out;
endmodule

`default_nettype wire
