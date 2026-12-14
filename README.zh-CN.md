# XTCP 2.0.0 · FPGA TCP 端点

[English](README.md) · **简体中文**　｜　[集成手册](docs/集成手册.md) · [Linux 主机配置](docs/Linux.md#linux-专用数据口设置) · [Vivado IP](ip_repo) · [参考设计](boards/rdx051) · [下载](https://github.com/RFSoC47/XTCP/releases/tag/v2.0.0)

**XTCP（eXtreme TCP）** 面向高速数据采集与读出，在 FPGA 内实现单连接 TCP、IPv4、以太网 MAC 和基于 UDP 的 RBCP 寄存器访问。主机用标准 TCP 套接字收发数据。三种型号共用一套 IP，25G 标准帧和 Jumbo 共用一份位流。

## RDX051 实测吞吐量

**单条 TCP 连接，应用净荷，单位 Gbit/s。** 25G 使用 MTU 9000 时，FPGA 向主机发送的中位速率为 **24.665**，反向为 **24.245**。持续回显的每向均值为 **23.457**。

| 型号 | MTU / B | FPGA → 主机 | 主机 → FPGA | 持续回显 | TX 4 回显 |
|---|---:|---:|---:|---:|---:|
| XTCP-10G-STD | 1500 | 9.488 | 9.488 | 9.460 | 9.472 |
| XTCP-10G-BRAM | 1500 | 9.491 | 9.466 | 8.907 | 9.162 |
| XTCP-25G-STD | 1500 | 23.126 | 22.425 | 17.516 | — |
| XTCP-25G-STD | 9000 | 24.665 | 24.245 | 23.457 | — |

两个单向指标各取六次独立传输的中位数。持续回显列给出原始四场长测的每向均值，末列是另外两场指定主机发送队列 4 的结果。每场预算 3600 s，实际传输约 3595 s。横线表示未测该组合。

## 系统架构

![从应用收发、寄存器通路经 XTCP 到板上 PHY 和 Linux 主机](docs/figures/architecture.zh-CN.svg)

绿色通路把用户数据送到主机，蓝色通路将接收数据写入应用侧环形缓冲，紫色通路用于控制寄存器读写。三者共用板上物理链路。25G 的用户侧采用 128 位、195.3125 MHz 接口，经异步 FIFO 和位宽转换连接 64 位、390.625 MHz 的 XGMII。RDX051 的 GT 参考时钟为 156.25 MHz。

[协议顶层](ip_repo/xtcp/hdl/xtcp.v) · [示例应用](examples/xtcp_example_app.sv) · [仿真](sim/tb_xtcp.sv) · [主机程序](tools) · [资源用量](docs/figures/resources.svg) · [实测口径](docs/MEASUREMENTS.md)

## 选型

| MODEL | 产品 | IP MTU / B | 应用接口 | 示例接收环 / 发送存储 | 接收地址 |
|---:|---|---:|---|---|---:|
| 0 | XTCP-10G-STD | 1500 | 64 位，156.25 MHz | 256 / 256 KiB | 18 位 |
| 1 | XTCP-10G-BRAM | 1500 | 64 位，156.25 MHz | 128 / 256 KiB | 17 位 |
| 2 | XTCP-25G-STD | 1500、9000 | 128 位，195.3125 MHz | 512 / 1024 KiB | 19 位 |

**10G 如何取舍**　STD 留有更大的接收环。BRAM 的参考实现不占用 UltraRAM，适合片上 URAM 紧张的设计。接收环由应用提供，表列物理容量和 TCP 实际通告窗口有差别。

**25G 如何切换 MTU**　使用同一份 25G 位流，在主机与链路上设置 MTU 后重新建立 TCP 连接，核对 MSS。Jumbo 需要整个路径都允许相应的帧长。

## 三个入口

- **先看仿真**　进入解压根目录，用已配置 Vivado 2025.2 的终端执行下列命令。每次选择新的输出目录。第一条验证三种 IP 和 BD 实例，第二条执行 25G Jumbo 行为仿真。
- **移植到自己的板**　在 IP Repositories 登记 [ip_repo](ip_repo)，搜索 XTCP，根据板卡设置型号、本地 MAC、IPv4、TCP 端口与 RBCP 端口。也可以按 [rtl.f](rtl.f) 顺序直接读取 HDL。为目标器件提供 XGMII、收发器、时钟、复位及约束。
- **使用 RDX051 预制位流**　从独立附件 `XTCP-2.0.0-RDX051.zip` 选择一个型号，按同目录 `identity.json` 核对 KU5P、156.25 MHz 差分参考时钟、A 口、网络参数和文件哈希。两个 10G 预制镜像使用相同地址，须隔离测试。通用 IP 的默认地址另见手册。

```sh
vivado -mode batch -source tools/catalog_test.tcl -tclargs ../catalog_test
vivado -mode batch -source sim/run.tcl -tclargs ../wire25_jumbo 2 9000
```

## 持续回显与主机队列

每行是一条独立连接。主机逐字节核验返回内容。回显吞吐按每向计算一次，单位为 Gbit/s。P05 取 359 个完整 10 s 窗口从低到高的第 18 个。首页单向每次传输 4 GiB + 17 B，对应原始长测前后各三次。

| 型号 | MTU | 测试条件 | 核验量 TB | 均值 | P05 | 重传 主机 / FPGA |
|---|---:|---|---:|---:|---:|---:|
| XTCP-25G-STD | 9000 | 原始长测 | 10.5410 | 23.4571 | 22.4894 | 0 / 0 |
| XTCP-25G-STD | 1500 | 原始长测 | 7.8711 | 17.5157 | 12.1606 | 0 / 0 |
| XTCP-10G-STD | 1500 | 原始长测 | 4.2510 | 9.4598 | 9.4196 | 1,823 / 18,052 |
| XTCP-10G-BRAM | 1500 | 原始长测 | 4.0027 | 8.9072 | 8.3788 | 0 / 197,110 |
| XTCP-10G-STD | 1500 | TX 4 | 4.2566 | 9.4722 | 9.4638 | 0 / 0 |
| XTCP-10G-BRAM | 1500 | TX 4 | 4.1171 | 9.1619 | 8.8231 | 0 / 0 |

X710 的两场 TX 4 补测均未观察到主机或 FPGA 重传，各有 2 个主机乱序段。只指定发送队列。其他网卡或驱动可能有不同结果，请按[主机配置指南](docs/Linux.md#linux-专用数据口设置)先记录默认策略。

![X710 主机队列与连续回显](docs/figures/queues.svg)

## 下载和版本迁移

[源码与 IP](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-source.zip) · [RDX051 位流与探针](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-RDX051.zip) · [测试数据与复算脚本](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/XTCP-2.0.0-validation.zip) · [SHA-256](https://github.com/RFSoC47/XTCP/releases/download/v2.0.0/SHA256SUMS.txt)

解压验证包，在其根目录运行 `python3 -I -B recompute.py`。只依赖 Python 3.10 或更新版的标准库，使用本地记录复算。

**从 1.0.0 升级**　新版工程和工具直接在仓库根目录。移除旧路径中的 `sdk/` 前缀，将 `ip_repo/` 登记为 IP 仓库。原 25G 的 `PROFILE=1` 需要改为 `MODEL=2`。新版 `MODEL=1` 对应 10G BRAM。重新生成实例并核对应用侧型号，详见[迁移说明](RELEASE_NOTES.md)。

[1.0.0 发布页](https://github.com/RFSoC47/XTCP/releases/tag/v1.0.0)与[论文补充材料](https://github.com/RFSoC47/XTCP/releases/download/v1.0.0/XTCP-paper-supplement.zip)保留早期位流及论文实测记录。

## 适用范围

用于受控局域网内的单连接被动端点。控制服务可以改变应用状态，使用隔离网络。示例将 PHY 和应用逻辑放在 [RDX051 板级工程](boards/rdx051) 中。SDK 经过封装、展开、BD 和短行为仿真检查。实板数据按预制 BIT 的 SHA-256 及具体测试条件归档，本版没有从新版 SDK 重新实现这些位流。

自研部分 © 2026 Tao Xue，采用 [Apache-2.0](LICENSE)。保留 [NOTICE](NOTICE) 及 [第三方声明](THIRD_PARTY.md)。使用者的 Vivado 环境负责提供 AMD 相关组件。
