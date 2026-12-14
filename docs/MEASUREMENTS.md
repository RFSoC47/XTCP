# What the measurements cover

[Integration](../INTEGRATION.md) · [中文集成手册](集成手册.md) · [Original board resources](../RELEASE_NOTES.md)

## Conditions and units

The test target is a KU5P RDX051 using its 156.25 MHz GT reference and one optical lane on port A. Select a single, matching BIT/LTX pair. A 25G workstation NIC and a 10G workstation NIC provide the two host paths. Test each image with its listed MTU and a new connection. Record link speed, FEC if applicable, actual MSS, host and endpoint counters, and offload settings. The two 25G conditions share one image. Only compare host costs within a matched system and workload.

- **Application rate** uses transferred payload bytes × 8 divided by elapsed seconds. Gbit/s is decimal. GiB is 2³⁰ bytes and TB is 10¹² bytes. Link coding, Ethernet framing, headers and inter-frame gaps do not contribute application bytes.
- **Direction** is relative to the host command. `receive` is FPGA → host. `send` is host → FPGA. An echo returns the outgoing byte stream to the host. The reported echo rate uses one copy of the data. It is a per-direction figure.
- **Verification** compares the returned stream byte by byte on receive and echo. For a host-only send test, reconcile the number sent with the FPGA application RX count. Content assurance for that direction comes from echo measurements.
- **CPU** for short runs is process user plus system CPU seconds per GiB. CPU percentage during a continuous stream is 100 × process CPU seconds / elapsed seconds. Two busy threads can exceed 100%. Whole-machine active cores and IRQ-related cores refer to the host over the observation interval. Other applications can contribute to them. IRQ time is a component of host load.

## Short runs and continuous echo

1. Exercise small and unaligned lengths, repeated opens and closes, and lengths immediately around ring boundaries. Check the actual byte enables, read pointer and MSS when integrating RTL.
2. Measure each direction separately with 4 GiB + 17 bytes. Measure echo with 1 GiB + 17 bytes each way. Keep all three trials for each mode before and after the continuous run and report the medians separately.
3. Verify a fixed 16 GiB echo. Rehearse the timed termination with a 60 s budget. The continuous test has a 3600 s total budget on one connection. Allow five seconds at the end of either timed run for draining. Normal data generation therefore ends near 55 s or 3595 s. The measured interval ends when the last returned byte is verified and the sender has completed its acknowledgement checks. A completed transfer may finish before the time limit.
4. Generate data from the absolute byte offset and a fixed seed. For this test the seed is 432771. The following reference describes the pattern on the little-endian host. Each 64-bit word maps to eight consecutive bytes. Checking the absolute offset detects a duplicated or omitted block across multiple TCP sequence-number wraps.

```python
def expected_word(index, seed=432771):
    mask = (1 << 64) - 1
    z = index ^ seed
    z = ((z ^ (z >> 30)) * 0xbf58476d1ce4e5b9) & mask
    z = ((z ^ (z >> 27)) * 0x94d049bb133111eb) & mask
    return (z ^ (z >> 31)).to_bytes(8, "little")
```

5. Inspect cumulative host counters sampled about once per second using the monotonic clock. Use linear interpolation at exact multiples of 10 s from the start. For each complete interval use the smaller of the sent-byte and verified-byte increments. Convert to Gbit/s. Include the tail in the whole-run mean and exclude it from the complete-window distribution. At 359 complete windows, the nearest-rank P05 is the 18th value in ascending order. A percentile describes a distribution and gives no information about the ordering of low windows, so report the longest consecutive low interval separately.
6. Sample board counters about every ten seconds. Use modulo differences for each adjacent pair of 32-bit cumulative counters. For the 25G design each `cyc16` count represents 16 clocks at 195.3125 MHz. A continuously active counter wraps in approximately 351.844 s. Do not infer counter totals from just the initial and final values. Flag gaps, resets and ambiguous wrap counts. Session counts, 64-bit application byte counters and byte comparisons provide independent checks.

## Impairment and recovery

Run these experiments independently of continuous throughput. Pause host reads for 0.2, 1 and 5 s with a constrained socket receive buffer. Inspect the advertised window and verify completion after resuming reads. Apply one egress perturbation at a time on the isolated data path. Record the exact parameters, actual queue counters and TCP responses for both host sending and echo.

| Experiment | Configured condition |
|---|---|
| Delay | 100 or 300 μs |
| Reordering | 300 μs delay, 2% reordering, gap 8, 16 or 32 |
| Random loss | 0.01%, 0.1% or 0.3% |
| Duplication | 0.1% |

Use 128 MiB + 17 bytes per mode and case. For a loss trial with no observed queue drop, keep that observation and allow one separately identified repeat. A configured probability alone cannot establish that an event occurred. Queue drops under NIC offload cannot be interpreted as a count of individual wire segments. Keep recoverable retransmissions separate from physical errors and byte mismatches. Remove the test queue before running the clean-path checks.

## Additional X710 experiments

The original four continuous runs are retained. A separate set of 18 short 16 GiB transfers compared default TX selection with queues 4 and 6. Two further one-hour budgets covered queue 4 only, one for each 10G image. In each, the application stopped generating bytes about five seconds before the deadline to drain the stream. See [host configuration and plots](Linux.md) and the separate `queue-hours/` folder of the validation package. The replay script checks each image digest against the original record and uses relative monotonic timestamps.

两场补测各自与同型号的原场比较。18 场短测另列。只设置发送队列，保留物理口原有自动配置。两个型号各有一个固定 TX 4 长测样本。请结合[主机配置与统计口径](Linux.md)解读。

## 中文读数说明

四个工作条件采用同一组数据记录原则。每场保留实际长度、计时、主机进程和整机负载、两端重传、物理错误、字节核对及恢复状态。单向和回显分别测试。回显只报每向速率。计时场的最后 5 秒为排空预算，因此一小时测试一般会在约 3595 秒结束。未满十秒的尾段计入全程均值。

十秒窗按单调时间上的累计字节数插值，发送增量和核验增量取较小者。P05 取升序第 `ceil(0.05 × 窗口数)` 个值。连续低速时长要按原始时间顺序计算。主机进程 CPU 百分比以一个逻辑核为 100%，系统忙核数包含其他进程的开销。暂停、乱序、延时、丢包及重复在持续测试结束后单独施加。配置的丢包概率、实际队列丢弃、TCP 重传和数据错误分别记录。
