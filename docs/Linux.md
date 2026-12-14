# Linux host setup for an isolated XTCP data link

[中文说明](#linux-专用数据口设置) · [Board and host commands](../INTEGRATION.md) · [Measurement methods](MEASUREMENTS.md)

Start with the default queue policy. Verify the physical link and data integrity before tuning throughput. The optional queue experiment below applies only to a dedicated, directly connected Ethernet port. Keep management traffic on a separate interface. Do not run it on a shared port, a management link or an interface with existing traffic-control policy.

## 1. Establish the baseline

Use the prebuilt 10G image at 192.168.10.11 with a host at 192.168.10.20/24 and MTU 1500. For the 25G image use 192.168.10.13, match FEC and select MTU 1500 or 9000 end to end. Start a new TCP connection after changing the MTU. For custom builds, use the actual board parameters. The example assumes the host address is already configured. On a private macvlan, run host and route commands in its network namespace. Inspect physical queues on the parent in the original namespace.

```sh
# Set DEV to the dedicated physical interface before reading counters.
: "${DEV:?Set DEV to the physical data port}"
ip -br link show dev "$DEV"
ip -br address show dev "$DEV"
ethtool "$DEV"
ethtool -i "$DEV"
ethtool -l "$DEV"
ethtool -S "$DEV"
tc -s qdisc show dev "$DEV"
tc filter show dev "$DEV" ingress
tc filter show dev "$DEV" egress
```

Some drivers omit queue statistics. Save the available counters before and after each run. Check the route in the client namespace with `ip route get 192.168.10.11 from 192.168.10.20`. Use [the probe and echo commands](../INTEGRATION.md) first. Stop on unexpected routing, physical errors, link changes or byte mismatches. For IPv4 with 20-byte IP and TCP headers the nominal MSS is 1460 or 8960 bytes for the two MTUs. Options may reduce the effective segment payload.

## 2. Compare the same connection type

Compile the supplied short-transfer client as described in the integration guide. Run from the SDK root. Choose available CPU IDs and an unused source port. The example uses receiver CPU 4, sender CPU 6 and source port 41113. Save each measurement to a new file. The following is a **short echo**. It does not recreate the separate timed, absolute-position byte checker used for the long runs.

```sh
XTCP_RECEIVER_CPU=4 XTCP_SENDER_CPU=6 XTCP_CLIENT_PORT=41113 \
  python3 tools/xtcp_measure.py echo 192.168.10.11 --bind 192.168.10.20 \
  --binary ../xtcp_perf --output ../echo-auto.json --bytes 1073741841
```

Keep the model, firmware, link, CPU affinity, payload length and MTU fixed. Allow the previous connection to close and the source port to become available. Compare `tcpi_total_retrans` and `tcpi_rcv_ooopack` with FPGA retransmissions and physical CRC/FCS counters. A reordered segment can arrive before any retransmission. A retransmission counter by itself does not locate the cause.

## 3. Optional per-flow TX queue experiment

The X710 experiment used a software-only egress rule on the physical port. Check that TX queue 4 exists. Different NICs and CPU layouts may favor a different queue. Selecting a TX queue does not pin an interrupt, choose a CPU or directly configure the receive queue.

The following steps require administrative privileges on the **dedicated test port**. Use the actual source MAC of the data interface, including a macvlan if present. Set `HOST_MAC` manually after verifying it. The destination MAC, port and addresses below match the prebuilt 10G endpoint. Confirm all fields before changing anything. Record the original qdisc and filters. Stop if any ingress, clsact or filtering policy already exists. Leave the root qdisc and its children intact.

```sh
# Perform these checks before adding a temporary clsact.
: "${DEV:?Specify the dedicated parent interface}"
: "${HOST_MAC:?Specify the client data MAC}"
test -d "/sys/class/net/$DEV/queues/tx-4" && sudo tc qdisc add dev "$DEV" clsact
```

Proceed only if the preceding command created a new clsact successfully. If it failed, leave all existing objects alone.

```sh
sudo tc filter add dev "$DEV" egress protocol ip pref 3513 flower skip_hw \
  src_mac "$HOST_MAC" dst_mac 02:51:00:03:00:11 \
  ip_proto tcp src_ip 192.168.10.20/32 dst_ip 192.168.10.11/32 \
  src_port 41113 dst_port 24 action skbedit queue_mapping 4 pass
sudo tc -s filter show dev "$DEV" egress
```

Confirm the exact match and `queue_mapping 4` before starting a second echo with output `../echo-tx4.json`. Check the filter hit count again after the run and compare per-queue packet deltas. Always clean up after success, interruption or failure. Remove the filter below only if this session installed it and the current entry still matches. If filter creation failed, skip filter deletion. If another user added a policy, stop and arrange cleanup with the owner.

```sh
sudo tc filter del dev "$DEV" egress protocol ip pref 3513 flower
tc filter show dev "$DEV" ingress
tc filter show dev "$DEV" egress
```

Only when both lists are empty and this session created the clsact, remove that temporary object and verify the original configuration.

```sh
sudo tc qdisc del dev "$DEV" clsact
tc -s qdisc show dev "$DEV"
```

## 4. Interpret the measurements

| 10G image | TX selection | Mean Gbit/s | Minimum 10 s | Host / FPGA retransmissions | Host out-of-order segments |
|---|---|---:|---:|---:|---:|
| STD | Automatic | 9.4598 | 8.5158 | 1,823 / 18,052 | 258,294 |
| STD | TX 4 | 9.4722 | 9.4546 | 0 / 0 | 2 |
| BRAM | Automatic | 8.9072 | 8.1340 | 0 / 197,110 | 34,258,423 |
| BRAM | TX 4 | 9.1619 | 8.7709 | 0 / 0 | 2 |

Each row is a separate 3,600 s budget, with about 3,595 s of actual transfer. Rates are verified application payload **per direction**. On this X710, more than 99.9999% of the packets counted in each direction used queue 4 during the two fixed-queue runs. Only the TX queue was specified. No board changes were made between queue policies for a given product. The measurements do not establish that every NIC will behave the same way.

![Automatic versus fixed TX queue](figures/queues.svg)

## 5. Check recurring changes on a dedicated port

If NetworkManager is present, inspect the parent port in the original namespace. A static address in an isolated namespace can coexist with automatic configuration on its physical parent.

```sh
nmcli -f DEVICE,TYPE,STATE,CONNECTION device status
journalctl -b -u NetworkManager.service -o short-monotonic --no-pager | grep -F "($DEV)"
```

Compare with TCP sampling on the same host and boot. On the test host, groups of four DHCPv4 attempts lasted about 180 s, followed by gaps of about 300 s. Each of the four out-of-order increments in the two fixed-queue runs shared a roughly one-second interval with a new IP configuration attempt. The BRAM stream averaged 8.860 Gbit/s during the attempt groups and 9.355 Gbit/s between them, excluding windows spanning a boundary. A controlled change to NetworkManager was not tested. A timing match cannot establish the cause or the order of individual packets. Keep the management connection and its configuration unchanged. Discuss the addressing policy of a dedicated data port with its owner.

![Host configuration events and timed echo](figures/host-timing.svg)

## Linux 专用数据口设置

**先记录默认状态，再决定是否固定发送队列。** 只对隔离的实验端口进行操作。请勿在管理口、共享网口或已有流量控制策略的接口上执行上述修改命令。队列编号 4 是这台 X710 上的实测选择，移植时先看可用队列数、负载和实际吞吐。

1. **看物理链路。** 按[中文集成手册](集成手册.md)检查速率、FEC、MTU、板端地址和控制寄存器。预制 10G 位流使用 192.168.10.11，25G 使用 192.168.10.13。保证全路径 MTU 一致，修改后重建 TCP 连接。按第 1 节保存测试前后的物理口及队列计数。若使用 macvlan，在客户程序所在命名空间检查路由，在父接口所在命名空间查网卡。
2. **先跑默认策略。** 按第 2 节从 SDK 根目录运行短回显。示例指定收发线程分别在 CPU 4 和 6，固定客户端源端口 41113。运行前确认这些 CPU 可用，端口空闲，输出文件不存在。短测工具与连续实测使用的时限校验程序不同。不要把短测结果当作小时结果。
3. **只给本条连接指定 TX 队列。** 按第 3 节分步操作。DEV 是独占的物理父接口，HOST_MAC 是实际数据接口的源 MAC。源和目的 MAC、IPv4、TCP 端口必须与数据流一致。已有 clsact 或 ingress 时停止。新建成功后才加规则，先核对命中，再看前后收发队列包数增量。固定发送队列与线程绑核是两个独立操作。
4. **结束时恢复现场。** 成功、失败或中断后都要核对归属。只删除自己创建且内容仍然相同的过滤项。确认 ingress 和 egress 都空且 clsact 为本次新建后才清理它，核对原队列配置。不要替换根队列或删除他人的策略。
5. **区分乱序、重传与错误。** 两个固定 TX 4 的长测均未观察到双端重传，各有两个乱序段。先检查内容、物理误码和丢弃，再对照 TCP 和队列计数。第 5 节的只读命令可用于观察物理口反复自动获取地址的现象。图中两条曲线使用不同的纵轴范围，竖线表示采样区间。时间重合只提供排查线索。

The separate validation archive includes the measurement tables, relative time series and replay code in `queue-hours/`.

### References

[Linux queue selection](https://docs.kernel.org/networking/tc-queue-filters.html) · [Linux networking scaling](https://docs.kernel.org/networking/scaling.html) · [tc flower](https://man7.org/linux/man-pages/man8/tc-flower.8.html) · [tc skbedit](https://man7.org/linux/man-pages/man8/tc-skbedit.8.html) · [NetworkManager CLI](https://networkmanager.dev/docs/api/latest/nmcli.html)
