# RDX051 V1.1A

**Kintex UltraScale+ XCKU5P** · **2 × QSFP28** · **PCIe x8**

[![RDX051 component side with the KU5P, dual QSFP28 cages and USB connector · RDX051 正面](photos/rdx051-v1.1a-top.jpg)](photos/rdx051-v1.1a-top.jpg?raw=true)

**Component side · 板卡正面**　[3968 × 1665](photos/rdx051-v1.1a-top.jpg?raw=true)

All three XTCP designs use one lane of **QSFP1 (port A)**, the cage closest to the USB connector. In this view, QSFP1 is above QSFP2. The KU5P is visible to the right of the cages.

三种 XTCP 参考设计均使用 **QSFP1（A 口）** 的一条通道。按上图方向，靠近 USB 接口的上方插口为 QSFP1，下方为 QSFP2。两个插口右侧是 KU5P。

## Reference designs · 参考设计

| Design · 工程 | Ethernet | IP MTU (B) | Application interface · 用户接口 |
|---|---:|---:|---|
| [XTCP-10G-STD](XTCP-10G-STD/) | 10 GbE | 1500 | 64 bit × 156.25 MHz |
| [XTCP-10G-BRAM](XTCP-10G-BRAM/) | 10 GbE | 1500 | 64 bit × 156.25 MHz |
| [XTCP-25G-STD](XTCP-25G-STD/) | 25 GbE | 1500 / 9000 | 128 bit × 195.3125 MHz |

**Before programming** · The reference designs require a **156.25 MHz GT reference clock**. Check the clock source on your board. The photographs show the layout. The XTCP bitstreams replace the card’s PCIe function while loaded.

**加载位流前**　请确认实物板的 GT 参考时钟为 **156.25 MHz**。照片用于识别器件和端口，时钟配置请以实际板卡为准。加载 XTCP 位流期间，板卡原有的 PCIe 功能不可用。

[Integration guide](../../INTEGRATION.md) · [中文集成手册](../../docs/集成手册.md) · [BIT / LTX](https://github.com/RFSoC47/XTCP/releases/tag/v2.0.0)

## Assembled card · 装配外观

[![RDX051 with the PCIe bracket, heatsink and fan · 安装挡板、散热器和风扇的 RDX051](photos/rdx051-v1.1a-assembled.jpg)](photos/rdx051-v1.1a-assembled.jpg?raw=true)

**PCIe bracket, heatsink and fan · PCIe 挡板、散热器与风扇**　[3171 × 2246](photos/rdx051-v1.1a-assembled.jpg?raw=true)

## Reverse side · 板卡背面

[![Reverse side of the RDX051, with the QSFP28 cages at right and the PCIe edge connector below · RDX051 背面](photos/rdx051-v1.1a-bottom.jpg)](photos/rdx051-v1.1a-bottom.jpg?raw=true)

**QSFP28 cages on the right · 图中右侧为两个 QSFP28 插口**　[3726 × 1580](photos/rdx051-v1.1a-bottom.jpg?raw=true)
