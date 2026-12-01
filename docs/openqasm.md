# 用 OpenQASM 3.0 交换线路

从其他工具导出 `.qasm` 文件后，`read_qasm(path)` 可以直接读取文件，`parse_qasm(source)` 可以读取字符串。两者都返回 `OpenQASMProgram`。以下示例在 MOSSim 上运行 Bell 线路，再导出给其他模拟器。

```julia
using MOSSQuantum, Random

program = parse_qasm("""
    OPENQASM 3.0;
    include "stdgates.inc";
    qubit[2] q;
    bit[2] c;
    h q[0];
    cx q[0], q[1];
    c = measure q;
    """)

result = execute(program; shots=1024, rng=MersenneTwister(7))
histogram = classical_counts(result, Symbol.(["c[1]", "c[0]"]))
@assert sum(values(histogram)) == 1024
@assert Set(keys(histogram)) == Set(["00", "11"])

write_qasm("bell.qasm", program)
restored = read_qasm("bell.qasm")
```

`simulate(program)` 执行一次并返回末态、测量记录和经典寄存器。`execute(program; shots=N)` 默认返回 `ShotResult`，可用 `classical_register(result)` 读取逐次执行的经典寄存器，或用 `classical_counts(result, keys)` 按指定键顺序统计经典位。`result.counts` 统计的是末态量子位，因此测量后复位可能让两种统计得到不同结果。仅需末态计数和尝试、接受次数时，可传 `result=:counts`。

单独声明的 `bit flag;` 使用键 `:flag`，数组元素使用 `Symbol("c[0]")` 等键。程序入口默认将经典位置零。

`program.circuit` 是原生 `QCircuit`。`nqubits(program)` 包含未使用的量子位。量子寄存器按声明顺序排列，首个寄存器的第 0 位对应 Julia 的位置 1。可以向 `simulate(program, state)` 或 `execute(program, state; shots=N)` 传入相同位宽的初态，指令支持范围取决于后端。

例如，加载 `MOSSStabilizer` 后，`execute(restored, StabilizerState(2); shots=128)` 就能在稳定子后端执行上面的 Bell 线路。

如果想试用其他工具实际生成的文件，可读取[随附的 Qiskit 四量子位线路](../examples/openqasm/entangle.qasm)。其中有一个自定义双量子位门和一个空闲量子位。

同一个 `bell.qasm` 可以在安装了 OpenQASM 3 导入器的 Qiskit 环境中执行。

```python
from qiskit import qasm3
from qiskit.providers.basic_provider import BasicSimulator

bell = qasm3.load("bell.qasm")
counts = BasicSimulator().run(bell, shots=256, seed_simulator=39).result().get_counts()
assert set(counts) == {"00", "11"}
```

## 从原生线路导出

```julia
circuit = QCircuit([HGate(1), CNOTGate(1, 2)])
source = write_qasm(circuit; nqubits=3)  # 第三个量子位空闲
write_qasm("circuit.qasm", circuit; nqubits=3)
```

省略 `nqubits` 时，导出器采用线路中出现的最大位置。`read_qasm(io)` 和 `write_qasm(io, program)` 也接受 Julia 的 IO 流。原生线路中的标量测量键应为合法的 OpenQASM 标识符。用 `write_qasm(program)` 导出导入过的程序可以保留原有寄存器名称、数组宽度和读出键。

## 兼容范围

| 类别 | 当前可交换的内容 |
| --- | --- |
| 寄存器 | 全局声明的 `qubit`、`qubit[n]`、`bit`、`bit[n]`，十进制常量索引，整寄存器门广播 |
| 标准门 | 引入 `stdgates.inc` 后可用 `id x y z h s sdg t tdg sx rx ry rz p cx cy cz cp crx cry crz ch swap ccx cswap cu` |
| 门定义 | 内置 `U`、`gphase`、含角度形参的 `gate`、对已定义门的调用及 `inv @`。角度可用十进制数、科学记数法、`pi`、`tau`、`euler`、括号和四则运算 |
| 测量与反馈 | 单次或整寄存器测量，赋值及 `->` 写法，中途测量，`reset`，单比特条件及寄存器整数等值比较，嵌套 `if/else` |
| 导出语义 | 导出器展开自定义门，将受支持的数值门写为具体角度。OpenQASM 测量保留坍缩后的量子位。若原生 `QMeasure` 开启了自动复位，则导出器另写一条 `reset` |

实现以理想门级模拟为目标。`barrier` 校验操作数后按空操作处理，重新导出会省略它。循环、运行时输入、通用经典运算、寄存器切片、`ctrl @` / `negctrl @` / `pow @` 修饰符、外部包含文件、定时指令和脉冲校准目前会报错。受控门可使用表中的标准门名。原生的后选择、一般噪声通道和任意多量子位矩阵也超出当前导出范围。

内置 `U(θ, φ, λ)` 采用 3.0 发布版的整体相位约定。只比较测量概率时，该相位对单独施加的门没有影响。[OpenQASM 3.0 门定义](https://openqasm.com/versions/3.0/language/gates.html)
