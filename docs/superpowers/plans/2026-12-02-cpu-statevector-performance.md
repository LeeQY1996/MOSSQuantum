# MOSSQuantum CPU 状态向量优化计划

**目标**　在公开 `apply!` 路径上降低双精度纯态线路耗时，优先改善 20 比特、8 线程的扩展效率及单线程旋转门吞吐。

**设计**　先交付可独立验证的 `RZ` 对角内核。随后用每条线路一组任务的原型验证多线程收益，通过正确性、稳定性和性能验收后，将它接入符合条件的 CPU 线路。其余线路沿用当前逐门执行器。调度只使用 Julia 1.10 可用的 Base 原语。

**依据**　20 比特 QCBM 中，MOSS 和未融合 Qulacs 从 1 到 8 线程分别加速 2.59 倍和 8.26 倍。已绑核的消融使用相同门内核，逐门派发为 508 ms，复用任务组的中位数为 156 ms，复用组范围 150–445 ms。单线程 `RZ` 子线路为 644 vs 271 ms。[CPU 基准](../../../../MOSSGPU/validation/qulacs-comparison-2026-12-02/cpu.md) · [差距诊断](../../../../MOSSGPU/validation/qulacs-comparison-2026-12-02/cpu-diagnosis.md)

## 任务 1　冻结基线

- [ ] 从本轮 MOSSQuantum `9090f36` 和 Qulacs `v0.6.14` 建立可复跑的基线。复用现有 QCBM 与 MOSS 开链的精确角度和门序，在独立 Julia 环境指向基线或候选源码。使用同一 NUMA 节点的 1、4、8 个物理核，BLAS 保持 1 线程。[基准驱动](../../../../MOSSGPU/validation/qulacs-comparison-2026-12-02/benchmark.py)
- [ ] 开发期间用 20 比特 QCBM、开链深度 10 和 20 做快速 A/B。验收加入 4、10、15 比特小态及 25 比特大态。每个窗口轮换基线与候选的执行顺序，记录预热后的原始样本、耗时和分配。报告中位数和最慢样本，收益须在两个测量窗口重现。25 比特至少做 3 次正式计时，其余至少 7 次。

## 任务 2　交付 RZ 专用内核

- [ ] 在 `src/backends/cpu/gates/specific/phase_gate.jl` 增加 `apply_threaded!(gate::RzGate, data::Vector{Complex{T}}) where {T<:Union{Float32,Float64}}`。从现有门矩阵取两个对角相位并转换到状态元素类型。按目标位对振幅原地乘相位，低位按相邻对处理，高位按连续块处理。单核和多核共用计算内核，多核沿用 `parallel_run`。
- [ ] 在 `test/unit/gate_operations.jl` 用 `apply_serial!` 对照完整振幅。覆盖 `ComplexF32` 和 `ComplexF64`、首位和最高位、正负角和零角、稠密输入和 `RZ` 后接其他门的线路。用逐振幅检查保留全局相位。验证公开入口的返回对象、元素类型及实数状态的现有提升规则。
- [ ] 先比较 `RZ` 子线路，再比较完整 QCBM。以 20 比特单线程 QCBM 中位耗时下降 **10%** 为阶段目标，同时核对 8 线程和小态结果。通用状态存储和其他类型按现有分派执行。

## 任务 3　验证可用于库调用的任务复用

- [ ] 在 `src/backends/cpu/gates/threaded_short_range.jl`、`specific/phase_gate.jl` 和 `specific/cz_gate.jl` 提取可复用的分区计算入口及每门参数。直接执行与任务组调用同一份计算代码。首版覆盖 `RX`、`RY`、`RZ`、CNOT，以覆盖两套基准。
- [ ] 在 `src/backends/cpu/gates/circuit_team.jl` 实现私有 `_run_cpu_circuit_team!(jobs, workers::Int)`，由 `src/MOSSQuantum.jl` 加载。每次调用只启动一组 `@spawn` 任务，每个任务负责一个固定编号的分区。用各门 `_cpu_partition_count` 的最小值作为任务数上界，复用 `_partition_boundary` 计算范围。在线路入口准备门矩阵、相位及位掩码。用带轮次计数的 `Threads.Condition` 屏障同步每个门。分区和任务的对应关系贯穿整条线路，物理线程归属由 Julia 调度器管理。[Julia 任务迁移](https://docs.julialang.org/en/v1/manual/multi-threading/#man-task-migration) · [Julia 条件变量](https://docs.julialang.org/en/v1/base/parallel/#Base.Threads.Condition)
- [ ] 首个工作任务出错时记录异常并唤醒等待者。等待者结束当前任务，全部任务退出后向调用者传播异常。在 `test/unit/cpu_gate_team.jl` 验证跨分区门序依赖、完整态等价、从 `Threads.@spawn` 调用、两个独立状态并发执行，以及注入异常后任务收尾。并发与失败测试用带超时的独立进程执行。
- [ ] 从私有入口对照任务 2 的逐门版本，比较 4/8 线程和小态、25 比特大态。首版使用协作式等待，诊断中采用的绑核和忙等留在实验驱动内。进入默认路径的拟定门槛是 **20 比特 QCBM、8 线程的中位耗时再降至少 20%**，且两窗口的最慢样本均改善。达不到门槛时保留已验收的 `RZ`，根据任务分配、线程分派和屏障数据决定是否继续迭代。[Julia `:static` 的调用约束](https://docs.julialang.org/en/v1/base/multi-threading/#Base.Threads.@threads)

## 任务 4　集成与完整验收

- [ ] 在 `src/api/backend_protocols.jl` 的 `CPUBackend` 线路重载完成预检后，对 `StateVector` 调用私有 `_try_cpu_gate_team!(circuit::QCircuit, state::StateVector)::Bool`。首版选择密集 `Vector{ComplexF64}` 及完全由上述四种内置门组成的扁平线路。按任务 3 的 A/B 数据选择线程、状态规模和线路长度的启用区间。执行完成返回原状态对象，不适用时在修改状态前走现有路径。
- [ ] 核对单线程、短线路、嵌套或外层已并行的调用、自定义门、测量、噪声和其他存储的分派。测试预检失败时状态保持原样，工作任务失败时调用返回前所有写入已结束。GPU、密度矩阵、批处理和用户扩展使用现有执行入口。
- [ ] 用 Julia 1.10 和 1.13 跑相关回归，再在常用版本跑完整 `Pkg.test`。对照全状态相对 L2 误差在 `ComplexF64` 上低于 `1e-10`，在 `ComplexF32` 上低于 `1e-5`。小态、单线程和 25 比特控制组的中位数回退超过 5% 时复测确认，确认回退的配置沿用逐门路径。
- [ ] 用相同计时边界重跑对 Qulacs 未融合版的比较。若单线程余差仍集中在 `RX`／`RY`，下一阶段再验证门专用公式和向量化。将最终阈值和各阶段独立收益写进 CPU 性能报告。

完整回归从 MOSSim 根目录运行，相关测试覆盖 1 和 8 线程。

```bash
julia --startup-file=no --project=MOSSQuantum -e 'using Pkg; Pkg.test(; julia_args=["--threads=1"])'
julia --startup-file=no --project=MOSSQuantum -e 'using Pkg; Pkg.test(; julia_args=["--threads=8"])'
```

验收百分比是基于当前测量拟定的判断线。默认启用范围由生产候选的 A/B 数据决定。
