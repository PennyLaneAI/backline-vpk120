# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xanadu Quantum Technologies Inc.
#
# mrmac_low_latency.tcl - switch the MRMAC block design to Low Latency mode.
#
# In this mode MRMAC hands frames to us 32 bytes per clock on its own 644.53 MHz clock, instead of
# 48 bytes per clock on a separate 390.625 MHz clock. That skips a CDC inside MRMAC.
# MRMAC's data bus is made of 64-bit lanes: this mode uses lanes 0-3, the old one used 0-5.
# hw/rtl/top/mrmac_100g.sv is the logic around it.

# Lanes 4-5 do not exist in this mode, so their ports are deleted first.
proc mrmac_low_latency_bd {} {
    open_bd_design [get_files mrmac_0_core_support.bd]
    foreach p {rx_axis_tdata4 rx_axis_tdata5 rx_axis_tkeep_user4 rx_axis_tkeep_user5
               tx_axis_tdata4 tx_axis_tdata5 tx_axis_tkeep_user4 tx_axis_tkeep_user5} {
        set port [get_bd_ports $p]
        delete_bd_objs [get_bd_nets -of_objects $port] $port
    }
    set_property CONFIG.MRMAC_DATA_PATH_INTERFACE_PORT0_C0 {Low Latency 256b Non-Segmented} [get_bd_cells mrmac_0]
    validate_bd_design
    save_bd_design
    close_bd_design mrmac_0_core_support
}
