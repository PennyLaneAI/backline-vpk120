# Patches to NVIDIA's HSB IP

The folder containts the patches for the IP. `make hsb-src` copies the IP to `build/hsb/nv_hsb_ip` and applies the patches in name order.

| Patch | What it changes |
|---|---|
| `0001-dp_pkt-imm_disable-plain-write.patch` | bit 17 of the host UDP port word (`imm_disable`): with `md_disable`, the last packet of a frame is a plain UC WRITE instead of WRITE_WITH_IMM |
| `0002-sif-single-clock-fifos.patch` | with `SIF_ON_HIF_CLK`, the bypass virtual port and the sensor-TX buffer use single-clock FIFOs, and the sensor ports take hif's reset |
| `0003-rx_parser-two-stage-ipv4-checksum.patch` | the IPv4 header checksum in 2 pipeline stages |
| `0004-eth_pkt-no-arbiter-register-without-vlan.patch` | with `DISABLE_VLAN`, don't need the second register after the transmit arbiter; the arbiter moves only on the port's tready |
| `0005-sensor_tx-register-output-always-ready.patch` | with `SIF_TX_ALWAYS_READY`, the sensor-TX output is its input registered once instead of the FIFO's output |

`hw/rtl/hsb_cfg/HOLOLINK_def.svh` turns on `DISABLE_VLAN`, `SIF_ON_HIF_CLK` and `SIF_TX_ALWAYS_READY`.

To add one, change the IP in a git checkout of the vendored copy, commit, and export the commit:

```bash
cp -R third_party/hsb/nv_hsb_ip /tmp/nv_hsb_ip && cd /tmp/nv_hsb_ip
git init -q && git add -A && git commit -qm vendored
for p in <repo>/patches/*.patch; do git am -q "$p"; done
# edit, then
git commit -am "<area>: <what it does>"
git format-patch -1 -o <repo>/patches/ --start-number <next number>
```
