# XTCP 2.0.0 · FPGA TCP for 10 and 25 Gigabit Ethernet

**English** · [简体中文](README.zh-CN.md)　|　[Integration](INTEGRATION.md) · [Linux host](docs/Linux.md) · [Vivado IP](ip_repo) · [Board designs](boards/rdx051) · [Downloads](https://github.com/RFSoC47/XTCP/releases/tag/v2.0.0)

**XTCP (eXtreme TCP)** streams readout data between FPGA logic and a standard TCP socket. One Vivado IP provides three single-connection endpoints with an Ethernet MAC, IPv4, TCP and UDP register access. A single 25G image handles standard and jumbo frames.

## Measured throughput on RDX051

**One TCP connection, application payload in Gbit/s.** At a 9000-byte MTU, the 25G image delivered **24.665** towards the host and **24.245** towards the FPGA in separate transfers. Sustained echo averaged **23.457** per direction.

| Model | MTU (B) | FPGA → host | Host → FPGA | Echo mean | Echo · TX 4 |
|---|---:|---:|---:|---:|---:|
| XTCP-10G-STD | 1500 | 9.488 | 9.488 | 9.460 | 9.472 |
| XTCP-10G-BRAM | 1500 | 9.491 | 9.466 | 8.907 | 9.162 |
| XTCP-25G-STD | 1500 | 23.126 | 22.425 | 17.516 | — |
| XTCP-25G-STD | 9000 | 24.665 | 24.245 | 23.457 | — |

Each one-way figure is the median of six independent transfers. Echo mean gives the sustained per-direction rate for the original run. The last column covers two additional runs with host TX queue 4 selected for one flow. Each run had a 3600 s budget and about 3595 s of transfer. A dash marks an untested combination.

## System architecture

![User streams and registers connected through the XTCP endpoint and board PHY to Linux](docs/figures/architecture.svg)

TX in green carries user data to the host. RX in blue writes into the application's receive ring. The purple register path shares the physical link. At 25G, asynchronous FIFOs and width adapters connect a 128-bit application interface at 195.3125 MHz to 64-bit XGMII at 390.625 MHz. The RDX051 GT reference remains at 156.25 MHz.

[Endpoint RTL](ip_repo/xtcp/hdl/xtcp.v) · [Example application](examples/xtcp_example_app.sv) · [Testbench](sim/tb_xtcp.sv) · [Host tools](tools) · [Resources](docs/figures/resources.svg) · [Test methods](docs/MEASUREMENTS.md)

## Choose a product

| MODEL | Product | IP MTU, bytes | Application port | RX ring / TX store | RX address |
|---:|---|---:|---|---:|---:|
| 0 | XTCP-10G-STD | 1500 | 64 bits at 156.25 MHz | 256 / 256 KiB | 18 bits |
| 1 | XTCP-10G-BRAM | 1500 | 64 bits at 156.25 MHz | 128 / 256 KiB | 17 bits |
| 2 | XTCP-25G-STD | 1500 or 9000 | 128 bits at 195.3125 MHz | 512 / 1024 KiB | 19 bits |

Choose the standard 10G build for the larger receive ring. The BRAM variant uses no UltraRAM in the reference implementation. The 25G build handles both MTUs with the same bitstream. RX capacities refer to the example application's physical receive RAM. The advertised TCP window also depends on occupancy, scaling and reserved space.

## Get started

1. **From IP Catalog** · In Vivado 2025.2, add [ip_repo](ip_repo) to IP Repositories. Add `xtcp:network:xtcp:2.0`, choose the named product and set `LOCAL_MAC`, `LOCAL_IP`, `TCP_PORT` and `RBCP_PORT`. Use one unique, locally administered unicast MAC address per endpoint.
2. **From source** · Consume [rtl.f](rtl.f) relative to the SDK root with XPM memory and CDC enabled. See [the endpoint](ip_repo/xtcp/hdl/xtcp.v), [the example application](examples/xtcp_example_app.sv) and [the testbench](sim/tb_xtcp.sv). Choose one path for the endpoint in any project.
3. **On RDX051** · The separate `XTCP-2.0.0-RDX051.zip` contains the tested KU5P images. Match board, oscillator, port, model and SHA-256 to `identity.json` first. Reference projects use [one board top per model](boards/rdx051). The same 10G address is used by both images. The prebuilt IP addresses differ from the generic IP defaults.
4. **Check the interface** · From the SDK root in a Vivado 2025.2 shell, select a new output directory for every call. These two commands check all three IP variants and simulate a 25G Jumbo endpoint. See [the guide](INTEGRATION.md) for the remaining simulations.

```sh
vivado -mode batch -source tools/catalog_test.tcl -tclargs ../catalog_test
vivado -mode batch -source sim/run.tcl -tclargs ../wire25_jumbo 2 9000
```

## Sustained echo and host queues

Each row is one independent connection. Rates use one copy of the returned data in Gbit/s. P05 is the 18th lowest of 359 complete 10 s windows. The client checked every returned byte. Each one-way trial in the first table transferred 4 GiB + 17 B. The trials preceded and followed the corresponding original echo, three on each side.

| Product | MTU | Test | Verified TB | Mean | P05 | Host / FPGA retransmits |
|---|---:|---|---:|---:|---:|---:|
| XTCP-25G-STD | 9000 | Original | 10.5410 | 23.4571 | 22.4894 | 0 / 0 |
| XTCP-25G-STD | 1500 | Original | 7.8711 | 17.5157 | 12.1606 | 0 / 0 |
| XTCP-10G-STD | 1500 | Original | 4.2510 | 9.4598 | 9.4196 | 1,823 / 18,052 |
| XTCP-10G-BRAM | 1500 | Original | 4.0027 | 8.9072 | 8.3788 | 0 / 197,110 |
| XTCP-10G-STD | 1500 | TX 4 | 4.2566 | 9.4722 | 9.4638 | 0 / 0 |
| XTCP-10G-BRAM | 1500 | TX 4 | 4.1171 | 9.1619 | 8.8231 | 0 / 0 |

On the X710, the two additional 10G runs recorded zero retransmissions at both ends and two out-of-order segments at the host in each run. Only the TX queue was specified. Queue behavior depends on the NIC and driver. Start with the default policy and use [the Linux guide](docs/Linux.md) to measure your own link.

![Two queue policies on the X710](docs/figures/queues.svg)

## Downloads and migration

[Source and IP](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-source.zip) · [RDX051 BIT and LTX](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-RDX051.zip) · [Validation and replay](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-validation.zip) · [SHA-256](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/SHA256SUMS.txt)

From the extracted validation directory, run `python3 -I -B recompute.py` with Python 3.10 or later. It uses local measurements and the Python standard library.

**Upgrading from 1.0.0** · Files now start at the repository root. Drop the old `sdk/` prefix from paths and add `ip_repo/` to Vivado. A 25G instance with `PROFILE=1` requires `MODEL=2`. In 2.0.0, `MODEL=1` selects 10G BRAM. Regenerate the instance and match the application model. See the [migration notes](RELEASE_NOTES.md).

The [1.0.0 release](https://github.com/RFSoC47/XTCP/releases/tag/v1.0.0) and [paper supplement](https://github.com/RFSoC47/XTCP/releases/download/v1.0.0/XTCP-paper-supplement.zip) preserve the earlier hardware and the original research dataset.

## Scope and reproducibility

The SDK includes a passive IPv4 endpoint, one data connection, an RBCP register path and a demonstration application. Use a trusted, isolated network. The register service can change application state. Supply your own transceiver, PCS/PMA, clocking, pin assignments and board-level constraints when porting the IP.

[xtcp.json](xtcp.json) specifies model and source mappings. The release separates tests of the packaged RTL and IP integration from tests of existing routed board images. Measurements apply to the image hashes and test conditions identified in the accompanying validation archive. No bit-for-bit rebuild from the repackaged source is claimed.

Original work © 2026 Tao Xue, [Apache License 2.0](LICENSE). Third-party notices stay with their files. See [NOTICE](NOTICE) and [third-party components](THIRD_PARTY.md). AMD components are supplied by the user's Vivado installation.
