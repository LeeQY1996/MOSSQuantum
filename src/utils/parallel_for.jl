const MIN_SIZE = 1024
const _CPU_DENSE_GATE_MIN_WORK = 256
const _CPU_SWAP_MIN_WORK = 16384
const _CPU_PHASE_MIN_WORK = 32768
const _CPU_PARALLEL_ACTIVE = :MOSSQuantum_cpu_parallel_active

function _parallel_task_count(total_itr::Int, n_threads::Int, min_work::Int, max_tasks::Int)
    total_itr >= 0 || throw(ArgumentError("iteration count must be nonnegative"))
    n_threads > 0 && min_work > 0 && max_tasks > 0 ||
        throw(ArgumentError("thread budget, minimum work and task limit must be positive"))
    return max(1, min(n_threads, Threads.nthreads(), max_tasks, div(total_itr, min_work)))
end

function _cpu_partition_count(total_itr, n_threads, min_work, max_tasks)
    tasks = _parallel_task_count(total_itr, n_threads, min_work, max_tasks)
    if tasks > 1 && get(task_local_storage(), _CPU_PARALLEL_ACTIVE, false) === true
        return 1
    end
    return tasks
end

_partition_boundary(total_itr, tasks, partition) = Int(div(widemul(total_itr, partition), tasks))

function _run_cpu_partition(f::F, total_itr, tasks, partition, args...) where {F}
    # This function runs in a fresh worker task, so the marker needs no reset.
    task_local_storage(_CPU_PARALLEL_ACTIVE, true)
    first = _partition_boundary(total_itr, tasks, partition)
    last = _partition_boundary(total_itr, tasks, partition + 1) - 1
    return f(first, last, args...)
end

"""
    Run zero-based inclusive partitions, keeping at least min_work iterations
    per task. Nested calls inside a CPU partition use the caller's task.
"""
function parallel_run(total_itr::Int, n_threads::Int, f::F, args...;
                      min_work::Int=MIN_SIZE, max_tasks::Int=n_threads) where {F}
    tasks = _cpu_partition_count(total_itr, n_threads, min_work, max_tasks)
    if tasks == 1
        return f(0, total_itr-1, args...)
    end
    # @threads creates a full pool of tasks even when fewer partitions have work.
    @sync for partition in 0:tasks-1
        Threads.@spawn _run_cpu_partition(f, total_itr, tasks, partition, args...)
    end
    return nothing
end

"""
    Sum zero-based inclusive partitions in partition order. Reductions inside
    a CPU partition run in the caller's task.
"""
function parallel_sum(::Type{T}, total_itr::Int, n_threads::Int, f::F, args...) where {T<:Number,F}
    # Small reductions run inline. Above that cutoff, denser partitions can
    # use more of the thread budget while keeping a lower bound on their work.
    min_work = total_itr < 2MIN_SIZE ? MIN_SIZE : MIN_SIZE ÷ 2
    tasks = _cpu_partition_count(total_itr, n_threads, min_work, n_threads)
    if tasks == 1
        return f(0, total_itr - 1, args...)
    end
    partials = Vector{T}(undef, tasks)
    @sync for partition in 0:tasks-1
        Threads.@spawn partials[partition + 1] = _run_cpu_partition(f, total_itr, tasks, partition, args...)
    end
    return foldl(+, partials; init=zero(T))
end
