// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Xanadu Quantum Technologies Inc.
//
// mrmac_100g.sv - MRMAC port 0 as one 100G Ethernet MAC in Low Latency mode, around the MRMAC
// block design (mrmac_0_core_support: MRMAC, the GTM quad and its clock buffers).
//
// Frames go in and out 256 bits (32 bytes) per clock on the transceiver clocks, 644.53 MHz:
// transmit on tx_axis_clk, receive on rx_axis_clk. mrmac-up programs MRMAC over s_axi and drives
// the transceiver resets and settings through the gt_* inputs.

`timescale 1ps/1ps
`default_nettype none

module mrmac_100g (
    // MRMAC registers
    input  wire         s_axi_aclk,
    input  wire         s_axi_aresetn,
    input  wire [31:0]  s_axi_awaddr,
    input  wire         s_axi_awvalid,
    output wire         s_axi_awready,
    input  wire [31:0]  s_axi_wdata,
    input  wire         s_axi_wvalid,
    output wire         s_axi_wready,
    output wire [1:0]   s_axi_bresp,
    output wire         s_axi_bvalid,
    input  wire         s_axi_bready,
    input  wire [31:0]  s_axi_araddr,
    input  wire         s_axi_arvalid,
    output wire         s_axi_arready,
    output wire [31:0]  s_axi_rdata,
    output wire [1:0]   s_axi_rresp,
    output wire         s_axi_rvalid,
    input  wire         s_axi_rready,

    // Frames to send
    output wire         tx_axis_clk,
    output wire         tx_axis_rst,
    output wire         tx_axis_rstn,
    input  wire [255:0] tx_axis_tdata,
    input  wire [31:0]  tx_axis_tkeep,
    input  wire         tx_axis_tlast,
    input  wire         tx_axis_tvalid,
    output wire         tx_axis_tready,

    // Frames received; tuser on the last beat: the frame has an error
    output wire         rx_axis_clk,
    output wire         rx_axis_rst,
    output wire         rx_axis_rstn,
    output wire [255:0] rx_axis_tdata,
    output wire [31:0]  rx_axis_tkeep,
    output wire         rx_axis_tuser,
    output wire         rx_axis_tlast,
    output wire         rx_axis_tvalid,

    // Transceiver settings and resets, all four lanes
    input  wire [7:0]   gt_line_rate,
    input  wire [2:0]   gt_loopback,
    input  wire [5:0]   gt_txprecursor,
    input  wire [5:0]   gt_txpostcursor,
    input  wire [6:0]   gt_txmaincursor,
    input  wire         gt_rxcdrhold,
    input  wire [3:0]   gt_reset_all_in,
    input  wire [3:0]   gt_reset_tx_datapath_in,
    input  wire [3:0]   gt_reset_rx_datapath_in,
    output wire [3:0]   stat_mst_reset_done,      // receive lanes out of reset

    // QSFP lanes and the 156.25 MHz reference clock
    input  wire [3:0]   gt_rxn_in,
    input  wire [3:0]   gt_rxp_in,
    output wire [3:0]   gt_txn_out,
    output wire [3:0]   gt_txp_out,
    input  wire         gt_ref_clk_p,
    input  wire         gt_ref_clk_n,

    input  wire         pl_clk,
    input  wire         pl_resetn
);
    //--------------------------------------------------------------------------------------//
    // Clocks
    //--------------------------------------------------------------------------------------//
    // Transmit: all four lanes run on lane 0's clocks. Receive: each lane on its own recovered
    // clocks. *_usr_clk is the 644.53 MHz core clock, *_usr_clk2 the transceivers' user clock.
    wire tx_clk, tx_clk2;
    wire [3:0] rx_clk, rx_clk2;
    wire [3:0] tx_reset_done, rx_reset_done;

    // MRMAC's AXI clock pins take 322-420 MHz in Low Latency mode: 390.625 MHz from pl0
    wire axi_clk_fb, axi_clk_mmcm, axi_clk;
    MMCME5 #(
        .CLKIN1_PERIOD  ( 5.000 ),
        .DIVCLK_DIVIDE  ( 8     ),
        .CLKFBOUT_MULT  ( 125   ),   // VCO 3125 MHz
        .CLKOUT0_DIVIDE ( 8     )
    ) u_axi_mmcm (
        .CLKIN1        ( pl_clk       ),
        .CLKIN2        ( 1'b0         ),
        .CLKINSEL      ( 1'b1         ),
        .CLKFBIN       ( axi_clk_fb   ),
        .CLKFBOUT      ( axi_clk_fb   ),
        .CLKOUT0       ( axi_clk_mmcm ),
        .RST           ( 1'b0         ),
        .PWRDWN        ( 1'b0         ),
        .DCLK          ( 1'b0         ),
        .DADDR         ( 7'd0         ),
        .DEN           ( 1'b0         ),
        .DI            ( 16'd0        ),
        .DWE           ( 1'b0         ),
        .PSCLK         ( 1'b0         ),
        .PSEN          ( 1'b0         ),
        .PSINCDEC      ( 1'b0         ),
        .CLKIN1_DESKEW ( 1'b0         ),
        .CLKIN2_DESKEW ( 1'b0         ),
        .CLKFB1_DESKEW ( 1'b0         ),
        .CLKFB2_DESKEW ( 1'b0         )
    );
    BUFG u_axi_bufg (.I ( axi_clk_mmcm ), .O ( axi_clk ));

    assign tx_axis_clk = tx_clk;
    assign rx_axis_clk = rx_clk[0];

    //--------------------------------------------------------------------------------------//
    // Resets
    //--------------------------------------------------------------------------------------//
    // MRMAC's core and serdes resets follow the transceivers' reset-done. The frame interfaces
    // get pl_resetn and reset-done synchronized to their clocks, so a link restart also clears
    // our logic on those clocks.
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(1)) u_tx_rst (
        .src_arst  ( !pl_resetn || !tx_reset_done[0] ),
        .dest_clk  ( tx_axis_clk ),
        .dest_arst ( tx_axis_rst )
    );
    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(1)) u_rx_rst (
        .src_arst  ( !pl_resetn || !rx_reset_done[0] ),
        .dest_clk  ( rx_axis_clk ),
        .dest_arst ( rx_axis_rst )
    );
    assign tx_axis_rstn = !tx_axis_rst;
    assign rx_axis_rstn = !rx_axis_rst;
    assign stat_mst_reset_done = rx_reset_done;

    //--------------------------------------------------------------------------------------//
    // Transmit: one register stage between the FIFO and MRMAC, so MRMAC's tready only drives
    // this stage. Two entries, so it passes a beat every clock.
    //--------------------------------------------------------------------------------------//
    localparam int TW = 256 + 32 + 1;
    logic [TW-1:0] tx_out, tx_spare;
    logic          tx_out_v, tx_spare_v;
    wire           mac_tready;

    assign tx_axis_tready = !tx_spare_v;

    always_ff @(posedge tx_axis_clk) begin
        if (tx_axis_rst) begin
            tx_out_v   <= 1'b0;
            tx_spare_v <= 1'b0;
        end else if (!tx_out_v || mac_tready) begin
            tx_out_v   <= tx_spare_v || tx_axis_tvalid;
            tx_spare_v <= 1'b0;
        end else if (tx_axis_tvalid && !tx_spare_v) begin
            tx_spare_v <= 1'b1;
        end
        if (!tx_out_v || mac_tready) tx_out <= tx_spare_v ? tx_spare : {tx_axis_tdata, tx_axis_tkeep, tx_axis_tlast};
        if (!tx_spare_v) tx_spare <= {tx_axis_tdata, tx_axis_tkeep, tx_axis_tlast};
    end

    wire [255:0] tx_d = tx_out[TW-1:33];
    wire [31:0]  tx_k = tx_out[32:1];

    //--------------------------------------------------------------------------------------//
    // MRMAC block design. The 256-bit bus is four 64-bit lanes, each with its own byte enables;
    // valid and last are port 0's.
    //--------------------------------------------------------------------------------------//
    wire [63:0] rx_d [4];
    wire [10:0] rx_ku [4];
    wire        gtpowergood;

    assign rx_axis_tdata = {rx_d[3], rx_d[2], rx_d[1], rx_d[0]};
    assign rx_axis_tkeep = {rx_ku[3][7:0], rx_ku[2][7:0], rx_ku[1][7:0], rx_ku[0][7:0]};
    assign rx_axis_tuser = rx_ku[0][8] || rx_ku[1][8] || rx_ku[2][8] || rx_ku[3][8];

    mrmac_0_core_support_wrapper u_mrmac (
        // MRMAC registers
        .s_axi_aclk          ( s_axi_aclk     ),
        .s_axi_aresetn       ( s_axi_aresetn  ),
        .s_axi_awaddr        ( s_axi_awaddr   ),
        .s_axi_awvalid       ( s_axi_awvalid  ),
        .s_axi_awready       ( s_axi_awready  ),
        .s_axi_wdata         ( s_axi_wdata    ),
        .s_axi_wvalid        ( s_axi_wvalid   ),
        .s_axi_wready        ( s_axi_wready   ),
        .s_axi_bresp         ( s_axi_bresp    ),
        .s_axi_bvalid        ( s_axi_bvalid   ),
        .s_axi_bready        ( s_axi_bready   ),
        .s_axi_araddr        ( s_axi_araddr   ),
        .s_axi_arvalid       ( s_axi_arvalid  ),
        .s_axi_arready       ( s_axi_arready  ),
        .s_axi_rdata         ( s_axi_rdata    ),
        .s_axi_rresp         ( s_axi_rresp    ),
        .s_axi_rvalid        ( s_axi_rvalid   ),
        .s_axi_rready        ( s_axi_rready   ),

        // Transceivers: settings, resets, lanes, reference clock. The quad's own register
        // port (APB) is not used.
        .CLK_IN_D_clk_p      ( gt_ref_clk_p   ),
        .CLK_IN_D_clk_n      ( gt_ref_clk_n   ),
        .gt_rxp_in_0         ( gt_rxp_in      ),
        .gt_rxn_in_0         ( gt_rxn_in      ),
        .gt_txp_out_0        ( gt_txp_out     ),
        .gt_txn_out_0        ( gt_txn_out     ),
        .gt_reset_all_in     ( gt_reset_all_in ),
        .gt_reset_tx_datapath_in ( gt_reset_tx_datapath_in ),
        .gt_reset_rx_datapath_in ( gt_reset_rx_datapath_in ),
        .gt_tx_reset_done_out ( tx_reset_done ),
        .gt_rx_reset_done_out ( rx_reset_done ),
        .gt_txprecursor      ( gt_txprecursor  ),
        .gt_txpostcursor     ( gt_txpostcursor ),
        .gt_txmaincursor     ( gt_txmaincursor ),
        .gt_rxcdrhold        ( gt_rxcdrhold    ),
        .ch0_loopback        ( gt_loopback ),
        .ch1_loopback        ( gt_loopback ),
        .ch2_loopback        ( gt_loopback ),
        .ch3_loopback        ( gt_loopback ),
        .ch0_txrate          ( gt_line_rate ),
        .ch1_txrate          ( gt_line_rate ),
        .ch2_txrate          ( gt_line_rate ),
        .ch3_txrate          ( gt_line_rate ),
        .ch0_rxrate          ( gt_line_rate ),
        .ch1_rxrate          ( gt_line_rate ),
        .ch2_rxrate          ( gt_line_rate ),
        .ch3_rxrate          ( gt_line_rate ),
        .gtpowergood         ( gtpowergood ),
        .gtpowergood_in      ( gtpowergood ),
        .apb3clk_quad        ( s_axi_aclk ),
        .APB3_INTF_paddr     ( 16'd0 ),
        .APB3_INTF_penable   ( 1'b0  ),
        .APB3_INTF_psel      ( 1'b0  ),
        .APB3_INTF_pwdata    ( 32'd0 ),
        .APB3_INTF_pwrite    ( 1'b0  ),
        .APB3_INTF_prdata    (       ),
        .APB3_INTF_pready    (       ),
        .APB3_INTF_pslverr   (       ),
        .gpo_0               (       ),

        // Transceiver clocks out, and back in as each lane's user clocks
        .ch0_tx_usr_clk      ( tx_clk      ),
        .ch0_tx_usr_clk2     ( tx_clk2     ),
        .ch0_rx_usr_clk      ( rx_clk[0]   ),
        .ch1_rx_usr_clk      ( rx_clk[1]   ),
        .ch2_rx_usr_clk      ( rx_clk[2]   ),
        .ch3_rx_usr_clk      ( rx_clk[3]   ),
        .ch0_rx_usr_clk2     ( rx_clk2[0]  ),
        .ch1_rx_usr_clk2     ( rx_clk2[1]  ),
        .ch2_rx_usr_clk2     ( rx_clk2[2]  ),
        .ch3_rx_usr_clk2     ( rx_clk2[3]  ),
        .ch0_txusrclk        ( tx_clk2     ),
        .ch1_txusrclk        ( tx_clk2     ),
        .ch2_txusrclk        ( tx_clk2     ),
        .ch3_txusrclk        ( tx_clk2     ),
        .ch0_rxusrclk        ( rx_clk2[0]  ),
        .ch1_rxusrclk        ( rx_clk2[1]  ),
        .ch2_rxusrclk        ( rx_clk2[2]  ),
        .ch3_rxusrclk        ( rx_clk2[3]  ),

        // MRMAC clocks and resets
        .tx_core_clk         ( {4{tx_clk}}  ),
        .rx_core_clk         ( rx_clk       ),
        .rx_serdes_clk       ( rx_clk       ),
        .tx_alt_serdes_clk   ( {4{tx_clk2}} ),
        .rx_alt_serdes_clk   ( rx_clk2      ),
        .tx_flexif_clk       ( {4{tx_clk2}} ),
        .rx_flexif_clk       ( rx_clk2      ),
        .tx_ts_clk           ( {4{tx_clk2}} ),
        .rx_ts_clk           ( rx_clk2      ),
        .tx_axi_clk          ( {4{axi_clk}} ),
        .rx_axi_clk          ( {4{axi_clk}} ),
        .tx_core_reset       ( ~tx_reset_done ),
        .tx_serdes_reset     ( ~tx_reset_done ),
        .rx_core_reset       ( ~rx_reset_done ),
        .rx_serdes_reset     ( ~rx_reset_done ),
        .rx_flexif_reset     ( {4{!pl_resetn}} ),
        .pm_tick             ( 4'd0 ),

        // Port 0 frames. In Low Latency mode the other ports have no frame interface.
        .tx_axis_tdata0      ( tx_d[63:0]    ),
        .tx_axis_tdata1      ( tx_d[127:64]  ),
        .tx_axis_tdata2      ( tx_d[191:128] ),
        .tx_axis_tdata3      ( tx_d[255:192] ),
        .tx_axis_tkeep_user0 ( {3'b0, tx_k[7:0]}   ),
        .tx_axis_tkeep_user1 ( {3'b0, tx_k[15:8]}  ),
        .tx_axis_tkeep_user2 ( {3'b0, tx_k[23:16]} ),
        .tx_axis_tkeep_user3 ( {3'b0, tx_k[31:24]} ),
        .tx_axis_tvalid_0    ( tx_out_v  ),
        .tx_axis_tlast_0     ( tx_out[0] ),
        .tx_axis_tready_0    ( mac_tready ),
        .tx_axis_tvalid_1    ( 1'b0 ),
        .tx_axis_tvalid_2    ( 1'b0 ),
        .tx_axis_tvalid_3    ( 1'b0 ),
        .tx_axis_tlast_1     ( 1'b0 ),
        .tx_axis_tlast_2     ( 1'b0 ),
        .tx_axis_tlast_3     ( 1'b0 ),
        .tx_axis_tready_1    (      ),
        .tx_axis_tready_2    (      ),
        .tx_axis_tready_3    (      ),
        .rx_axis_tdata0      ( rx_d[0]  ),
        .rx_axis_tdata1      ( rx_d[1]  ),
        .rx_axis_tdata2      ( rx_d[2]  ),
        .rx_axis_tdata3      ( rx_d[3]  ),
        .rx_axis_tkeep_user0 ( rx_ku[0] ),
        .rx_axis_tkeep_user1 ( rx_ku[1] ),
        .rx_axis_tkeep_user2 ( rx_ku[2] ),
        .rx_axis_tkeep_user3 ( rx_ku[3] ),
        .rx_axis_tvalid_0    ( rx_axis_tvalid ),
        .rx_axis_tlast_0     ( rx_axis_tlast  ),
        .rx_axis_tvalid_1    (      ),
        .rx_axis_tvalid_2    (      ),
        .rx_axis_tvalid_3    (      ),
        .rx_axis_tlast_1     (      ),
        .rx_axis_tlast_2     (      ),
        .rx_axis_tlast_3     (      ),

        // Standard Ethernet preamble and start-of-frame byte, used if mrmac-up enables MRMAC's
        // custom-preamble option
        .tx_preamblein_tx_preamblein_0     ( 56'h55_55_55_55_55_55_D5 ),
        .tx_preamblein_tx_preamblein_1     ( 56'h55_55_55_55_55_55_D5 ),
        .tx_preamblein_tx_preamblein_2     ( 56'h55_55_55_55_55_55_D5 ),
        .tx_preamblein_tx_preamblein_3     ( 56'h55_55_55_55_55_55_D5 ),

        // No flow control and no forced idle or fault codes; pause handling as before
        .ctl_tx_port0_ctl_tx_pause_req     ( 9'd0     ),
        .ctl_tx_port0_ctl_tx_resend_pause  ( 1'b0     ),
        .ctl_tx_port0_ctl_tx_pause_enable  ( 9'h1ff   ),
        .ctl_rx_port0_ctl_rx_pause_enable  ( 9'h1ff   ),
        .ctl_rx_port0_ctl_rx_pause_ack     ( 9'd0     ),
        .ctl_tx_port0_ctl_tx_send_idle_in  ( 1'b0     ),
        .ctl_tx_port0_ctl_tx_send_lfi_in   ( 1'b0     ),
        .ctl_tx_port0_ctl_tx_send_rfi_in   ( 1'b0     ),
        .ctl_tx_port0_ctl_tx_lane0_vlm_bip7_override       ( 1'b0 ),
        .ctl_tx_port0_ctl_tx_lane0_vlm_bip7_override_value ( 8'd0 ),

        // Ports 1-3 are not used in 100G mode
        .ctl_tx_port1_ctl_tx_pause_req     ( 9'd0 ),
        .ctl_tx_port2_ctl_tx_pause_req     ( 9'd0 ),
        .ctl_tx_port3_ctl_tx_pause_req     ( 9'd0 ),
        .ctl_tx_port1_ctl_tx_pause_enable  ( 9'd0 ),
        .ctl_tx_port2_ctl_tx_pause_enable  ( 9'd0 ),
        .ctl_tx_port3_ctl_tx_pause_enable  ( 9'd0 ),
        .ctl_tx_port1_ctl_tx_resend_pause  ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_resend_pause  ( 1'b0 ),
        .ctl_tx_port3_ctl_tx_resend_pause  ( 1'b0 ),
        .ctl_tx_port1_ctl_tx_send_idle_in  ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_send_idle_in  ( 1'b0 ),
        .ctl_tx_port3_ctl_tx_send_idle_in  ( 1'b0 ),
        .ctl_tx_port1_ctl_tx_send_lfi_in   ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_send_lfi_in   ( 1'b0 ),
        .ctl_tx_port3_ctl_tx_send_lfi_in   ( 1'b0 ),
        .ctl_tx_port1_ctl_tx_send_rfi_in   ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_send_rfi_in   ( 1'b0 ),
        .ctl_tx_port3_ctl_tx_send_rfi_in   ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_lane0_vlm_bip7_override       ( 1'b0 ),
        .ctl_tx_port2_ctl_tx_lane0_vlm_bip7_override_value ( 8'd0 ),
        .ctl_rx_port1_ctl_rx_pause_enable  ( 9'd0 ),
        .ctl_rx_port2_ctl_rx_pause_enable  ( 9'd0 ),
        .ctl_rx_port3_ctl_rx_pause_enable  ( 9'd0 ),
        .ctl_rx_port1_ctl_rx_pause_ack     ( 9'd0 ),
        .ctl_rx_port2_ctl_rx_pause_ack     ( 9'd0 ),
        .ctl_rx_port3_ctl_rx_pause_ack     ( 9'd0 )
    );
endmodule

`default_nettype wire
