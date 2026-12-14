# XTCP 2.0.0 release notes

[Overview](README.md) · [中文首页](README.zh-CN.md) · [Interface contract](INTEGRATION.md) · [Test methods](docs/MEASUREMENTS.md)

## Two additional 10G echo runs on the X710

One software egress rule selected TX queue 4 for the test connection. Both runs used MTU 1500, the same host and the corresponding original board image. RX queue selection was observed. The table gives verified payload per direction in Gbit/s. The mean includes the tail. P05 and the minimum use 359 complete 10 s windows. CPU percentages use one logical core as 100%.

| Model | Seconds | Verified TB | Mean | P05 | Minimum | CPU | Host / FPGA retransmits | Host out of order |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| XTCP-10G-STD | 3595.002 | 4.2566 | 9.4722 | 9.4638 | 9.4546 | 112.62% | 0 / 0 | 2 |
| XTCP-10G-BRAM | 3595.001 | 4.1171 | 9.1619 | 8.8231 | 8.7709 | 109.13% | 0 / 0 | 2 |

Each condition has one long observation. Other hosts can behave differently. The validation archive keeps the two extra runs under `queue-hours/`. From the extracted validation root run `python3 -I -B recompute.py` with Python 3.10 or later. The SDK includes a bilingual Linux guide in `docs/Linux.md`.

新增两场 10G 回显仅指定主机测试流的发送队列。两场各有两个乱序段，均未观察到两端重传。原始四场和新增两场独立列出。物理口尝试自动配置地址与乱序计数的时间重合，仍需对照实验才能判断原因。请按实际网卡和驱动核对队列，保留管理链路及原有配置。

[Host setup and figures](docs/Linux.md) · [主机配置](docs/Linux.md#linux-专用数据口设置)

## Migration from 1.0.0

Release 2.0.0 places the IP, board designs and tools at the repository root. Remove the old `sdk/` path prefix.

新版 IP、参考工程与工具直接放在仓库根目录。更新旧工程引用时，去掉原来的 `sdk/` 路径前缀。

Choose the product by name and regenerate each instance. Set the same `MODEL` in the application and endpoint. Keep any 1.0.0 project that you need to reproduce in its own directory.

| Previous selection | New product | Public setting | Integration work |
|---|---|---|---|
| XTCP-10G, PROFILE 0 | XTCP-10G-STD | MODEL 0 | Retain the 64-bit interface and check all identity parameters |
| Additional 10G option | XTCP-10G-BRAM | MODEL 1 | Use a 17-bit RX byte address and size, with a 128 KiB example ring |
| XTCP-25G, PROFILE 1 | XTCP-25G-STD | MODEL 2 | Select 25G explicitly. Set host MTU to 1500, use a 19-bit RX ring and reopen TCP |
| XTCP-25G-Jumbo, PROFILE 2 | XTCP-25G-STD | MODEL 2 | Use an end-to-end MTU of 9000 for Jumbo. Check MSS after reconnecting |

**The numeric value 1 has changed meaning.** A 1.0.0 project that selected PROFILE 1 must use MODEL 2 for 25G. PROFILE is an internal implementation field in 2.0.0. Both 10G products report 0 in the demo profile register. See [the product map](xtcp.json) for compilation order and per-board sources.

### 中文迁移提示

旧版 25G 的 PROFILE 1 不能直接写入新版 MODEL。新版 MODEL 1 表示 XTCP-10G-BRAM。两种 25G 工作条件统一选择 MODEL 2。修改 MTU 后重新建连，核对实际 MSS。10G 两款的发送存储都是 256 KiB，接收环的字节地址分别为 18 位和 17 位。两个预制 10G 镜像共用地址，不能在同一网段直接同时使用。自定义地址需要在自己的设计里设置参数并生成相应硬件。

## Resources in the original routed RDX051 designs

![Resource use by model and scope](docs/figures/resources.svg)

| Product | Hierarchy | LUT | FF | RAMB36 | RAMB18 | BRAM36 equivalents | URAM | DSP |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| XTCP-10G-STD | Endpoint | 11,685 | 6,556 | 80 | 2 | 81 | 4 | 0 |
| | Application | 736 | 1,057 | 64 | 0 | 64 | 0 | 0 |
| | Board total | 14,662 | 11,183 | 144 | 2 | 145 | 4 | 0 |
| XTCP-10G-BRAM | Endpoint | 13,184 | 6,880 | 81 | 0 | 81 | 0 | 0 |
| | Application | 718 | 1,030 | 32 | 0 | 32 | 0 | 0 |
| | Board total | 16,149 | 11,604 | 113 | 0 | 113 | 0 | 0 |
| XTCP-25G-STD | Endpoint | 33,288 | 15,814 | 172 | 4 | 174 | 32 | 0 |
| | Application | 820 | 1,401 | 128 | 0 | 128 | 0 | 0 |
| | Board total | 36,323 | 20,781 | 300 | 4 | 302 | 32 | 0 |

Endpoint refers to the routed `tcp` instance. Application includes the demo RX ring. Board total includes both, plus PHY, monitoring and surrounding logic. LUT totals include distributed RAM and shift-register LUTs. Each pair of RAMB18 contributes one BRAM36 equivalent. The BRAM variant removes the four UltraRAM blocks used by the standard 10G design. Both endpoint instances have 81 BRAM36 equivalents. The 32-block difference between board totals comes from the example receive ring.

## Timing and review notes

Original Vivado 2025.2 routed design on `xcku5p-ffvb676-2-i`. All times below are in ns. The last two columns count findings reported by the routed DRC and methodology checks. They refer to different report types.

| Product | Setup WNS | Hold WHS | Pulse WPWS | DRC | Methodology |
|---|---:|---:|---:|---:|---:|
| XTCP-10G-STD | +0.530 | +0.012 | +0.455 | 6 | 59 |
| XTCP-10G-BRAM | +0.216 | +0.011 | +0.455 | 4 | 41 |
| XTCP-25G-STD | +0.010 | +0.013 | +0.400 | 4 | 86 |

Review LUT equation and unrouted-load warnings, memory configuration and timing, asynchronous reset drivers, CDC classification and references to derived clocks. The original reports include PDCN-1569, RTSTAT-10, LUTAR-1, SYNTH-6, TIMING-9 and TIMING-28. The standard 10G design also reports REQP-1773. The original 25G setup margin is 10 ps. Recheck all constraints and reports for any change to part, clocking, source, debug logic or placement.

资源表分为协议端点、示例应用和板级总量三种口径。板级总量包含前两项。表中的时序和告警来自产生随附位流的原设计。套件封装与接口检查没有重新运行物理实现。时钟、器件、调试探针或布局变化都可能改变结果，尤其要核查 25G 的建立时间余量和跨时钟域约束。

## Artifacts and limits

The SDK uses [Apache-2.0](LICENSE) for original work and preserves [third-party notices](THIRD_PARTY.md). The hardware archive includes a model-specific identity file, BIT and LTX for each of the three products. Match images by SHA-256. A shared probe-file digest alone cannot distinguish these images. Verification of packaged IP, wire simulations and measurements of the original images have separate scopes. See the validation archive for the measured conditions, data and independent calculations.
