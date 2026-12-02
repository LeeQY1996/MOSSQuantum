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
