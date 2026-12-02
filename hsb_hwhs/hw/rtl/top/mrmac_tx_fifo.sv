// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// mrmac_tx_fifo.sv - FIFO in front of MRMAC's transmit side that sends a frame only after all of
// it has arrived. MRMAC cannot pause in the middle of a frame, so a frame must not start going out
// while its last beat is still on the way. A frame can be at most DEPTH - 3 beats.
//
// The unusual parts are there to meet 644 MHz timing: every choice is made from values saved on
// the previous clock. So the input is stored one clock late, a new frame starts at least one clock
// after the previous one ends, and the input stops once the RAM holds DEPTH - 3 beats, which
// leaves room for the two beats already on the way.

`timescale 1ps/1ps
`default_nettype none

module mrmac_tx_fifo #(
    parameter int DW    = 256,
    parameter int DEPTH = 256
) (
    input  wire             clk,
    input  wire             rst,

    input  wire [DW-1:0]    s_tdata,
    input  wire [DW/8-1:0]  s_tkeep,
    input  wire             s_tlast,
    input  wire             s_tvalid,
    output wire             s_tready,

    output logic [DW-1:0]   m_tdata,
    output logic [DW/8-1:0] m_tkeep,
    output logic            m_tlast,
    output logic            m_tvalid,
    input  wire             m_tready
);
    localparam int AW = $clog2(DEPTH);
    localparam int W  = DW + DW / 8 + 1;

    (* ram_style = "distributed" *) logic [W-1:0] mem [DEPTH];
    logic [AW-1:0] wp, rp;
    logic [AW:0]   count;     // beats in the RAM
    logic [AW:0]   frames;    // whole frames in the RAM that have not started going out
    logic [W-1:0]  in_d;      // input beat from last clock, written to the RAM on this clock
    logic          in_v;
    logic          afull;     // almost full: stop taking input
    logic          ready;     // a whole frame is waiting (last clock's count)
    logic          started;   // a frame started on the last clock

    wire in_fire = s_tvalid && !afull;
    wire out_can = !m_tvalid || m_tready;
    wire start   = out_can && m_tlast && ready && !started;   // begin the next frame (m_tlast: the last one is done)
    wire load    = start || (out_can && !m_tlast);            // move the next beat to the output

    assign s_tready = !afull;

    always_ff @(posedge clk) begin
        in_d <= {s_tdata, s_tkeep, s_tlast};
        if (in_v) mem[wp] <= in_d;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            wp       <= '0;
            rp       <= '0;
            count    <= '0;
            frames   <= '0;
            in_v     <= 1'b0;
            afull    <= 1'b1;
            ready    <= 1'b0;
            started  <= 1'b0;
            m_tvalid <= 1'b0;
            m_tlast  <= 1'b1;
        end else begin
            in_v    <= in_fire;
            if (in_v) wp <= wp + 1'b1;
            if (load) rp <= rp + 1'b1;
            count   <= count + (AW + 1)'(in_v) - (AW + 1)'(load);
            frames  <= frames + (AW + 1)'(in_v && in_d[0]) - (AW + 1)'(start);
            afull   <= count >= (AW + 1)'(DEPTH - 3);
            ready   <= frames != '0;
            started <= start;
            if (load) m_tvalid <= 1'b1;
            else if (m_tready) m_tvalid <= 1'b0;
            if (load) m_tlast <= mem[rp][0];
        end
        if (load) {m_tdata, m_tkeep} <= mem[rp][W-1:1];
    end
endmodule

`default_nettype wire
