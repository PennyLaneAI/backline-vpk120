# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xanadu Quantum Technologies Inc.
#
# mrmac_low_latency.tcl - switch the MRMAC block design to Low Latency mode with the Narrow
# transceiver interface.
#
# Low Latency mode: MRMAC hands frames to us 32 bytes per clock on its own 644.53 MHz clock,
# instead of 48 bytes per clock on a separate 390.625 MHz clock. That skips a CDC inside MRMAC.
# MRMAC's data bus is made of 64-bit lanes: this mode uses lanes 0-3, the old one used 0-5.
# Narrow interface: MRMAC and the transceivers exchange 40 bits per lane on the 644.53 MHz
# clocks, instead of 80 bits on half-rate clocks.
# hw/rtl/top/mrmac_100g.sv is the logic around it.

proc mrmac_low_latency_bd {} {
    open_bd_design [get_files mrmac_0_core_support.bd]

    # Lanes 4-5 do not exist in Low Latency mode.
    foreach p {rx_axis_tdata4 rx_axis_tdata5 rx_axis_tkeep_user4 rx_axis_tkeep_user5
               tx_axis_tdata4 tx_axis_tdata5 tx_axis_tkeep_user4 tx_axis_tkeep_user5} {
        set port [get_bd_ports $p]
        delete_bd_objs [get_bd_nets -of_objects $port] $port
    }

    # The Narrow preset also sets GTYP, no FEC and no flow control, so the board's settings
    # follow it in the same call. In separate calls the transceiver links come undone.
    set_property -dict [list \
        CONFIG.MRMAC_PRESET_C0 {1x100GE CAUI-4 Narrow} \
        CONFIG.GT_TYPE_C0 {GTM} \
        CONFIG.GT_REF_CLK_FREQ_C0 {156.25} \
        CONFIG.MRMAC_MODE_C0 {MAC+PCS+FEC} \
        CONFIG.FEC_SLICE0_CFG_C0 {100G (IEEE 802.3) - RS(528 514)} \
        CONFIG.MAC_PORT0_RX_FLOW_C0 {1} \
        CONFIG.MAC_PORT0_TX_FLOW_C0 {1} \
        CONFIG.MRMAC_DATA_PATH_INTERFACE_PORT0_C0 {Low Latency 256b Non-Segmented} \
    ] [get_bd_cells mrmac_0]

    # Narrow mode has no half-rate clocks.
    foreach p {ch0_tx_usr_clk2 ch0_rx_usr_clk2 ch1_rx_usr_clk2 ch2_rx_usr_clk2 ch3_rx_usr_clk2} {
        set port [get_bd_ports $p]
        delete_bd_objs [get_bd_nets -of_objects $port] $port
    }
    foreach c {bufg_gt_2 bufg_gt_3 bufg_gt_3_1 bufg_gt_3_2 bufg_gt_3_3 xlconstant_0} {
        delete_bd_objs [get_bd_cells $c]
    }

    validate_bd_design
    save_bd_design
    close_bd_design mrmac_0_core_support
}
