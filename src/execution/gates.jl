_cpu_execution_eltype(operation, ::Type{T}) where T =
	T <: Real && eltype(operation) <: Complex ? Complex{T} : T

function _cpu_apply!(x::Gate, state::StateVector)
	T = _cpu_execution_eltype(x, eltype(state))
	state = T === eltype(state) ? state : convert(StateVector{T}, state)
	apply_threaded!(x, storage(state))
	return state
end

function _cpu_apply!(x::Gate, state::DensityMatrix)
	T = _cpu_execution_eltype(x, eltype(state))
	state = T === eltype(state) ? state : convert(DensityMatrix{T}, state)
	_dm_apply_threaded!(x, state.data, nqubits(state))
	return state
end

const _CPUScheduledRotation = Union{RxGate,RyGate,RzGate}

_cpu_gate_job_supported(::AbstractInstruction) = false
_cpu_gate_job_supported(::CNOTGate) = true
_cpu_gate_job_supported(gate::_CPUScheduledRotation) =
    length(parameters(gate)) == 1 && isfinite(only(parameters(gate)))

_prepare_cpu_gate_job(gate::Union{RxGate,RyGate}, data) =
    _apply_rotation!(gate, data, _cpu_gate_job)
_prepare_cpu_gate_job(gate::RzGate, data) = _apply_rz!(gate, data, _cpu_gate_job)
_prepare_cpu_gate_job(gate::CNOTGate, data) = _apply_cnot!(data, positions(gate)..., _cpu_gate_job)

function _prepare_cpu_gate_jobs(circuit::QCircuit, data)
    jobs = _CPUGateJob[_prepare_cpu_gate_job(gate, data) for gate in circuit]
    workers = maximum(job -> job.partitions, jobs)
    # Each gate already synchronizes the whole team, even when some workers have no partition.
    for (index, job) in pairs(jobs)
        partitions = min(workers, job.iterations)
        if partitions > job.partitions
            jobs[index] = _CPUGateJob(job.iterations, partitions, job.kernel, job.args)
        end
    end
    return jobs
end

function _try_apply_cpu_gate_jobs!(circuit::QCircuit, state::StateVector)
    # Amortize task startup and leave nested parallel calls to the gate-level path.
    data = storage(state)
    data isa Union{Vector{ComplexF32},Vector{ComplexF64}} || return false
    length(data) >= 1 << 17 && length(circuit) >= 16 &&
        Threads.nthreads() > 1 && Threads.threadid() == 1 || return false
    get(task_local_storage(), _CPU_PARALLEL_ACTIVE, false) === true && return false
    # Reuse the same kernel preparation as the individual built-in gate methods.
    all(_cpu_gate_job_supported, circuit) || return false
    _default_cpu_gate_dispatch(state) || return false
    jobs = _prepare_cpu_gate_jobs(circuit, data)
    return _run_cpu_gate_jobs!(jobs)
end

function _cpu_apply!(circuit::QCircuit, state::Union{StateVector, DensityMatrix};
                     rng::Random.AbstractRNG=Random.default_rng())
    # Retain public instruction hooks after the circuit's CPU storage preflight.
    for operation in circuit
        if operation isa QMeasure
            apply!(operation, state; rng=rng)
        elseif operation isa QSelect
            apply!(operation, state)
        elseif operation isa QCircuit
            state = apply!(operation, state; rng=rng)
        else
            state = apply!(operation, state)
        end
    end
    return state
end

Base.:*(circuit::QCircuit, state::Union{StateVector, DensityMatrix}) = _apply_circuit_copy(circuit, state)
