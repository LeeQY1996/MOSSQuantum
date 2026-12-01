# MOSSQuantum API 与函数文档

本目录覆盖 `MOSSQuantum` 顶层、`MOSSQuantum.Utilities` 和 `MOSSQuantum.Optimization` 的公开接口，以及 `MOSSQuantum.QuantumCircuits` 的可选绘图接口。稠密模拟使用内置 `CPUBackend`。CUDA、MPS 和稳定子模拟通过配套包接入，具体能力参见[后端能力表](backend-capabilities.md)及各包文档。

| 分类 | 内容 |
| --- | --- |
| [状态、编码与线性代数](api/states.md) | 四种稠密容器、存储所有权、编码、随机状态、距离、熵、偏迹 |
| [门、电路、通道与算符](api/gates.md) | `QCircuit`、门与自定义矩阵、Kraus 通道及 Pauli 算符代数 |
| [线路绘图](api/gates.md#线路绘图) | `QuantumCircuits.plot`、布局及图片导出 |
| [OpenQASM 3.0](openqasm.md) | `parse_qasm`、`read_qasm`、`write_qasm`、执行与经典读出 |
| [参数系统](api/parameters.md) | 活动参数、共享映射、符号表达式、编译、初值 |
| [执行与实验](api/execution.md) | `simulate`、`execute`、`estimate`、经典反馈、噪声、CPU 门融合、扫参与预算 |
| [梯度与优化](api/differentiation.md) | 精确与有限采样目标、替换梯度、SPSA、有限-shot 优化 |
| [Utilities](api/utilities.md) | 自旋 Hamiltonian、基态、时间演化、Trotter 和变分电路 |
| [完整逐项参考](api/reference.md) | 主包顶层、`Utilities` 和 `Optimization` 的导出条目、方法签名、源码位置与原生帮助 |

## 快速示例

```julia
using MOSSQuantum, Random
circuit = QCircuit([HGate(1), CNOTGate(1, 2)])
initial = StateVector(2)
state = simulate(circuit, initial; fusion=true).state
@assert probabilities(state) ≈ [0.5, 0.0, 0.0, 0.5]

program = parse_qasm(write_qasm(circuit))
result = execute(program; shots=1000, result=:counts, rng=MersenneTwister(42))
@assert result.accepted == 1000
@assert Set(keys(result.counts)) == Set(["00", "11"])
```

关键约定：量子位 1 为最低有效位；批次最后一轴为样本；`apply!` 可能返回更换表示的状态；密度矩阵按迹归一化；保真度采用平方 Uhlmann 定义；默认 `amplitude` 带缩放，读原始振幅使用 `scaling=1`。细节见[数值与所有权约定](conventions.md)。

## 维护与验证

主题页给出调用方式、参数、返回值、所有权和能力边界。逐项参考通过 `docs/generate_api_reference.jl` 从实际加载的包和导出清单重建：

```bash
julia --project=/path/to/environment docs/generate_api_reference.jl
```

该环境须将当前 checkout 作为 `MOSSQuantum` 依赖。文档构建不需要 GPU、PySCF 或 AD 框架；运行相关示例时才需要对应可选依赖。

返回[项目首页](../README.md)。
