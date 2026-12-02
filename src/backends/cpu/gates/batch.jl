function apply_serial!(x::Gate, batch::BatchStateVector)
    positions = ordered_positions(x)
    mat = ordered_mat(x)
    data = storage(batch)
    bs = batch_size(batch)

    # Simple loop over batch, applying gate to each state
    for i in 1:bs
        state_vec = view(data, :, i)
        _apply_gate_batch_column!(positions, mat, state_vec)
    end
    return batch
end

"""
    apply_threaded!(x::Gate, batch::BatchStateVector)
Apply gate to batch of states with threading optimization.
Decision logic: if batch size is small, use threading within each state (existing threaded algorithm).
If batch size is large, thread over batch.
"""
function apply_threaded!(x::Gate, batch::BatchStateVector)
    positions = ordered_positions(x)
    mat = ordered_mat(x)
    dimension = 1 << length(positions)
    size(mat) == (dimension, dimension) ||
        throw(DimensionMismatch("ordered gate matrix dimensions must match its qubit count"))
    data = storage(batch)
    bs = batch_size(batch)
    state_size = size(data, 1)

    if isempty(positions)
        data .*= _zero_qubit_matrix_value(mat)
        return batch
    end

    if bs == 1
        apply_threaded!(x, view(data, :, 1))
    elseif bs <= 4 && state_size >= 32
        for column in 1:bs
            _apply_gate_threaded2!(positions, mat, view(data, :, column))
        end
    else
        _run_batch_columns!(data, bs) do column
            _apply_gate_batch_column!(positions, mat, view(data, :, column))
        end
    end
    return batch
end

# The serial kernels cover up to four qubits. Five-qubit gates require the
# general dispatcher, including when parallelism is over batch columns.
function _apply_gate_batch_column!(positions, mat, state_vec)
    if length(positions) == 5
        _apply_gate_threaded2!(positions, mat, state_vec)
    else
        _apply_gate_2!(positions, mat, state_vec)
    end
end

function _run_batch_columns!(f::F, data, bs::Int) where {F}
    # A scalar one-qubit kernel handles 16 amplitudes per scheduling iteration.
    max_tasks = bs <= 4 ? 1 : max(1, min(bs, div(length(data), 16 * MIN_SIZE)))
    function run(first, last)
        for column in first:last
            f(column + 1)
        end
    end
    parallel_run(bs, Threads.nthreads(), run; min_work=1, max_tasks=max_tasks)
    return data
end
