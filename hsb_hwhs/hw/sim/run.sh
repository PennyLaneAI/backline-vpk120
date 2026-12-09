#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xanadu Quantum Technologies Inc.
#
# hw/sim/run.sh [lint|sim|all]   (default: all)
#
#   lint  Verilator lint of backline_hsb_top
#   sim   tb_hwhs_engine, tb_hwhs_hsb, tb_vp_bypass, tb_rx_parser, tb_stx_strip, tb_mrmac_rx_cdc,
#         tb_mrmac_rx_cdc_rst, tb_mrmac_tx_cdc and tb_mrmac_tx_cdc_rst
#
# Needs Verilator >= 5.048.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="${OUT:-$REPO/build/sim}"
mkdir -p "$OUT"

VER="$(verilator --version | awk '{print $2}')"
if [ "$(printf '%s\n' 5.048 "$VER" | sort -V | head -1)" != 5.048 ]; then
    echo "run.sh needs Verilator 5.048 or newer, found $VER" >&2
    exit 1
fi

HSB="${HSB:-$REPO/third_party/hsb/nv_hsb_ip}"   # make passes the copy with patches/ applied
{ ls "$HSB"/*/*pkg.sv; ls "$HSB"/*/*.sv | grep -v 'pkg\.sv$'; } > "$OUT/hsb.f"
RTL=("$REPO"/hw/rtl/hwhs/*.v)
WARN=(-Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-UNOPTFLAT -Wno-TIMESCALEMOD)

what="${1:-all}"

if [ "$what" = lint ] || [ "$what" = all ]; then
    echo "== lint backline_hsb_top"
    verilator --lint-only -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
        -Wno-UNDRIVEN -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD -Wno-PROCASSINIT \
        --top-module backline_hsb_top +incdir+"$REPO/hw/rtl/hsb_cfg" -f "$OUT/hsb.f" \
        "$HERE/xpm_models.sv" "$HERE/lint_stubs.sv" "${RTL[@]}" "$REPO/hw/rtl/top/mrmac_100g.sv" \
        "$REPO/hw/rtl/top/mrmac_tx_cdc.sv" "$REPO/hw/rtl/top/mrmac_rx_cdc.sv" \
        "$REPO/hw/rtl/top/backline_hsb_top.sv" \
        2>&1 | grep -E '^%(Error|Warning)' | grep -v '/third_party/' || true
fi

if [ "$what" = sim ] || [ "$what" = all ]; then
    echo "== build tb_hwhs_engine"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_hwhs_engine -Mdir "$OUT/obj_engine" \
        "$REPO/hw/rtl/hwhs/hwhs_engine.v" "$HERE/hwhs_engine_sva.sv" "$HERE/tb_hwhs_engine.sv" \
        -o tb_hwhs_engine > "$OUT/build_engine.log" 2>&1 || { tail -40 "$OUT/build_engine.log"; exit 1; }
    echo "== run tb_hwhs_engine"
    "$OUT/obj_engine/tb_hwhs_engine"

    echo "== build tb_hwhs_hsb"
    # -fno-expand: avoids a Verilator 5.052 crash on HSB's rrarb
    verilator --binary --timing --assert -j 0 -fno-expand "${WARN[@]}" --top-module tb_hwhs_hsb -Mdir "$OUT/obj_tb" \
        +incdir+"$REPO/hw/rtl/hsb_cfg" -f "$OUT/hsb.f" "$HERE/xpm_models.sv" "${RTL[@]}" \
        "$HERE/hwhs_engine_sva.sv" "$HERE/tb_hwhs_hsb.sv" -o tb_hwhs_hsb > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }
    echo "== run tb_hwhs_hsb"
    "$OUT/obj_tb/tb_hwhs_hsb"
    echo "== run tb_hwhs_hsb +plain_write"
    "$OUT/obj_tb/tb_hwhs_hsb" +plain_write
    echo "== run tb_hwhs_hsb +send"
    "$OUT/obj_tb/tb_hwhs_hsb" +send
    echo "== run tb_hwhs_hsb +loopback"
    "$OUT/obj_tb/tb_hwhs_hsb" +loopback

    echo "== build tb_vp_bypass"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_vp_bypass -Mdir "$OUT/obj_vp" \
        +incdir+"$REPO/hw/rtl/hsb_cfg" -f "$OUT/hsb.f" "$HERE/xpm_models.sv" "$HERE/tb_vp_bypass.sv" -o tb_vp_bypass \
        > "$OUT/build_vp.log" 2>&1 || { tail -40 "$OUT/build_vp.log"; exit 1; }
    echo "== run tb_vp_bypass"
    "$OUT/obj_vp/tb_vp_bypass"
    echo "== run tb_vp_bypass +busy"
    "$OUT/obj_vp/tb_vp_bypass" +busy

    echo "== build tb_rx_parser"
    sed 's/^module rx_parser/module rx_parser_ref/' "$REPO/third_party/hsb/nv_hsb_ip/rx_parser/rx_parser.sv" \
        > "$OUT/rx_parser_ref.sv"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_rx_parser -Mdir "$OUT/obj_rxp" \
        +incdir+"$REPO/hw/rtl/hsb_cfg" -f "$OUT/hsb.f" "$HERE/xpm_models.sv" "$OUT/rx_parser_ref.sv" \
        "$HERE/tb_rx_parser.sv" -o tb_rx_parser > "$OUT/build_rxp.log" 2>&1 || { tail -40 "$OUT/build_rxp.log"; exit 1; }
    echo "== run tb_rx_parser"
    "$OUT/obj_rxp/tb_rx_parser"
    echo "== run tb_rx_parser +busy"
    "$OUT/obj_rxp/tb_rx_parser" +busy

    echo "== build tb_stx_strip"
    sed 's/^module sensor_tx_pkt_proc/module sensor_tx_pkt_proc_ref/' \
        "$REPO/third_party/hsb/nv_hsb_ip/sensor_tx/sensor_tx_pkt_proc.sv" > "$OUT/sensor_tx_pkt_proc_ref.sv"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_stx_strip -Mdir "$OUT/obj_strip" \
        +incdir+"$REPO/hw/rtl/hsb_cfg" -f "$OUT/hsb.f" "$HERE/xpm_models.sv" "$OUT/sensor_tx_pkt_proc_ref.sv" \
        "$HERE/tb_stx_strip.sv" -o tb_stx_strip > "$OUT/build_strip.log" 2>&1 || { tail -40 "$OUT/build_strip.log"; exit 1; }
    echo "== run tb_stx_strip"
    "$OUT/obj_strip/tb_stx_strip"
    echo "== run tb_stx_strip +gaps"
    "$OUT/obj_strip/tb_stx_strip" +gaps

    echo "== build tb_mrmac_rx_cdc"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_mrmac_rx_cdc -Mdir "$OUT/obj_rxcdc" \
        "$HERE/xpm_models.sv" "$REPO/hw/rtl/top/mrmac_rx_cdc.sv" "$HERE/tb_mrmac_rx_cdc.sv" -o tb_mrmac_rx_cdc \
        > "$OUT/build_rxcdc.log" 2>&1 || { tail -40 "$OUT/build_rxcdc.log"; exit 1; }
    echo "== run tb_mrmac_rx_cdc"
    "$OUT/obj_rxcdc/tb_mrmac_rx_cdc"
    echo "== run tb_mrmac_rx_cdc +busy"
    "$OUT/obj_rxcdc/tb_mrmac_rx_cdc" +busy

    echo "== build tb_mrmac_rx_cdc_rst"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_mrmac_rx_cdc_rst -Mdir "$OUT/obj_rxrst" \
        "$HERE/xpm_models.sv" "$REPO/hw/rtl/top/mrmac_rx_cdc.sv" "$HERE/tb_mrmac_rx_cdc_rst.sv" -o tb_mrmac_rx_cdc_rst \
        > "$OUT/build_rxrst.log" 2>&1 || { tail -40 "$OUT/build_rxrst.log"; exit 1; }
    echo "== run tb_mrmac_rx_cdc_rst"
    "$OUT/obj_rxrst/tb_mrmac_rx_cdc_rst"

    echo "== build tb_mrmac_tx_cdc"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_mrmac_tx_cdc -Mdir "$OUT/obj_txcdc" \
        "$HERE/xpm_models.sv" "$REPO/hw/rtl/top/mrmac_tx_cdc.sv" "$HERE/tb_mrmac_tx_cdc.sv" -o tb_mrmac_tx_cdc \
        > "$OUT/build_txcdc.log" 2>&1 || { tail -40 "$OUT/build_txcdc.log"; exit 1; }
    echo "== run tb_mrmac_tx_cdc"
    "$OUT/obj_txcdc/tb_mrmac_tx_cdc"
    echo "== run tb_mrmac_tx_cdc +busy"
    "$OUT/obj_txcdc/tb_mrmac_tx_cdc" +busy

    echo "== build tb_mrmac_tx_cdc_rst"
    verilator --binary --timing --assert -j 0 "${WARN[@]}" --top-module tb_mrmac_tx_cdc_rst -Mdir "$OUT/obj_txrst" \
        "$HERE/xpm_models.sv" "$REPO/hw/rtl/top/mrmac_tx_cdc.sv" "$HERE/tb_mrmac_tx_cdc_rst.sv" -o tb_mrmac_tx_cdc_rst \
        > "$OUT/build_txrst.log" 2>&1 || { tail -40 "$OUT/build_txrst.log"; exit 1; }
    echo "== run tb_mrmac_tx_cdc_rst"
    "$OUT/obj_txrst/tb_mrmac_tx_cdc_rst"
fi
