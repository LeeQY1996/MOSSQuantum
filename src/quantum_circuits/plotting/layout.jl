# 高级布局算法
# 提供多种电路布局选项
# 类型已在父模块QuantumCircuitsPlotting中导入

"""
    compute_compact_layout(circuit::QCircuit) -> Dict{Tuple{Int,Int}, Any}

计算紧凑布局，尽可能减少电路深度。

# 算法
1. 按指令顺序保留量子位上的依赖关系
2. 将可并行的指令放在同一时间步，避免连接线重叠
3. 将测量、后选择与经典条件作为全局顺序屏障

# 参数
- `circuit::QCircuit`: 量子电路

# 返回
- `Dict{Tuple{Int,Int}, Any}`: 门位置网格
"""
compute_compact_layout(circuit::QCircuit) = last(_compute_layout(circuit))

"""
    compute_sequential_layout(circuit::QCircuit) -> Dict

按执行顺序逐个放置指令，每个指令占一列。
"""
compute_sequential_layout(circuit::QCircuit) = last(_compute_layout(circuit; sequential=true))
