# Patches to NVIDIA's HSB IP

The folder containts the patches for the IP. `make hsb-src` copies the IP to `build/hsb/nv_hsb_ip` and applies the patches in name order.

| Patch | What it changes |
|---|---|
| `0001-dp_pkt-imm_disable-plain-write.patch` | bit 17 of the host UDP port word (`imm_disable`): with `md_disable`, the last packet of a frame is a plain UC WRITE instead of WRITE_WITH_IMM |
| `0002-sif-single-clock-fifos.patch` | with `SIF_ON_HIF_CLK`, the bypass virtual port and the sensor-TX buffer use single-clock FIFOs, and the sensor ports take hif's reset |
| `0003-rx_parser-two-stage-ipv4-checksum.patch` | the IPv4 header checksum in 2 pipeline stages |
| `0004-eth_pkt-no-arbiter-register-without-vlan.patch` | with `DISABLE_VLAN`, don't need the second register after the transmit arbiter; the arbiter moves only on the port's tready |
| `0005-sensor_tx-register-output-always-ready.patch` | with `SIF_TX_ALWAYS_READY`, the sensor-TX output is its input registered once instead of the FIFO's output |
| `0006-packetizer-one-beat-vp-bypass.patch` | with `SIF_RX_VP_BYPASS`, a one-beat sensor packet that finds the bypass virtual port empty goes to an output register instead of its FIFO |
| `0007-rx_parser-release-frame-sooner.patch` | with no VLAN tag and the IPv4 header in the first beat, the IPv4 checksum is summed as that beat arrives; a frame's metadata is read in the cycle every metadata FIFO holds it |
| `0008-sensor_tx-one-stage-header-icrc-drop.patch` | when the RoCE header and ICRC fit in one beat, sensor-TX drops both in one registered stage instead of `axis_drop` and `axis_drop_tail` |
| `0009-dp_pkt-send_enable-send-only.patch` | bit 18 of the host UDP port word (`send_enable`): with `md_disable`, every packet is a UC SEND_ONLY with no RETH. `roce_icrc` and `lfsr_hc` learn the SEND's last-beat size for its ICRC. Frames must be a multiple of 64 B |

`hw/rtl/hsb_cfg/HOLOLINK_def.svh` turns on `DISABLE_VLAN`, `SIF_ON_HIF_CLK`, `SIF_TX_ALWAYS_READY` and `SIF_RX_VP_BYPASS`.

To add one, change the IP in a git checkout of the vendored copy, commit, and export the commit:

```bash
cp -R third_party/hsb/nv_hsb_ip /tmp/nv_hsb_ip && cd /tmp/nv_hsb_ip
git init -q && git add -A && git commit -qm vendored
for p in <repo>/patches/*.patch; do git am -q "$p"; done
# edit, then
git commit -am "<area>: <what it does>"
git format-patch -1 -o <repo>/patches/ --start-number <next number>
```
