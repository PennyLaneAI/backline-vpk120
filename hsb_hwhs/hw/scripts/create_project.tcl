# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xanadu Quantum Technologies Inc.
#
# create_project.tcl - create the backline-hsb Vivado project (Vivado 2024.2).
#
#   vivado -mode batch -source hw/scripts/create_project.tcl -tclargs \
#       -amd build/amd/hw -out build/vivado [-hif_mhz 320] [-hsb build/hsb/nv_hsb_ip]
#
#   -amd      AMD's hw files, from scripts/unpack-amd.sh (build/amd/hw)
#   -out      where the project goes (build/vivado/backline_hsb/backline_hsb.xpr)
#   -hif_mhz  HSB host/sensor clock and hwhs clock
#   -hsb      the HSB IP to build (make hsb-src: third_party's copy with patches/ applied)

set repo    [file normalize [file join [file dirname [info script]] .. ..]]
set amd_hw  [file join $repo build amd hw]
set out_dir [file join $repo build vivado]
set hif_mhz 320.0
set hsb_dir [file join $repo third_party hsb nv_hsb_ip]

for {set i 0} {$i < $::argc} {incr i} {
    set opt [lindex $::argv $i]
    switch -exact -- $opt {
        "-amd"     { incr i; set amd_hw  [file normalize [lindex $::argv $i]] }
        "-out"     { incr i; set out_dir [file normalize [lindex $::argv $i]] }
        "-hif_mhz" { incr i; set hif_mhz [lindex $::argv $i] }
        "-hsb"     { incr i; set hsb_dir [file normalize [lindex $::argv $i]] }
        default    { error "create_project.tcl: unknown option $opt" }
    }
}

set proj_name  backline_hsb
set part       xcvp1202-vsva2785-2MP-e-S
set board_part xilinx.com:vpk120:part0:1.2
set hif_hz     [expr {round($hif_mhz * 1000000.0)}]
set build_id   [scan [clock format [clock seconds] -format %y%m%d%H] %x]

if {![file exists [file join $amd_hw vpk120m_ernic_ref_design.tcl]]} {
    error "missing AMD reference design file $amd_hw/vpk120m_ernic_ref_design.tcl (run scripts/unpack-amd.sh)"
}

puts "INFO: repo=$repo amd=$amd_hw out=$out_dir hif=${hif_mhz} MHz build_id=[format 0x%08x $build_id]"

# Generate the vendor example in the build tree. Import only its MAC/GT
# support BD below, not its example top, traffic generator, CIPS or XDCs.
# Vivado can import a BD from a sibling project, not from a nested project.
# MRMAC is on Low Latency mode: it hands frames to us 32 bytes per clock on
# its own 644.53 MHz clock, instead of 48 bytes per clock on a separate
# 390.625 MHz clock. That skips a CDC inside MRMAC. MRMAC's data bus
# is made of 64-bit lanes: this mode uses lanes 0-3, the old one used 0-5.
# Narrow interface: MRMAC and the transceivers exchange 40 bits per lane
# on the 644.53 MHz clock, instead of 80 bits on half-rate clocks.
set example_dir [file join $out_dir mrmac_example]
create_project mrmac_seed [file join $example_dir seed] -part $part -force
set_property board_part $board_part [current_project]
create_ip -vlnv xilinx.com:ip:mrmac:3.0 -module_name mrmac_0
set mac [get_ips mrmac_0]
# Newer catalogs default to gtwiz_versal; this design uses gt_quad_base.
if {[llength [list_property $mac CONFIG.MRMAC_IS_GT_WIZ_OLD]] &&
    [get_property CONFIG.MRMAC_IS_GT_WIZ_OLD $mac] ne "1"} {
    set_property CONFIG.MRMAC_IS_GT_WIZ_OLD 1 $mac
}
set_property -dict [list \
    CONFIG.MRMAC_PRESET_C0 {1x100GE CAUI-4 Narrow} \
    CONFIG.GT_TYPE_C0 {GTM} \
    CONFIG.GT_REF_CLK_FREQ_C0 {156.25} \
    CONFIG.MRMAC_LOCATION_C0 {MRMAC_X0Y0} \
    CONFIG.MRMAC_MODE_C0 {MAC+PCS+FEC} \
    CONFIG.FEC_SLICE0_CFG_C0 {100G (IEEE 802.3) - RS(528 514)} \
    CONFIG.MAC_PORT0_RX_FLOW_C0 {1} \
    CONFIG.MAC_PORT0_TX_FLOW_C0 {1} \
    CONFIG.MRMAC_DATA_PATH_INTERFACE_PORT0_C0 {Low Latency 256b Non-Segmented} \
] $mac
open_example_project -force -dir $example_dir $mac
close_project

#################################################
# Project
#################################################
create_project $proj_name [file join $out_dir $proj_name] -part $part -force
set obj [current_project]
set_property -name "board_part"                     -value $board_part                    -objects $obj
set_property -name "default_lib"                    -value "xil_defaultlib"               -objects $obj
set_property -name "enable_vhdl_2008"               -value "1"                            -objects $obj
set_property -name "ip_cache_permissions"           -value "read write"                   -objects $obj
set_property -name "mem.enable_memory_map_generation" -value "1"                          -objects $obj
set_property -name "platform.board_id"              -value "vpk120"                       -objects $obj
set_property -name "revised_directory_structure"    -value "1"                            -objects $obj
set_property -name "simulator_language"             -value "Mixed"                        -objects $obj
set_property -name "xpm_libraries"                  -value "XPM_CDC XPM_FIFO XPM_MEMORY"  -objects $obj

set src [get_filesets sources_1]

#################################################
# Sources
#################################################
# HSB
set hsb_rtl [lsort [glob [file join $hsb_dir * *.sv]]]
set hsb_pkg [lsearch -all -inline $hsb_rtl *pkg.sv]
set hsb_mod [lsearch -all -inline -not $hsb_rtl *pkg.sv]
add_files -norecurse -fileset $src [concat $hsb_pkg $hsb_mod]

# HSB build configuration and RTL
add_files -norecurse -fileset $src [file join $repo hw rtl hsb_cfg HOLOLINK_def.svh]
set_property file_type {Verilog Header} [get_files HOLOLINK_def.svh]
add_files -norecurse -fileset $src [concat \
    [lsort [glob [file join $repo hw rtl hwhs *.v]]] \
    [list [file join $repo hw rtl demo transport_demo.v] \
          [file join $repo hw rtl top mrmac_100g.sv] \
          [file join $repo hw rtl top mrmac_tx_cdc.sv] \
          [file join $repo hw rtl top mrmac_rx_cdc.sv] \
          [file join $repo hw rtl top backline_hsb_top.sv]] ]

set_property verilog_define [list HIF_CLK_FREQ=$hif_hz BACKLINE_BUILD_ID=$build_id] $src

#################################################
# Block designs
#################################################
source [file join $repo hw bd amd_procs.tcl]
amd_open [file join $amd_hw vpk120m_ernic_ref_design.tcl]
# Turn on M_AXI_LPD in AMD's CIPS config, for the BRAM windows at 0x8000_0000
amd_load_proc create_hier_cell_cips_block [list \
    "      PS_USE_M_AXI_FPD {1} \\\n" \
    "      PS_USE_M_AXI_FPD {1} \\\n      PS_USE_M_AXI_LPD {1} \\\n" ]
source [file join $repo hw bd platform.tcl]

import_files -fileset $src [file join $example_dir mrmac_0_ex mrmac_0_ex.srcs sources_1 bd mrmac_0_exdes_support mrmac_0_exdes_support.bd]
file delete -force $example_dir
open_bd_design [get_files mrmac_0_exdes_support.bd]
# The example uses 0xA4090000; keep the address used by platform.tcl and mrmac-up.
set_property offset 0xA4040000 [get_bd_addr_segs s_axi/SEG_mrmac_0_core_Reg]
set_property CONFIG.FREQ_HZ 156250000 [get_bd_ports {ref_clk_p_0 ref_clk_n_0}]
validate_bd_design
save_bd_design
close_bd_design mrmac_0_exdes_support
cr_bd_platform $hif_mhz $build_id

foreach bd {mrmac_0_exdes_support platform} {
    set f [get_files $bd.bd]
    set_property REGISTERED_WITH_MANAGER 1 $f
    set_property SYNTH_CHECKPOINT_MODE "Hierarchical" $f
    add_files -norecurse -fileset $src [make_wrapper -fileset $src -files $f -top]
}

set_property top backline_hsb_top $src
set_property top_auto_set 0 $src
update_compile_order -fileset $src

#################################################
# Constraints
#################################################
set con [get_filesets constrs_1]
add_files -fileset $con [list \
    [file join $repo hw constraints mrmac_100g.xdc] \
    [file join $repo hw constraints backline_hsb.xdc] \
    [file join $repo hw constraints hsb_ram_style.xdc] ]
set_property used_in_synthesis 0      [get_files mrmac_100g.xdc]
set_property used_in_synthesis 0      [get_files backline_hsb.xdc]
set_property used_in_implementation 0 [get_files hsb_ram_style.xdc]
set_property target_constrs_file [get_files backline_hsb.xdc] $con

# Explore directives and post-route phys_opt, to close timing at 320 MHz (~2x run time)
set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
# Fan-out replication and retiming on the 644.53 MHz MAC-side logic
set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]

puts "INFO: created [get_property DIRECTORY [current_project]]/$proj_name.xpr"
