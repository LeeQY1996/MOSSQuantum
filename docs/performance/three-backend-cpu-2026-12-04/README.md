# MOSSQuantum、MindQuantum 和 Qulacs 的 CPU 基准

2026-12-04 在同一台 Intel Xeon Platinum 8457C 上重新测量三个后端。使用双精度稠密状态向量和相同的未融合线路。8 线程下，Qulacs 在 17 比特 QCBM 上中位耗时最低。MOSSQuantum 在 20 比特 QCBM、20 比特开链和 25 比特 QCBM 前缀上中位耗时最低。

## 执行耗时

每格为中位数和样本范围，单位为毫秒。MOSSQuantum 在 1 线程下执行默认 `apply!`，在 8 线程下启用 `reuse_gate_workers=true`。MindQuantum 使用 `mqvector` 的 `apply_circuit`，Qulacs 使用 `QuantumState` 的 `update_quantum_state`。

| 线程 | 线路 | 门数 | MOSSQuantum | MindQuantum | Qulacs |
| ---: | --- | ---: | ---: | ---: | ---: |
| 8 | 17 比特 QCBM | 697 | 9.640 [9.484–23.675] | 18.429 [17.630–51.617] | **8.975** [8.898–9.758] |
| 8 | 20 比特 QCBM | 820 | **68.916** [66.877–81.969] | 149.928 [145.650–154.561] | 73.860 [72.576–112.623] |
| 8 | 20 比特开链 | 390 | **31.285** [30.156–31.762] | 67.363 [65.579–71.390] | 34.927 [33.756–40.097] |
| 8 | 25 比特 QCBM 前缀 | 75 | **556.171** [543.275–564.823] | 655.075 [652.579–714.758] | 618.621 [614.298–621.737] |
| 1 | 17 比特 QCBM | 697 | **48.186** [47.339–48.674] | 110.002 [109.318–110.830] | 50.075 [49.709–51.902] |
| 1 | 20 比特 QCBM | 820 | **520.539** [518.428–568.058] | 1,032.809 [1,025.148–1,045.787] | 552.868 [552.033–558.014] |
| 1 | 20 比特开链 | 390 | **230.604** [230.148–233.378] | 446.351 [444.089–451.418] | 246.988 [246.719–248.252] |
| 1 | 25 比特 QCBM 前缀 | 75 | **3,094.773** [3,051.829–3,141.915] | 3,939.938 [3,929.483–4,045.383] | 3,116.162 [3,077.373–3,208.006] |

17 和 20 比特线路每轮预热 2 次、计时 5 次，并合并 3 轮的 15 个正式样本。25 比特前缀为独立补测，每种配置预热 1 次、计时 3 次。范围取最小值和最大值，汇总保留全部样本。 [17 和 20 比特原始样本](main-samples.json) · [17 和 20 比特汇总](main-summary.csv) · [25 比特原始样本](prefix25-samples.json) · [25 比特汇总](prefix25-summary.csv)

下表用 1 线程中位耗时除以 8 线程中位耗时。MOSSQuantum 的倍率同时包含线程数变化和启用 worker 复用的影响。

| 线路 | MOSSQuantum | MindQuantum | Qulacs |
| --- | ---: | ---: | ---: |
| 17 比特 QCBM | 5.00× | 5.97× | 5.58× |
| 20 比特 QCBM | 7.55× | 6.89× | 7.49× |
| 20 比特开链 | 7.37× | 6.63× | 7.07× |
| 25 比特 QCBM 前缀 | 5.56× | 6.01× | 5.04× |

8 线程的 17 比特 QCBM 在不同轮次出现波动。MOSSQuantum 的三轮中位数分别为 19.494、9.568 和 9.637 ms，MindQuantum 的三轮中位数分别为 18.432、18.355 和 45.689 ms。25 比特单线程下 MOSSQuantum 与 Qulacs 的样本范围重叠。

## 线路和计时边界

- 完整 QCBM 包含首个旋转块、10 轮环形 CNOT、中间旋转块和尾部旋转块。17 比特配置含 187 个 RX、340 个 RZ 和 170 个 CNOT。20 比特配置含 220 个 RX、400 个 RZ 和 200 个 CNOT。
- 20 比特开链深度为 10。每层先逐位施加一个 RX、RY 或 RZ，再施加 19 个相邻 CNOT。
- 25 比特前缀取 QCBM 的首个旋转块与首轮环形 CNOT，各含 25 个 RX、RZ 和 CNOT。状态向量为 512 MiB。
- 三个后端读取同一门序和同一归一化稠密初态文件。相同规模的线路共用初态。Qulacs 的旋转角在构造时取反以匹配旋转约定。原始 JSON 保存每条线路与每个初态的 SHA-256。
- 计时覆盖公开线路执行调用。JIT 预热、门与线路构造、初态设置或复制、绑核、全态读回和校验均在计时之外。MindQuantum 在 17 和 20 比特试验中以原生 `set_qs` 恢复初态，在 25 比特试验中先以原生 `set_qs` 加载，再在每次计时前复制该模拟器。两个入口都校验了读回初态与输入逐位一致。
- 8 线程的 MOSSQuantum 在符合条件的线路中重用同一组 worker 并保留逐门同步。三个后端的公开入口都接收相同的原始门序。

## 硬件、执行顺序和校验

主测试使用插槽与 NUMA 节点 0，单线程固定在逻辑 CPU `12`，八线程固定在 `12,29,31,35,46,102,103,137`。25 比特补测使用插槽与 NUMA 节点 1，单线程固定在 `51`，八线程固定在 `51,54,60,75,88,146,158,183`。每组使用不同的物理核。两个插槽规格相同，每物理核有 2 MiB L2，每插槽有 97.5 MiB L3。原始 JSON 保存逻辑 CPU、插槽、物理核、NUMA 节点和 SMT 同胞的对应关系。

每个后端在独立进程内执行，三个后端串行运行。17 和 20 比特测试在每种线程配置下轮换顺序。第一轮为 MOSSQuantum → MindQuantum → Qulacs，第二轮为 MindQuantum → Qulacs → MOSSQuantum，第三轮为 Qulacs → MOSSQuantum → MindQuantum。25 比特补测在 1 线程采用第一轮顺序，在 8 线程采用 Qulacs → MindQuantum → MOSSQuantum。

Julia 的 BLAS 固定为 1 线程。MindQuantum 和 Qulacs 使用 OpenMP，并校验线程的 CPU 亲和性。25 比特补测中，MindQuantum 八个绑定核心各记录了 198–202 个计时区间 CPU tick。两套 Python 环境使用 NumPy 2.2.6。

每轮分别把 MOSSQuantum 和 MindQuantum 的最终全态与 Qulacs 比较，共 40 次比较，容差为相对 L2 误差 `1e-10`。20 次 MOSSQuantum 对照的最大误差为 `2.09e-15`，20 次 MindQuantum 对照的误差均为 0。

| 后端 | 版本与指纹 |
| --- | --- |
| MOSSQuantum | 0.1.2，Julia 1.13.3，源码 SHA-256 `00bdf34e1b85efb5d0edaf87076d584daf6f73a829bc75eed799f796546ce6a4` |
| MindQuantum | 0.12.0，CPU `_mq_vector` SHA-256 `9b23370ef48f99b83611258aac993ba12157b0b2b4141c54a4e32e3fc3c5621e` |
| Qulacs | 0.6.14，CPU/OpenMP 构建，`qulacs_core` SHA-256 `67ea46c0f7f0a925443028fe67694a3f03b0b87b0c439b1b3b0dd87967aa215f` |

Julia Manifest SHA-256 为 `5a855f524faed54453e954561b8b1c4a615562e457ac608b134872652e072f11`。原始文件同时保留了计时脚本的 SHA-256，其中 MOSSQuantum 源码入口记录为仓库相对路径。

## 复跑

在 MOSSQuantum 仓库根目录使用已解析的 Julia 基准环境。设置 `QULACS_PYTHON` 为安装了 NumPy 和 Qulacs 的 Python 解释器，`MINDQUANTUM_PYTHON` 为安装了 MindQuantum 的解释器。下方逻辑 CPU 编号对应本次机器，换机时选用目标 NUMA 节点内不同的物理核。 [基准环境](../../../benchmark/README.md) · [三方驱动](benchmark-source/run.py)

```bash
report=docs/performance/three-backend-cpu-2026-12-04
"$QULACS_PYTHON" "$report/benchmark-source/run.py" /tmp/moss-three-backends-main.json \
  --qulacs-python "$QULACS_PYTHON" --mindquantum-python "$MINDQUANTUM_PYTHON" \
  --julia-project benchmark --cpus 12,29,31,35,46,102,103,137 --threads 1 8 \
  --cases qcbm17 qcbm20 chain20 --rounds 3 --warmups 2 --samples 5

"$QULACS_PYTHON" "$report/benchmark-source/run.py" /tmp/moss-three-backends-prefix25.json \
  --qulacs-python "$QULACS_PYTHON" --mindquantum-python "$MINDQUANTUM_PYTHON" \
  --julia-project benchmark --cpus 51,54,60,75,88,146,158,183 --threads 1 8 \
  --cases qcbm25-prefix --rounds 1 --warmups 1 --samples 3
```
