"""
    ShotResult

Result of `execute`. `shots` is the number of attempted circuit executions.
`accepted` has one entry per attempt; `measurements` records every attempt,
including the first failed post-selection. Rows of `samples` correspond to
`findall(accepted)`, and columns follow `qubits`. `counts` contains accepted
terminal outcomes only, so its total is `count(accepted)`, not necessarily `shots`.
No final state is retained for each shot.
"""
struct ShotResult
    shots::Int
    qubits::Vector{Int}
    samples::Matrix{Int}
    counts::Dict{String,Int}
    measurements::Vector{Vector{MeasurementRecord}}
    accepted::BitVector
    classical::Vector{ClassicalRegister}
end
ShotResult(shots,qubits,samples,counts,records,accepted) =
    ShotResult(shots,qubits,samples,counts,records,accepted,ClassicalRegister[classical_register(r) for r in records])

function _execution_shots(shots::Integer)
    shots isa Bool && throw(ArgumentError("shots must be a nonnegative integer, not Bool"))
    0 <= shots <= typemax(Int) || throw(ArgumentError("shots must fit a nonnegative Int"))
    return Int(shots)
end

# Shot execution implements post-selection as an actual measurement followed by
# rejection. The single-trajectory simulate API keeps its conditional semantics.
function _shot_validation_circuit(circuit::QCircuit, state, chosen_backend)
    operations = AbstractInstruction[]
    for instruction in circuit
        if instruction isa QCircuit
            push!(operations, _shot_validation_circuit(instruction, state, chosen_backend))
        elseif instruction isa Conditional
            append!(operations,_shot_validation_circuit(instruction.then_branch,state,chosen_backend).operations)
            append!(operations,_shot_validation_circuit(instruction.else_branch,state,chosen_backend).operations)
        elseif instruction isa QSelect
            push!(operations, QMeasure(instruction.position; auto_reset=false))
        else
            instruction isa QMeasure && !instruction.keep &&
                throw(UnsupportedOperation(chosen_backend, instruction, state, :apply))
            push!(operations, instruction)
        end
    end
    return QCircuit(operations)
end

_shot_deterministic(instruction::AbstractInstruction) = instruction isa Union{Gate,QuantumMap,Delay}
_shot_deterministic(circuit::QCircuit) = all(_shot_deterministic, circuit)
_has_postselection(instruction::AbstractInstruction) = instruction isa QSelect
_has_postselection(circuit::QCircuit) = any(_has_postselection, circuit)
_has_postselection(x::Conditional) = _has_postselection(x.then_branch) || _has_postselection(x.else_branch)

function _check_shot_execution(circuit::QCircuit, state::AbstractQuantumState, chosen_backend, qubits;
                               classical=nothing, mode::Symbol=:execute, method=DensityMatrixEvolution())
    validate_backend_execution(chosen_backend, circuit, state, method; mode)
    _validate_classical_flow(circuit,_initial_classical(classical))
    indices = _readout_qubits(state, qubits)
    validate_positions(circuit, nqubits(state))
    checked = _shot_validation_circuit(circuit, state, chosen_backend)
    supports(chosen_backend, checked, state) ||
        throw(UnsupportedOperation(chosen_backend, circuit, state, :apply))
    # Validate even for zero shots, without requiring every backend to construct
    # the requested marginal distribution merely to check the input state.
    validate_terminal_sampling(chosen_backend, state, indices)
    return indices
end

function _shot_distribution(state, chosen_backend, indices)
    distribution = probabilities(chosen_backend, state; qubits=indices)
    distribution isa AbstractVector{<:Real} ||
        throw(ArgumentError("terminal probabilities must be a real vector"))
    Base.require_one_based_indexing(distribution)
    length(distribution) == _state_dimension(length(indices)) ||
        throw(DimensionMismatch("terminal probabilities must match the selected qubits"))
    return distribution
end

"""
    validate_terminal_sampling(backend, state, qubits)

Validate terminal sampling without consuming randomness or changing the state.
Backends may specialize this independently of the sampler. The compatibility
fallback validates the requested marginal with `probabilities`.
"""
function validate_terminal_sampling(backend::AbstractBackend, state::AbstractQuantumState, qubits)
    probabilities(backend, state; qubits=qubits)
    return nothing
end

function validate_terminal_sampling(backend::CPUBackend, state::_DenseCPUState, qubits)
    _readout_qubits(state, qubits)
    probabilities(backend, state; qubits=())
    return nothing
end

"""
    prepare_terminal_sampling(backend, state, qubits)

Create a reusable terminal sampler for a normalized state and validated qubits.
The sampler must not mutate the state. Extensions may return their own sampler
type and implement `draw_terminal_samples`. The fallback uses probabilities.
"""
struct _ProbabilityTerminalSampler{T}
    cumulative::T
    last_positive::Int
    nqubits::Int
end
function _ProbabilityTerminalSampler(distribution, nqubits)
    cumulative, last_positive = _sampling_cdf(distribution)
    return _ProbabilityTerminalSampler(cumulative, last_positive, nqubits)
end

function prepare_terminal_sampling(backend::AbstractBackend, state::AbstractQuantumState, qubits)
    return _ProbabilityTerminalSampler(_shot_distribution(state, backend, qubits), length(qubits))
end

"""
    draw_terminal_samples(rng, sampler, shots)

Return a `shots × length(qubits)` matrix of computational-basis bits in the
requested qubit order. Drawing does not change the source state. Backends
implement this for sampler objects returned by `prepare_terminal_sampling`.
"""
function draw_terminal_samples(rng::Random.AbstractRNG, sampler::_ProbabilityTerminalSampler, shots::Integer)
    return _draw_terminal_samples!(Matrix{Int}(undef, shots, sampler.nqubits), rng, sampler)
end

_draw_terminal_samples!(output, rng, sampler::_ProbabilityTerminalSampler) =
    _draw_cumulative_samples!(output, rng, sampler.cumulative, sampler.last_positive)

function _count_terminal_samples(rng, sampler::_ProbabilityTerminalSampler, shots)
    cumulative = sampler.cumulative
    total = last(cumulative)
    outcomes = Dict{Int,Int}()
    for _ in 1:shots
        basis = _draw_basis_index(rng, cumulative, sampler.last_positive, total)
        outcomes[basis] = get(outcomes, basis, 0) + 1
    end
    return _format_readout_histogram(outcomes, sampler.nqubits)
end

function _checked_terminal_samples(rng, sampler, shots, nqubits)
    return _validate_terminal_draws(draw_terminal_samples(rng, sampler, shots), shots, nqubits)
end

function _validate_terminal_draws(draws, shots, nqubits)
    draws isa AbstractMatrix{<:Integer} || throw(ArgumentError("terminal samples must be an integer matrix"))
    Base.require_one_based_indexing(draws)
    size(draws) == (shots, nqubits) || throw(DimensionMismatch("terminal samples must have shots × qubits shape"))
    all(x -> x == 0 || x == 1, draws) || throw(ArgumentError("terminal samples must contain only zero or one"))
    return draws
end

# Backends that preserve their validated state invariants may specialize this
# hook for states evolved by the shot executor after input preflight.
_prepare_validated_terminal_sampling(backend, state, indices) =
    prepare_terminal_sampling(backend, state, indices)

# A deterministic executor may draw several chunks from this same prepared state.
_prepare_repeated_terminal_sampling(backend, state, indices) =
    _prepare_validated_terminal_sampling(backend, state, indices)

function _shot_samples(rng, state, chosen_backend, shots, indices; validated=false)
    sampler = validated ? _prepare_validated_terminal_sampling(chosen_backend, state, indices) :
        prepare_terminal_sampling(chosen_backend, state, indices)
    return _checked_terminal_samples(rng, sampler, shots, length(indices))
end

# Only the executor-owned scratch can be consumed by terminal measurement.
# Ordinary samplers also serve callers that retain their state after drawing.
_draw_workspace_shot!(rng, backend, state, indices) =
    draw_terminal_samples(rng, _prepare_validated_terminal_sampling(backend, state, indices), 1)

function _dynamic_shot_samples(rng, state, backend, indices, workspace)
    if state === workspace
        draws = _draw_workspace_shot!(rng, backend, state, indices)
        return _validate_terminal_draws(draws, 1, length(indices))
    end
    return _shot_samples(rng, state, backend, 1, indices; validated=true)
end

function _shot_record(position, outcome, probability, kind)
    outcome isa Integer && outcome in (0, 1) ||
        throw(ArgumentError("measurement outcomes must be zero or one"))
    probability isa Real && isfinite(probability) ||
        throw(ArgumentError("measurement probabilities must be finite real values"))
    tolerance = _probability_tolerance(typeof(probability))
    0 <= probability <= 1 + tolerance ||
        throw(DomainError(probability, "measurement probabilities must lie between zero and one"))
    return MeasurementRecord(position, Int(outcome), clamp(Float64(probability), 0, 1), kind)
end

function _execute_shot!(operations, state, chosen_backend, rng, records, register_size)
    for instruction in operations
        if instruction isa QCircuit
            state, accepted = _execute_shot!(instruction, state, chosen_backend, rng, records, register_size)
            accepted || return state, false
        elseif instruction isa Union{QMeasure,QSelect}
            reset = instruction isa QMeasure && instruction.auto_reset
            outcome, probability = measure!(chosen_backend, state, instruction.position;
                                             auto_reset=reset, rng=rng)
            kind = instruction isa QSelect ? :postselection : :measurement
            push!(records, _shot_record(instruction.position, outcome, probability, kind))
            instruction isa QSelect && outcome != instruction.state && return state, false
        else
            state = _execution_apply!(chosen_backend, instruction, state)
        end
        state isa AbstractQuantumState ||
            throw(ArgumentError("shot execution must return an AbstractQuantumState"))
        nqubits(state) == register_size ||
            throw(DimensionMismatch("shot execution must preserve the register size"))
    end
    return state, true
end

function _flatten_shot_circuit!(operations, circuit::QCircuit)
    for instruction in circuit
        if instruction isa QCircuit
            _flatten_shot_circuit!(operations, instruction)
        else
            push!(operations, instruction)
        end
    end
    return operations
end

_uses_builtin_shot_state(instruction) = false
_uses_builtin_shot_state(instruction::Union{Gate,QuantumMap,QMeasure,QSelect}) =
    parentmodule(typeof(instruction)) === QuantumCircuits
_uses_builtin_shot_state(instruction::QuantumCircuits.AdjointQuantumGate) =
    _uses_builtin_shot_state(instruction.parent)
_uses_builtin_shot_state(::Delay) = true

# Backends can opt in with a predicate for instructions that preserve the
# register size and do not retain the working state. A prefix may return a
# different state type; the shot workspace is copied from that result.
_shot_reuse_filter(backend, state, method) = nothing
_shot_workspace_safe(reusable, instruction) = reusable(instruction)

function _prepare_shot_prefix(operations, initial, backend, reusable, trajectory::Bool=false)
    first_dynamic = findfirst(operations) do instruction
        !(instruction isa AbstractInstruction && _shot_deterministic(instruction) && reusable(instruction))
    end
    start = isnothing(first_dynamic) ? length(operations) + 1 : first_dynamic
    start == 1 && return operations, initial

    # Trajectories start with complex storage even when the supplied state is real.
    state = trajectory ? StateVector{_trajectory_element_type(eltype(initial))}(initial; copy=true) : copy(initial)
    for index in 1:start-1
        state = _execution_apply!(backend, operations[index], state)
    end
    return view(operations, start:length(operations)), state
end

_reset_shot_state(initial, ::Nothing) = copy(initial)
function _reset_shot_state(initial, scratch)
    copyto!(storage(scratch), storage(initial))
    return scratch
end

"""
    execute(circuit, initial_state; shots, qubits=1:nqubits(initial_state), rng, backend)

Run a circuit for a fixed number of attempted shots without modifying its input.
Each shot replays intermediate measurements from a fresh state. `QSelect` is a
physical measurement and rejection: failed attempts consume a shot and contribute
no terminal sample. This differs from `simulate`'s forced conditional selection.
Measurement auto-reset behavior is taken from each `QMeasure` instruction.

For deterministic gate/Kraus circuits, evolve once and sample the final
distribution. Compatible backends can reuse a deterministic prefix across shots.
For batches, return one `ShotResult` per member, with the full
`shots` budget for each member and a shared RNG consumed in member order.
Set `fusion=true` on a floating-point CPU StateVector to prepare static gate blocks once per call.
`max_qubits` limits their width (1–5, default 2).
This API has no automatic differentiation contract.
"""
function execute(circuit::QCircuit, initial_state::AbstractQuantumState;
                 shots::Integer, qubits=1:nqubits(initial_state),
                 rng::Random.AbstractRNG=Random.default_rng(), backend=MOSSQuantum.backend(initial_state),
                 noise_model=nothing, readout=ReadoutError[], method=DensityMatrixEvolution(),
                 result::Symbol=:full, parallel::Bool=false, chunk_size::Integer=256, classical=nothing, fusion::Bool=false, max_qubits::Int=2)
    QuantumCircuits._require_bound_parameters(circuit)
    _check_execution_fusion(backend, initial_state, fusion, max_qubits)
    chunk_size > 0 && !(chunk_size isa Bool) || throw(ArgumentError("chunk_size must be positive"))
    if _has_classical(circuit) || !isnothing(classical) || !isnothing(noise_model) || readout isa ReadoutError || !isempty(readout) ||
       !(method isa DensityMatrixEvolution) || result !== :full || parallel
        return _execute_noisy(circuit,initial_state; shots,qubits,rng,backend,noise_model,
                              readout,method,result,parallel,chunk_size,classical,fusion,max_qubits)
    end
    count_shots = _execution_shots(shots)
    indices = _check_shot_execution(circuit, initial_state, backend, qubits)
    _noise_preflight!(Any[],circuit,initial_state,backend,method)
    records = [MeasurementRecord[] for _ in 1:count_shots]
    accepted = falses(count_shots)
    if count_shots == 0
        output = Matrix{Int}(undef, 0, length(indices))
        return ShotResult(0, indices, output, Dict{String,Int}(), records, accepted)
    end
    fusion && (circuit = _fuse_execution(circuit, max_qubits))
    if _shot_deterministic(circuit)
        final_state = simulate(circuit, initial_state; backend, rng).state
        nqubits(final_state) == nqubits(initial_state) ||
            throw(DimensionMismatch("shot execution must preserve the register size"))
        output = _shot_samples(rng, final_state, backend, count_shots, indices; validated=true)
        fill!(accepted, true)
    else
        output = Matrix{Int}(undef, count_shots, length(indices))
        operations, start_state, scratch = circuit, initial_state, nothing
        reusable = count_shots > 1 ? _shot_reuse_filter(backend, initial_state, method) : nothing
        if !isnothing(reusable)
            flat = _flatten_shot_circuit!(AbstractInstruction[], circuit)
            operations, start_state = _prepare_shot_prefix(flat, initial_state, backend, reusable)
            # Extensions can retain their input state, so give them a fresh copy per shot.
            all(op -> _shot_workspace_safe(reusable, op), operations) && (scratch = copy(start_state))
        end
        row = 0
        for shot in 1:count_shots
            state, kept = _execute_shot!(operations, _reset_shot_state(start_state, scratch), backend, rng,
                                         records[shot], nqubits(initial_state))
            accepted[shot] = kept
            if kept
                row += 1
                output[row, :] .= vec(_dynamic_shot_samples(rng, state, backend, indices, scratch))
            end
        end
        row < count_shots && (output = output[1:row, :])
    end
    return ShotResult(count_shots, indices, output, _sample_counts(output), records, accepted)
end

_shot_member(state::BatchStateVector, member::Int) = StateVector(state, member)
_shot_member(state::BatchDensityMatrix, member::Int) = DensityMatrix(state, member)

function execute(circuit::QCircuit, initial_state::Union{BatchStateVector,BatchDensityMatrix};
                 shots::Integer, qubits=1:nqubits(initial_state),
                 rng::Random.AbstractRNG=Random.default_rng(), backend=MOSSQuantum.backend(initial_state),
                 noise_model=nothing, readout=ReadoutError[], method=DensityMatrixEvolution(),
                 result::Symbol=:full, parallel::Bool=false, chunk_size::Integer=256, classical=nothing, fusion::Bool=false, max_qubits::Int=2)
    QuantumCircuits._require_bound_parameters(circuit)
    _check_execution_fusion(backend, initial_state, fusion, max_qubits)
    _execution_shots(shots)
    result in (:full,:counts) || throw(ArgumentError("result must be :full or :counts"))
    chunk_size > 0 && !(chunk_size isa Bool) || throw(ArgumentError("chunk_size must be positive"))
    parallel && !(method isa KrausTrajectory) && throw(ArgumentError("parallel requires KrausTrajectory"))
    circuit,errors = _noise_configuration(circuit,noise_model,readout)
    indices = _readout_qubits(initial_state,qubits)
    _check_noise_execution(circuit,initial_state,backend,method,indices,errors;classical=classical)
    R = result === :full ? ShotResult : CountsResult
    return R[execute(circuit,_shot_member(initial_state,member); shots=shots,qubits=indices,
        rng=rng,backend=backend,readout=errors,method=method,result=result,parallel=parallel,
        chunk_size=chunk_size,classical=classical) for member in 1:batch_size(initial_state)]
end

"""Circuit-level samples; a batch returns a vector of accepted-shot matrices."""
function sample(rng::Random.AbstractRNG, circuit::Union{QCircuit,NoisyCircuit}, state::AbstractQuantumState,
                shots::Integer; kwargs...)
    result = execute(circuit, state; shots=shots, rng=rng, kwargs...)
    (result isa CountsResult || result isa Vector{CountsResult}) && throw(ArgumentError("sample requires result=:full"))
    return result isa ShotResult ? result.samples : [item.samples for item in result]
end
sample(circuit::Union{QCircuit,NoisyCircuit}, state::AbstractQuantumState, shots::Integer;
       rng::Random.AbstractRNG=Random.default_rng(), kwargs...) = sample(rng, circuit, state, shots; kwargs...)

"""Circuit-level counts; failed post-selections are excluded from the histogram."""
function counts(rng::Random.AbstractRNG, circuit::Union{QCircuit,NoisyCircuit}, state::AbstractQuantumState,
                shots::Integer; kwargs...)
    result = execute(circuit, state; shots=shots, rng=rng, kwargs...)
    return result isa Union{ShotResult,CountsResult} ? result.counts : [item.counts for item in result]
end
counts(circuit::Union{QCircuit,NoisyCircuit}, state::AbstractQuantumState, shots::Integer;
       rng::Random.AbstractRNG=Random.default_rng(), kwargs...) = counts(rng, circuit, state, shots; kwargs...)
