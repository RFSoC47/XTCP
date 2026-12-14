# Integrate XTCP 2.0.0

[Overview](README.md) · [中文集成手册](docs/集成手册.md) · [Measurement definitions](docs/MEASUREMENTS.md) · [Model migration](RELEASE_NOTES.md)

## 1. Select the contract

XTCP is a passive, single-connection IPv4 TCP endpoint. The host initiates a TCP connection. A separate UDP service handles byte-addressed control reads and writes. The endpoint terminates XGMII and includes the MAC. The reference application supplies an RX ring and traffic generators. The board project supplies the transceiver, PCS/PMA, reference clock, synchronization and pinout.

| MODEL | Product | IP MTU in bytes | APP_CLK / LINE_CLK in MHz | TX and RX data | TX count | RX mask | RX address and size |
|---:|---|---:|---|---:|---:|---:|---:|
| 0 | XTCP-10G-STD | 1500 | 156.25 / 156.25 | 64 | 4 | 8 | 18 |
| 1 | XTCP-10G-BRAM | 1500 | 156.25 / 156.25 | 64 | 4 | 8 | 17 |
| 2 | XTCP-25G-STD | 1500 or 9000 | 195.3125 / 390.625 | 128 | 5 | 16 | 19 |

Port widths are in bits. Both 10G implementations use a 256 KiB transmit store. Their example receive rings are 256 and 128 KiB. The 25G implementation uses a 1024 KiB transmit store and a 512 KiB example receive ring. Select a product at elaboration time. The 25G MTU changes at the host, followed by a new TCP connection.

## 2. Configure an instance

### 2.1 IP Catalog and Block Design

Open a Vivado 2025.2 project for the target part. Under **Settings → IP → Repository**, add the directory [ip_repo](ip_repo) and update the catalog. Find **XTCP** and check the exact VLNV `xtcp:network:xtcp:2.0`. In IP Integrator use **Add IP**, select the product by name, enter the identity parameters and regenerate output products. Save, close and reopen the block design. Verify the instance configuration, clock frequencies and external widths against the table above.

| Field | Width | Generic default | Interpretation |
|---|---:|---|---|
| `LOCAL_MAC` | 48 | `025100030001` | Hex digits in network order, 02:51:00:03:00:01 |
| `LOCAL_IP` | 32 | `C0A80A0A` | IPv4 192.168.10.10 |
| `TCP_PORT` | 16 | 24 | TCP listen port |
| `RBCP_PORT` | 16 | 4660 | UDP control port |

Choose a unique unicast MAC, a unique IPv4 address and nonzero ports. Test values below use a locally administered MAC with high bits set so truncation is visible. The generic defaults and the prebuilt board addresses are different. IP customization changes elaboration parameters. It does not rewrite a prebuilt image.

```tcl
# In a new Vivado project, with pwd at the SDK root.
set root [file normalize .]
set_property ip_repo_paths [list [file join $root ip_repo]] [current_project]
update_ip_catalog
create_bd_design link25
set ep [create_bd_cell -type ip -vlnv xtcp:network:xtcp:2.0 endpoint]
set_property -dict [list CONFIG.MODEL 2 CONFIG.LOCAL_MAC 0xA2C500030053 \
    CONFIG.LOCAL_IP 0xC0A80A33 CONFIG.TCP_PORT 0x59E4 CONFIG.RBCP_PORT 0x1204] $ep
source [file join $root tools xtcp_bd.tcl]
xtcp_external_ports $ep 2
validate_bd_design
save_bd_design
```

This example exports the native ports for a test harness. Connect real clock nets, reset logic, application, XGMII and control in a board design. In an existing project preserve all other IP repositories. The full three-model test is in [catalog_test.tcl](tools/catalog_test.tcl). It uses fresh directories and checks IP readback after reopening each design. Use the product selection GUI or the exact numeric values in the table.

### 2.2 Direct RTL

Read [rtl.f](rtl.f) in order relative to the root. Enable `XPM_MEMORY` and `XPM_CDC`. In a new Vivado project the following registers the files for an RTL integration project.

```tcl
set root [file normalize .]
set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY} [current_project]
set fd [open [file join $root rtl.f] r]
foreach rel [split [string trim [read $fd]] "\n"] {
    add_files -norecurse [file join $root $rel]
}
close $fd
add_files -norecurse [lsort [glob [file join $root examples *.sv]]]
```

Instantiate [xtcp](ip_repo/xtcp/hdl/xtcp.v) and, for the demo, [xtcp_example_app](examples/xtcp_example_app.sv). Pass the same `MODEL` and identity to both. The complete port map is in [tb_xtcp.sv](sim/tb_xtcp.sv). Use one copy of the endpoint. Keep per-rate XGMII modules distinct even when they have the same external widths. The board-specific HDL lists select only the matching backend and application.

### 2.3 Clocks, reset and PHY

![Clock domains and application boundary](docs/figures/path.svg)

- **10G** · Connect `APP_CLK` and `LINE_CLK` to the same 156.25 MHz clock net. Drive both resets from the same synchronously released reset. Independent clocks of the same frequency can have arbitrary phase.
- **25G** · The 64-bit XGMII clock runs at 390.625 MHz. The internal bridge converts the interface to 128 bits at 195.3125 MHz. The distinct clock domains use asynchronous FIFOs. Release each active-high reset synchronously with its clock after PHY and clock startup. Use `APP_RESET_OUT` in the application domain.
- **XGMII** · The PHY supplies `XGMII_RXD[63:0]` and `XGMII_RXC[7:0]`. XTCP drives `XGMII_TXD[63:0]` and `XGMII_TXC[7:0]`. Lane 0 is bits 7 through 0, with the corresponding control bit 0. Keep XGMII data and control aligned. Check the selected PHY's alignment, reset and clocking requirements.

For 25G add the FIFO constraints to the board constraint set. Review [the board CDC example](boards/rdx051/XTCP-25G-STD/line25/cdc.xdc) before adapting the hierarchy. Check matched objects, timing, CDC, pulse widths, bus skew and any exceptions in the new design.

```tcl
set fifo [file join $root tools axis_async_fifo.tcl]
add_files -fileset constrs_1 -norecurse $fifo
set_property FILE_TYPE TCL [get_files $fifo]
set_property PROCESSING_ORDER LATE [get_files $fifo]
```

## 3. Implement the application

![MSB-first TX packing, RX byte enables and ring wrap](docs/figures/lanes.svg)

All USER and RBCP signals below are synchronous with `APP_CLK`. Directions are relative to XTCP.

### Send a stream

`USER_TX_D` and `USER_TX_B` are inputs. Put the first valid byte at the most significant end. `USER_TX_B` counts valid bytes, from zero to 8 or 16. Zero inserts an idle beat. For three bytes `11 22 33` on 10G use `64'h1122330000000000` and `4'd3`. On 25G put those bytes in bits 127 through 104 and drive `5'd3`. A byte count has no message-boundary meaning in TCP.

`USER_TX_AFULL` is an output. Stop initiating new bytes when it rises. Keep any unsent bytes in your producer and drive zero counts on idle cycles. Account for registered beats already in flight. The current store asserts backpressure when disabled, during clear or at occupancy ≥ capacity minus 256 bytes. This margin also covers the endpoint's pipeline. Preserve ordering during a stall. Observe `USER_SESSION_ESTABLISHED` before initiating application data.

### Receive a stream

- Provide byte-enable RAM in the application or implement equivalent consumption logic. `USER_RX_WADR`, `USER_RX_WDAT` and `USER_RX_WENB` are outputs. For each asserted bit `i` of the mask write `WDAT[8*i +: 8]` into byte lane `i` in the selected row. Use the address bits above bit 2 on 10G and above bit 3 on 25G to select the row. At aligned offset zero the first byte occupies the MSB lane. For an offset of two and three bytes on 10G the mask is `8'h38`.
- `USER_RX_SIZE` is an input in bytes. The example uses `(1 << address_bits) - 16`. `USER_RX_RADR` is the next unconsumed byte address. It advances only after the local consumer has taken the bytes. The modulo difference `WADR - RADR` describes committed, unread data in the example. Keep the wrap width equal to the selected address width. Preserve forwarding on synchronous same-row read/write collisions.
- When `USER_RX_CLR_ENB` is asserted and the session is inactive, realign the read pointer to the write pointer. Track the ring's wrap separately from the 32-bit TCP sequence space. A stalled read pointer reduces the available receive window even if the application ignores the payload.

### Close and reopen

Treat `USER_SESSION_CLOSE_REQ` as an instruction to finalize the current stream. The established indication can remain active during close. Stop generating unrelated data, drain the application tail and assert `USER_SESSION_CLOSE_ACK` once ready. The reference application connects ACK to REQ and relies on its short drain path. Longer pipelines must provide their own close policy. Wait for the inactive state before reconfiguring the demo or reusing per-connection state. A reset can discard outstanding bytes.

### Control and diagnostics

`RBCP_ACT` indicates control activity. Decode the 32-bit byte address `RBCP_ADDR` and strobes `RBCP_WE` / `RBCP_RE`, take write data from `RBCP_WD` and return `RBCP_ACK` and `RBCP_RD`. Data is eight bits wide. The demo acknowledges addresses below `0x200`. Keep core diagnostics separate. Multi-byte fields use network byte order.

| Demo address | Length | Operation |
|---|---:|---|
| `0x04` | 1 | Mode while idle. Write 0 for sink, 1 for source or 64 for echo |
| `0x10` | 1 | Source rate in 100 Mbit/s units. Range 1–100 on 10G, 1–250 on 25G |
| `0x18` | 8 | Source length in bytes, most significant byte first |
| `0x40` | 18 | XTCP signature, MAC, IPv4, TCP and UDP ports |
| `0x104` | 1 | Backend profile. Both 10G products return 0 and 25G returns 2 |
| `0x105` | 1 | Bit 0 connected, bit 1 source, bit 2 echo |
| `0x106` | 2 | Board status flags |
| `0x108` | 1 | Write 1 to latch the application counters |
| `0x110` | 48 | Four 64-bit fields for TX bytes, RX bytes, stall cycles and cycles, followed by session and sample IDs, a reserved word and two 16-bit status fields |

Use [the host client](tools/xtcp_client.py) for the exact decode. In a custom application replace the demo register map and corresponding host logic together. Never rely on a backend profile alone for image identification. Check `identity.json` and the bitstream digest.

## 4. Verify the selected integration

Run in a Vivado 2025.2 shell from this directory. Use a new output path each time. The catalog and wire scripts generate project and simulation files. These commands do not request synthesis or implementation.

```sh
vivado -mode batch -source tools/catalog_test.tcl -tclargs ../check_catalog
vivado -mode batch -source sim/run.tcl -tclargs ../check_10_std 0 1500
vivado -mode batch -source sim/run.tcl -tclargs ../check_10_bram 1 1500
vivado -mode batch -source sim/run.tcl -tclargs ../check_25_std 2 1500
vivado -mode batch -source sim/run.tcl -tclargs ../check_25_jumbo 2 9000
```

Check exit status, `XTCP_REOPEN` for all three instances, `catalog_results.tsv` and the appropriate `XTCP_WIRE_PASS` line. Inspect the simulator's `xtcp_frames.txt`. Stimuli include ARP, RBCP, a TCP handshake, payloads of 1, 17 and 1460 bytes, a further 8960 bytes for Jumbo, echo and FIN. These tests exercise both full and partial words. Hardware reliability and achievable frequency require board evidence.

## 5. Use the reference board and host

The prebuilt images use RDX051, `xcku5p-ffvb676-2-i`, a 156.25 MHz GT reference, port A and a matching single-lane adapter and optical path. Verify the board layout and oscillator selection. Use a nonessential host slot with no active driver for that card. The networking image does not maintain the card's original PCIe function. Program only the intended FPGA's volatile configuration with the selected BIT and matching LTX. Preserve a known recovery image and ensure the target can safely return to it.

| Image | Local MAC | IPv4 | TCP / RBCP |
|---|---|---|---|
| Both 10G products | 02:51:00:03:00:11 | 192.168.10.11 | 24 / 4660 |
| 25G product | 02:51:00:03:00:13 | 192.168.10.13 | 24 / 4660 |

On an isolated Linux data interface already configured as 192.168.10.20/24 with matching MTU, run the example below. The 25G reference link uses FEC off. For 10G change the destination to 192.168.10.11 and use MTU 1500. Use an unused output path for each measurement.

```sh
python3 tools/xtcp_client.py probe 192.168.10.13 --bind 192.168.10.20
python3 tools/xtcp_client.py echo 192.168.10.13 --bind 192.168.10.20 --bytes 65539
cc -O3 -std=gnu11 -Wall -Wextra -pthread -o ../xtcp_perf tools/linux/xtcp_perf.c
../xtcp_perf --selftest
python3 tools/xtcp_measure.py receive 192.168.10.13 --bind 192.168.10.20 --binary ../xtcp_perf --output ../rx.json --bytes 4294967313
python3 tools/xtcp_measure.py send 192.168.10.13 --bind 192.168.10.20 --binary ../xtcp_perf --output ../tx.json --bytes 4294967313
python3 tools/xtcp_measure.py echo 192.168.10.13 --bind 192.168.10.20 --binary ../xtcp_perf --output ../echo.json --bytes 1073741841
```

Modes are named from the host. `receive` measures FPGA to host. `send` measures host to FPGA and reconciles the application's byte counter. `echo` verifies returned data and reports the rate in each direction. Compare rates only under matching conditions. Inspect NIC CRC and drop counters, peer MSS, CPU load and TCP retransmissions. An application byte count alone cannot verify content on a sink path.

For a custom image, choose one [reference directory](boards/rdx051). Its `build.tcl` expects a fresh output directory followed, optionally, by a 12-digit MAC, an 8-digit IPv4 address and two decimal ports. Invoking it launches a full board build. This separate procedure was not run as part of SDK integration validation. Review the selected part, constraints, PHY options and all timing reports before hardware use.

## 6. Check the Linux data port

Use the [Linux host guide](docs/Linux.md) to check routing, link counters, queue selection and the client CPU cost. Run a default-policy echo first. For a dedicated port the guide includes an optional one-flow TX rule, a check of its packet counters and a cleanup procedure. Keep the management interface separate.

On the X710, the minimum 10 s rates for the standard and BRAM images were 8.5158 and 8.1340 Gbit/s in the original echo runs. With a software rule selecting TX 4 they were 9.4546 and 8.7709 Gbit/s. Each run used the corresponding original image. RX selection was observed. These figures describe a specific host, driver and traffic pattern.
