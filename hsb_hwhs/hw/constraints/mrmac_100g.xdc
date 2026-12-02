# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xanadu Quantum Technologies Inc.
#
# mrmac_100g.xdc - pins and clock crossings of the MRMAC wrapper (u_mrmac).

# QSFP-DD 2: reference clock, lane 0 (the other lanes follow the quad), low-power mode pin.
set_property PACKAGE_PIN AF45 [get_ports gt_ref_clk_p]
set_property PACKAGE_PIN BG52 [get_ports {gt_rxp_in[0]}]
set_property PACKAGE_PIN T36 [get_ports qsfpdd2_lpmodes_ls]
set_property IOSTANDARD LVCMOS15 [get_ports qsfpdd2_lpmodes_ls]

create_clock -period 6.400 -name gt_ref_clk_p [get_ports gt_ref_clk_p]

set mrmac    u_mrmac/u_mrmac/mrmac_0_core_support_i
set quad     $mrmac/gt_quad_base/inst/quad_inst
set pl_clk   [get_clocks clk_pl_0]
set gt_clks  [get_clocks -of_objects [get_pins [list $quad/CH0_TXOUTCLK $quad/CH*_RXOUTCLK \
    $mrmac/bufg_gt_2/inst/bufg_gt_usrclk_inst/O   $mrmac/bufg_gt_3/inst/bufg_gt_usrclk_inst/O \
    $mrmac/bufg_gt_3_1/inst/bufg_gt_usrclk_inst/O $mrmac/bufg_gt_3_2/inst/bufg_gt_usrclk_inst/O \
    $mrmac/bufg_gt_3_3/inst/bufg_gt_usrclk_inst/O ]]]

# pl0 resets and settings into MRMAC inputs on the transceiver clocks.
set_max_delay 2.800 -from $pl_clk -to $gt_clks
