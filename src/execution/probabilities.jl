function _readout_qubits(state, qubits)
    indices = Int[qubits...]
    length(unique(indices)) == length(indices) || throw(ArgumentError("readout qubits must be distinct"))
    all(q -> 1 <= q <= nqubits(state), indices) || throw(ArgumentError("readout qubit out of range"))
    return indices
end

function _readout_index(basis::Int, qubits)
    index = 0
    for (j, q) in enumerate(qubits)
        index |= ((basis >> (q - 1)) & 1) << (j - 1)
    end
    return index + 1
end

# A contiguous register in ascending order needs one shift and mask.
function _readout_mapping(indices)
    count = length(indices)
    iszero(count) && return 0
    start = first(indices)
    indices == start:(start + count - 1) || return indices
    mask = (1 << count) - 1
    return isone(start) ? mask : (start - 1, mask)
end

_readout_index(basis::Int, mask::Int) = (basis & mask) + 1

function _readout_index(basis::Int, mapping::Tuple{Int,Int})
    offset, mask = mapping
    return ((basis >> offset) & mask) + 1
end

function _probability_tolerance(::Type{T}) where T
    RT = typeof(real(zero(T)))
    # Repeated gate applications and probability summation accumulate rounding.
    # Match the usual isapprox scale rather than requiring a few machine ulps.
    return max(sqrt(eps(Float64)), RT <: AbstractFloat ? sqrt(Float64(eps(RT))) : 0.0)
end

function _normalize_probabilities!(values::AbstractVector{<:Real}, tolerance::Real)
    all(isfinite, values) || throw(ArgumentError("probabilities must be finite"))
    minimum(values) >= -tolerance || throw(DomainError(minimum(values), "probabilities must be nonnegative"))
    values .= max.(values, 0)
    total = sum(values)
    isapprox(total, 1; atol=tolerance, rtol=tolerance) ||
        throw(ArgumentError("state probabilities must sum to one; normalize the state first (sum = $total)"))
    values ./= total
    return values
end

function _accumulate_pure_readout!(values, data, mapping)
    for (i, amplitude) in enumerate(data)
        values[_readout_index(i - 1, mapping)] += _born_weight(amplitude)
    end
    return values
end

function _accumulate_density_readout!(values, data, mapping, tolerance, convert_weight)
    for i in axes(data, 1)
        weight = convert_weight(_density_basis_weight(data[i, i], tolerance))
        values[_readout_index(i - 1, mapping)] += weight
    end
    return values
end

"""
    probabilities(state; qubits=1:nqubits(state))

Computational-basis probabilities without changing `state`. The first requested
qubit is the least significant bit of the returned vector's zero-based index.
For a batch, return one probability vector per column. Inputs must be normalized.
Third-party representations can implement this method without dense storage.
"""
function _cpu_probabilities(state::StateVector; qubits=1:nqubits(state))
    indices = _readout_qubits(state, qubits)
    mapping = _readout_mapping(indices)
    values = zeros(Float64, 2^length(indices))
    _accumulate_pure_readout!(values, storage(state), mapping)
    return _normalize_probabilities!(values, _probability_tolerance(eltype(state)))
end

function _cpu_probabilities(state::DensityMatrix; qubits=1:nqubits(state))
    indices = _readout_qubits(state, qubits)
    mapping = _readout_mapping(indices)
    values = zeros(Float64, 2^length(indices))
    tolerance = _probability_tolerance(eltype(state))
    _accumulate_density_readout!(values, storage(state), mapping, tolerance, identity)
    return _normalize_probabilities!(values, tolerance)
end

function _cpu_probabilities(state::BatchStateVector; qubits=1:nqubits(state))
    indices = _readout_qubits(state, qubits)
    mapping = _readout_mapping(indices)
    data = storage(state)
    tolerance = _probability_tolerance(eltype(state))
    values = zeros(Float64, 2^length(indices), batch_size(state))
    for (column, amplitudes) in zip(eachcol(values), eachcol(data))
        _accumulate_pure_readout!(column, amplitudes, mapping)
        _normalize_probabilities!(column, tolerance)
    end
    return values
end

function _cpu_probabilities(state::BatchDensityMatrix; qubits=1:nqubits(state))
    indices = _readout_qubits(state, qubits)
    mapping = _readout_mapping(indices)
    data = storage(state)
    tolerance = _probability_tolerance(eltype(state))
    values = zeros(Float64, 2^length(indices), batch_size(state))
    for (column, density) in zip(eachcol(values), eachslice(data; dims=3))
        _accumulate_density_readout!(column, density, mapping, tolerance, Float64)
        _normalize_probabilities!(column, tolerance)
    end
    return values
end

function _checked_density_diagonal(value, tolerance)
    isfinite(value) || throw(ArgumentError("density-matrix diagonal must be finite"))
    abs(imag(value)) <= tolerance || throw(ArgumentError("density-matrix diagonal must be real"))
    real(value) >= -tolerance || throw(DomainError(value, "density-matrix probabilities must be nonnegative"))
    return real(value)
end

_density_basis_weight(value, tolerance) = max(_checked_density_diagonal(value, tolerance), 0)

function _sampling_cdf(distribution)
    all(p -> isfinite(p) && p >= 0, distribution) || throw(ArgumentError("invalid sampling distribution"))
    cumulative = cumsum(distribution)
    !isempty(cumulative) && isfinite(last(cumulative)) && last(cumulative) > 0 ||
        throw(ArgumentError("sampling probabilities must have positive finite sum"))
    return cumulative, findlast(>(0), distribution)
end

function _draw_basis_index(rng, cumulative, last_positive, total)
    selected = searchsortedlast(cumulative, rand(rng) * total) + 1
    return (selected > length(cumulative) ? last_positive : selected) - 1
end

function _draw_cumulative_samples!(output, rng, cumulative, last_positive)
    total = last(cumulative)
    for shot in axes(output, 1)
        basis = _draw_basis_index(rng, cumulative, last_positive, total)
        for bit in axes(output, 2)
            output[shot, bit] = (basis >> (bit - 1)) & 1
        end
    end
    return output
end

function _draw_samples!(output, rng, distribution, nshots, nbits)
    cumulative, last_positive = _sampling_cdf(distribution)
    _draw_cumulative_samples!(view(output, 1:nshots, 1:nbits), rng, cumulative, last_positive)
    return output
end

"""
    sample([rng], state, shots; qubits=1:nqubits(state))

Sample terminal readout without collapsing `state`. Rows are shots and columns
follow `qubits` in the requested order. For a batch the third axis is the batch
index. Reusing equally seeded RNGs reproduces draws in the same Julia environment.
"""
function sample(rng::Random.AbstractRNG, state, shots::Integer; qubits=1:nqubits(state),readout=nothing)
    !isnothing(readout) && return execute(QCircuit(),state;shots=shots,qubits=qubits,rng=rng,readout=readout).samples
    shots >= 0 || throw(ArgumentError("shots must be nonnegative"))
    indices = _readout_qubits(state, qubits)
    distribution = probabilities(state; qubits=indices)
    return _draw_samples!(Matrix{Int}(undef, shots, length(indices)), rng, distribution, shots, length(indices))
end

function sample(rng::Random.AbstractRNG, state::Union{BatchStateVector,BatchDensityMatrix}, shots::Integer; qubits=1:nqubits(state),readout=nothing)
    if !isnothing(readout)
        indices = _readout_qubits(state,qubits)
        results = execute(QCircuit(),state;shots=shots,qubits=indices,rng=rng,readout=readout)
        output = Array{Int}(undef,Int(shots),length(indices),batch_size(state))
        for b in eachindex(results)
            output[:,:,b] .= results[b].samples
        end
        return output
    end
    shots >= 0 || throw(ArgumentError("shots must be nonnegative"))
    indices = _readout_qubits(state, qubits)
    distributions = probabilities(state; qubits=indices)
    output = Array{Int}(undef, shots, length(indices), batch_size(state))
    for b in 1:batch_size(state)
        _draw_samples!(view(output, :, :, b), rng, view(distributions, :, b), shots, length(indices))
    end
    return output
end

sample(state, shots::Integer; rng::Random.AbstractRNG=Random.default_rng(), kwargs...) = sample(rng, state, shots; kwargs...)

_sample_label(bits) = join(bits)
_sample_label(bits::AbstractVector{Bool}) = String([bit ? UInt8('1') : UInt8('0') for bit in bits])

function _count_sample!(histogram, bits)
    key = _sample_label(bits)
    histogram[key] = get(histogram, key, 0) + 1
    return histogram
end

function _format_readout_histogram(outcomes, width)
    histogram = Dict{String,Int}()
    sizehint!(histogram, length(outcomes))
    for (basis, count) in outcomes
        # The first requested qubit is the least significant bit of the index.
        key = String([isodd(basis >> bit) ? UInt8('1') : UInt8('0') for bit in 0:(width - 1)])
        histogram[key] = count
    end
    return histogram
end

function _sample_counts(draws::AbstractMatrix{<:Integer})
    width = size(draws, 2)
    width <= 8sizeof(UInt) || return _string_sample_counts(draws)
    outcomes = Dict{UInt,Int}()
    for row in axes(draws, 1)
        basis = zero(UInt)
        for (bit, column) in enumerate(axes(draws, 2))
            value = @inbounds draws[row, column]
            (iszero(value) || isone(value)) || return _string_sample_counts(draws)
            basis |= UInt(value) << (bit - 1)
        end
        outcomes[basis] = get(outcomes, basis, 0) + 1
    end
    return _format_readout_histogram(outcomes, width)
end

_sample_counts(draws::AbstractMatrix) = _string_sample_counts(draws)

function _string_sample_counts(draws)
    histogram = Dict{String,Int}()
    for row in axes(draws, 1)
        _count_sample!(histogram, view(draws, row, :))
    end
    return histogram
end

function _count_dense_readout(rng, state, shots, qubits)
    count_shots = _execution_shots(shots)
    indices = _readout_qubits(state, qubits)
    weights = probabilities(state; qubits=indices)
    histogram(distribution) = _count_terminal_samples(
        rng, _ProbabilityTerminalSampler(distribution, length(indices)), count_shots)
    return weights isa AbstractVector ? histogram(weights) :
        [histogram(view(weights, :, member)) for member in axes(weights, 2)]
end

"""
    counts([rng], state, shots; qubits=1:nqubits(state))

Terminal-readout histogram. In each string the leftmost character is the first
requested qubit. Batch input returns one histogram per batch element.
"""
function counts(rng::Random.AbstractRNG, state, shots::Integer; kwargs...)
    # The custom sample protocol also covers registered storage and readout noise.
    if state isa _DenseCPUState && state.data isa Array && isnothing(get(kwargs, :readout, nothing)) &&
       all(key -> key in (:qubits, :readout), keys(kwargs))
        return _count_dense_readout(rng, state, shots, get(kwargs, :qubits, 1:nqubits(state)))
    end
    draws = sample(rng, state, shots; kwargs...)
    return ndims(draws) == 2 ? _sample_counts(draws) :
        [_sample_counts(view(draws, :, :, b)) for b in axes(draws, 3)]
end

counts(state, shots::Integer; rng::Random.AbstractRNG=Random.default_rng(), kwargs...) = counts(rng, state, shots; kwargs...)
