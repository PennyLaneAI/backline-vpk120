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
set gt_clks  [get_clocks -of_objects [get_pins [list $quad/CH0_TXOUTCLK $quad/CH*_RXOUTCLK]]]

# pl0 resets and settings into the transceivers, whose user clocks are the 644.53 MHz clocks.
set_max_delay 2.800 -from $pl_clk -to $gt_clks

# MRMAC allows at most 1 ns of skew between its receive lane clocks. Lane 0's clock also drives
# our receive logic; keep those loads in the two clock regions the other lane clocks reach.
set rx0    [get_nets -of [get_pins -of [get_cells -hier -filter "NAME =~ $mrmac/bufg_gt_1/* && REF_NAME == BUFG_GT"] -filter {REF_PIN_NAME == O}]]
set fabric {REF_NAME !~ MRMAC* && REF_NAME !~ GTM* && REF_NAME !~ BUFG*}
create_pblock pb_mrmac_rx
add_cells_to_pblock pb_mrmac_rx [get_cells -of [get_pins -leaf -of $rx0 -filter {DIRECTION == IN}] -filter $fabric]
resize_pblock pb_mrmac_rx -add {CLOCKREGION_X9Y1:CLOCKREGION_X9Y2}
