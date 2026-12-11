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

# mrmac_tx_cdc's RAM, written on hif_clk: a word is used two transmit clocks or more after the
# frame count that covers it reaches the transmit clock.
set_max_delay -datapath_only 3.100 -from [get_cells -hier -filter {NAME =~ *u_mrmac_tx_cdc/*mem_reg* && REF_NAME =~ RAM*}] \
    -to [get_cells -hier -filter {NAME =~ *u_mrmac_tx_cdc/* && IS_SEQUENTIAL}]

# mrmac_rx_cdc's RAM, written on the receive clock: a word is read two hif clocks or more after the
# word count that covers it reaches hif.
set_max_delay -datapath_only 3.100 -from [get_cells -hier -filter {NAME =~ *u_mrmac_rx_cdc/*_ram_reg* && REF_NAME =~ RAM*}] \
    -to [get_cells -hier -filter {NAME =~ *u_mrmac_rx_cdc/* && IS_SEQUENTIAL}]

# Our logic on lane 0's transmit clock has almost nothing between registers, so its timing is
# mostly wire length. mrmac_tx_cdc and the other transmit loads go in MRMAC's clock region, as a
# hard pblock (Vivado makes clock-region pblocks soft).
set quad   [get_cells -hier -filter {REF_NAME == GTME5_QUAD}]
set tx_buf [get_cells -of [get_pins -leaf -of [get_nets -of [get_pins -of $quad -filter {REF_PIN_NAME == CH0_TXOUTCLK}]] -filter {DIRECTION == IN}] -filter {REF_NAME == MBUFG_GT}]
set tx0    [get_nets -of [get_pins -of $tx_buf -filter {REF_PIN_NAME == O1}]]
set fabric {REF_NAME !~ MRMAC* && REF_NAME !~ GTM* && REF_NAME !~ *BUFG*}
create_pblock pb_mrmac_tx
add_cells_to_pblock pb_mrmac_tx [get_cells u_mrmac_tx_cdc]
add_cells_to_pblock pb_mrmac_tx [get_cells -of [get_pins -leaf -of $tx0 -filter {DIRECTION == IN}] -filter $fabric]
resize_pblock pb_mrmac_tx -add {CLOCKREGION_X9Y1:CLOCKREGION_X9Y1}
set_property IS_SOFT FALSE [get_pblocks pb_mrmac_tx]

# MRMAC allows at most 1 ns of skew between its receive lane clocks. Lane 0's clock also drives
# our receive logic; keep those loads in the two clock regions the other lane clocks reach.
set rx_buf [get_cells -of [get_pins -leaf -of [get_nets -of [get_pins -of $quad -filter {REF_PIN_NAME == CH0_RXOUTCLK}]] -filter {DIRECTION == IN}] -filter {REF_NAME == MBUFG_GT}]
set rx0    [get_nets -of [get_pins -of $rx_buf -filter {REF_PIN_NAME == O1}]]
create_pblock pb_mrmac_rx
add_cells_to_pblock pb_mrmac_rx [get_cells -of [get_pins -leaf -of $rx0 -filter {DIRECTION == IN}] -filter $fabric]
resize_pblock pb_mrmac_rx -add {CLOCKREGION_X9Y1:CLOCKREGION_X9Y2}
