"""
	apply!(x::QMeasure, qstate)
"""
function _cpu_apply!(x::QMeasure, qstate::Union{StateVector, DensityMatrix}; rng::Random.AbstractRNG=Random.default_rng())
	x.keep || error("only keep mode is implemented.")
	_check_measurement_position(x.position, nqubits(qstate))
	data = storage(qstate)
	istate, probability, weight = _local_measure(data, x.position, rng)
	_collapse_measurement!(data, x.position, istate - 1, weight, x.auto_reset)
	return istate-1, probability
end


"""
	measure!(qstate::StateVector, pos::Int; auto_reset::Bool=true)
Measure the i-th qubit of the quantum state, and return a 2-tuple including the measurement outcome, \n 
and the probability with which we get the outcome. The quantum state is updated inplace. \n 
If auto_reset=true,the measured qubit is reset to 0, otherwise it will be the same as the measurement outcome.
"""
measure!(qstate::Union{StateVector, DensityMatrix}, pos::Int; auto_reset::Bool=true, rng::Random.AbstractRNG=Random.default_rng()) = measure!(backend(qstate), qstate, pos; auto_reset=auto_reset, rng=rng)


function _cpu_apply(s::QMeasure, qstater::StateVector; rng::Random.AbstractRNG=Random.default_rng())
	_check_measurement_position(s.position, nqubits(qstater))
	istate, probability, weight = _local_measure(storage(qstater), s.position, rng)
	branch = _qubit_slice(qstater, s.position, istate-1)
	r = vec(copy(branch)) / _statevector_branch_norm(branch, weight)
	return StateVector(r, nqubits(qstater)-1), istate-1, probability
end

function _check_measurement_position(pos::Int, n::Int)
	1 <= pos <= n || throw(ArgumentError("qubit position must be between 1 and $n"))
	return nothing
end

# Keeping the axes before and after the selected qubit in place preserves the
# relative order of every remaining qubit, including when pos > 2.
function _qubit_slice(state::StateVector, pos::Int, outcome::Int)
	_check_measurement_position(pos, nqubits(state))
	tensor = reshape(storage(state), 2^(pos-1), 2, :)
	return view(tensor, :, outcome+1, :)
end

"""
	measure(qstate::StateVector, i::Int)
Measure the i-th qubit of the quantum state, and return a 3-tuple including the collapsed quantum state, \n 
the measurement outcome, and the probability with which we get the outcome.
The measured qubit is removed; the remaining qubits retain their relative order.
"""
measure(qstate::StateVector, pos::Int; rng::Random.AbstractRNG=Random.default_rng()) = apply(QMeasure(pos), qstate; rng=rng)

"""
    measure!(batch::BatchStateVector, position; auto_reset=true, rng=Random.default_rng())

Measure each batch column independently, preserving the register size. Return
`(outcomes, probabilities)` in column order. Each column is collapsed and,
when `auto_reset=true`, its measured qubit is reset to zero. An empty batch
returns empty vectors; `position` must still name an existing qubit.
"""
measure!(batch::BatchStateVector, position::Int; auto_reset::Bool=true,
         rng::Random.AbstractRNG=Random.default_rng()) =
    measure!(backend(batch), batch, position; auto_reset=auto_reset, rng=rng)

function _cpu_apply!(instruction::QMeasure, batch::BatchStateVector;
                rng::Random.AbstractRNG=Random.default_rng())
    instruction.keep || throw(ArgumentError("in-place measurement must keep the measured qubit"))
    distributions, weights = _batch_measurement_probabilities(batch, instruction.position)
    outcomes = Vector{Int}(undef, batch_size(batch))
    probabilities = Vector{Float64}(undef, batch_size(batch))
    for column in 1:batch_size(batch)
        selected = discrete_sample(rng, view(distributions, :, column))
        outcomes[column] = selected - 1
        probabilities[column] = distributions[selected, column]
        _collapse_batch_column!(batch, column, instruction.position, selected - 1,
                                weights[selected, column], instruction.auto_reset)
    end
    return outcomes, probabilities
end

"""
    measure(batch::BatchStateVector, position; rng=Random.default_rng())

Measure each column independently and remove the measured qubit. Return
`(collapsed_batch, outcomes, probabilities)` without modifying the input. The
remaining qubits retain their relative order, including for the last qubit.
"""
measure(batch::BatchStateVector, position::Int; rng::Random.AbstractRNG=Random.default_rng()) =
    apply(QMeasure(position), batch; rng=rng)

function _cpu_apply(instruction::QMeasure, batch::BatchStateVector;
               rng::Random.AbstractRNG=Random.default_rng())
    distributions, weights = _batch_measurement_probabilities(batch, instruction.position)
    outcomes = Vector{Int}(undef, batch_size(batch))
    probabilities = Vector{Float64}(undef, batch_size(batch))
    dimension = 2^(nqubits(batch) - 1)
    data = Matrix{eltype(batch)}(undef, dimension, batch_size(batch))
    for column in 1:batch_size(batch)
        selected = discrete_sample(rng, view(distributions, :, column))
        outcomes[column] = selected - 1
        probabilities[column] = distributions[selected, column]
        branch = _batch_qubit_slice(batch, instruction.position, selected - 1, column)
        data[:, column] .= vec(branch) ./ _statevector_branch_norm(branch, weights[selected, column])
    end
    return BatchStateVector(data, nqubits(batch) - 1, batch_size(batch)), outcomes, probabilities
end

# Validate every sample before mutating or consuming randomness. Keep the raw
# branch weights to normalize the collapsed states.
function _batch_measurement_probabilities(batch::Union{BatchStateVector,BatchDensityMatrix}, position::Int)
    _check_measurement_position(position, nqubits(batch))
    data = storage(batch)
    weights = Matrix{Float64}(undef, 2, batch_size(batch))
    tolerance = _probability_tolerance(eltype(batch))
    for column in 1:batch_size(batch)
        sample = selectdim(data, ndims(data), column)
        weights[1, column], weights[2, column] = _measurement_weights(Float64, sample, position, tolerance)
    end
    probabilities = copy(weights)
    for column in 1:batch_size(batch)
        _normalize_probabilities!(view(probabilities, :, column), tolerance)
    end
    return probabilities, weights
end

function _batch_qubit_slice(batch::BatchStateVector, position::Int, outcome::Int, column::Int)
    tensor = reshape(view(storage(batch), :, column), 2^(position - 1), 2,
                     2^(nqubits(batch) - position))
    return view(tensor, :, outcome + 1, :)
end

function _collapse_batch_column!(batch::BatchStateVector, column::Int, position::Int,
                                 outcome::Int, probability::Real, auto_reset::Bool)
    _collapse_measurement!(view(storage(batch), :, column), position, outcome, probability, auto_reset)
    return batch
end

const _CPU_MEASUREMENT_MIN_WORK = 16384

@inline _measurement_pair_index(i, bit) = i + (i & -bit) + 1

_tiny_statevector_weight(weight) = weight isa Float64 && weight < floatmin(Float64)

# Rescale before squaring when the selected branch has a subnormal squared norm.
function _scaled_branch_norm(branch)
    scale = maximum(abs, branch)
    iszero(scale) && return scale
    return scale * sqrt(sum(amplitude -> abs2(amplitude / scale), branch))
end

_statevector_branch_norm(branch, weight) = _tiny_statevector_weight(weight) ?
    _scaled_branch_norm(branch) : sqrt(weight)

function _collapse_measurement!(data::AbstractVector, position, outcome, weight, auto_reset)
    bit = 1 << (position - 1)
    source = outcome * bit
    target = auto_reset ? 0 : source
    normalizer = if _tiny_statevector_weight(weight)
        _scaled_branch_norm(view(reshape(data, bit, 2, :), :, outcome + 1, :))
    else
        sqrt(weight)
    end
    pairs = length(data) ÷ 2
    scale = inv(normalizer)
    if pairs < 2 * _CPU_MEASUREMENT_MIN_WORK
        _collapse_vector_pairs!(0, pairs - 1, data, bit, source, target, scale)
    else
        parallel_run(pairs, Threads.nthreads(), _collapse_vector_pairs!, data, bit, source, target,
                     scale; min_work=_CPU_MEASUREMENT_MIN_WORK)
    end
    return data
end

function _collapse_vector_pairs!(first_pair, last_pair, data, bit, source, target, scale)
    discard = bit - target
    @inbounds for pair in first_pair:last_pair
        index = _measurement_pair_index(pair, bit)
        data[index + target] = data[index + source] * scale
        data[index + discard] = zero(eltype(data))
    end
    return nothing
end

function _collapse_measurement!(data::AbstractMatrix, position, outcome, weight, auto_reset)
    bit = 1 << (position - 1)
    source = outcome * bit
    target = auto_reset ? 0 : source
    dimension = size(data, 1)
    parallel_run(dimension ÷ 2, Threads.nthreads(), _collapse_density_columns!, data, bit,
                 source, target, weight; min_work=cld(_CPU_MEASUREMENT_MIN_WORK, dimension))
    return data
end

function _collapse_density_columns!(first_pair, last_pair, data, bit, source, target, weight)
    discard = bit - target
    empty = zero(eltype(data))
    @inbounds for pair in first_pair:last_pair
        column = _measurement_pair_index(pair, bit)
        from = column + source
        to = column + target
        for block in 0:2bit:(size(data, 1) - 1), row in (block + 1):(block + bit)
            data[row + target, to] = data[row + source, from] / weight
            data[row + discard, to] = empty
        end
        # A reset may take its source from the column that will be cleared.
        fill!(view(data, :, column + discard), empty)
    end
    return nothing
end

_measurement_weight(data::AbstractVector, i, tolerance) = _born_weight(data[i])
# Clip small negatives only after summing the trace of each measurement branch.
_measurement_weight(data::AbstractMatrix, i, tolerance) = _checked_density_diagonal(data[i, i], tolerance)

function _measurement_weights(::Type{T}, data, position, tolerance) where {T}
    weight_zero = zero(T)
    weight_one = zero(T)
    bit = 1 << (position - 1)
    @inbounds for block in 0:2bit:(size(data, 1) - 1), i in (block + 1):(block + bit)
        weight_zero += T(_measurement_weight(data, i, tolerance))
        weight_one += T(_measurement_weight(data, i + bit, tolerance))
    end
    return weight_zero, weight_one
end

function _local_measure(data, position::Int, rng::Random.AbstractRNG)
    tolerance = _probability_tolerance(eltype(data))
    T = promote_type(Float64, typeof(real(zero(eltype(data)))))
    raw = _measurement_weights(T, data, position, tolerance)
    weights = collect(raw)
    _normalize_probabilities!(weights, tolerance)
    selected = discrete_sample(rng, weights)
    return selected, weights[selected], raw[selected]
end
