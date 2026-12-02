"""
    measure!(batch::BatchDensityMatrix, position; auto_reset=true, rng=Random.default_rng())

Measure each density matrix independently, keeping the register size. Return
`(outcomes, probabilities)` in sample order. Validate every sample before
consuming randomness or changing storage.
"""
measure!(batch::BatchDensityMatrix, position::Int; auto_reset::Bool=true,
         rng::Random.AbstractRNG=Random.default_rng()) =
    measure!(backend(batch), batch, position; auto_reset=auto_reset, rng=rng)

function _cpu_apply!(instruction::QMeasure, batch::BatchDensityMatrix;
                rng::Random.AbstractRNG=Random.default_rng())
    instruction.keep || throw(ArgumentError("in-place measurement must keep the measured qubit"))
    distributions, weights = _batch_measurement_probabilities(batch, instruction.position)
    outcomes = Vector{Int}(undef, batch_size(batch))
    probabilities = Vector{Float64}(undef, batch_size(batch))
    for column in 1:batch_size(batch)
        selected = discrete_sample(rng, view(distributions, :, column))
        outcomes[column] = selected - 1
        probabilities[column] = distributions[selected, column]
        _collapse_batch_density!(batch, column, instruction.position, selected - 1,
                                 weights[selected, column], instruction.auto_reset)
    end
    return outcomes, probabilities
end

"""
    measure(batch::BatchDensityMatrix, position; rng=Random.default_rng())

Return `(collapsed_batch, outcomes, probabilities)` without changing the input.
Remove the measured qubit and preserve the relative order of the remaining ones.
"""
measure(batch::BatchDensityMatrix, position::Int; rng::Random.AbstractRNG=Random.default_rng()) =
    apply(QMeasure(position), batch; rng=rng)

function _cpu_apply(instruction::QMeasure, batch::BatchDensityMatrix;
               rng::Random.AbstractRNG=Random.default_rng())
    distributions, weights = _batch_measurement_probabilities(batch, instruction.position)
    outcomes = Vector{Int}(undef, batch_size(batch))
    probabilities = Vector{Float64}(undef, batch_size(batch))
    dimension = 2^(nqubits(batch) - 1)
    data = Array{eltype(batch)}(undef, dimension, dimension, batch_size(batch))
    for column in 1:batch_size(batch)
        selected = discrete_sample(rng, view(distributions, :, column))
        outcomes[column] = selected - 1
        probabilities[column] = distributions[selected, column]
        _copy_density_branch!(view(data, :, :, column), view(storage(batch), :, :, column),
                              instruction.position, selected - 1, weights[selected, column])
    end
    return BatchDensityMatrix(data, nqubits(batch) - 1, batch_size(batch)), outcomes, probabilities
end

function _copy_density_branch!(output, input, position::Int, outcome::Int, weight)
    bit = 1 << (position - 1)
    offset = outcome * bit
    @inbounds for j in axes(output, 2)
        column = _measurement_pair_index(j - 1, bit) + offset
        for i in axes(output, 1)
            row = _measurement_pair_index(i - 1, bit) + offset
            output[i, j] = input[row, column] / weight
        end
    end
    return output
end

function _collapse_batch_density!(batch::BatchDensityMatrix, column::Int, position::Int,
                                  outcome::Int, probability::Real, auto_reset::Bool)
    _collapse_measurement!(view(storage(batch), :, :, column), position, outcome, probability, auto_reset)
    return batch
end

"""
    post_select!(batch::BatchDensityMatrix, position, outcome=0)

Keep and normalize the selected block of each sample. Return its raw trace
weight per sample. Every weight must be positive and finite; failures leave the
whole batch unchanged. Inputs need not have unit trace.
"""
post_select!(batch::BatchDensityMatrix, position::Int, outcome::Int=0) =
    apply!(QSelect(position, outcome), batch)

function _cpu_apply!(instruction::QSelect, batch::BatchDensityMatrix)
    probabilities = _batch_postselection_probabilities(batch, instruction)
    for column in 1:batch_size(batch)
        _collapse_batch_density!(batch, column, instruction.position, instruction.state,
                                 probabilities[column], false)
    end
    return probabilities
end

"""
    post_select(batch::BatchDensityMatrix, position, outcome=0; keep=false)

Return `(collapsed_batch, probabilities)` without changing the input. Remove
the selected qubit unless `keep=true`; preserve the other qubits' order.
"""
post_select(batch::BatchDensityMatrix, position::Int, outcome::Int=0; keep::Bool=false) =
    apply(QSelect(position, outcome), batch; keep=keep)

function _cpu_apply(instruction::QSelect, batch::BatchDensityMatrix; keep::Bool=false)
    probabilities = _batch_postselection_probabilities(batch, instruction)
    if keep
        result = copy(batch)
        for column in 1:batch_size(batch)
            _collapse_batch_density!(result, column, instruction.position, instruction.state,
                                     probabilities[column], false)
        end
        return result, probabilities
    end
    dimension = 2^(nqubits(batch) - 1)
    data = Array{eltype(batch)}(undef, dimension, dimension, batch_size(batch))
    for column in 1:batch_size(batch)
        _copy_density_branch!(view(data, :, :, column), view(storage(batch), :, :, column),
                              instruction.position, instruction.state, probabilities[column])
    end
    return BatchDensityMatrix(data, nqubits(batch) - 1, batch_size(batch)), probabilities
end

function _batch_postselection_probabilities(batch::BatchDensityMatrix, instruction::QSelect)
    _check_measurement_position(instruction.position, nqubits(batch))
    data = storage(batch)
    tolerance = _probability_tolerance(eltype(batch))
    bit = 1 << (instruction.position - 1)
    selected = instruction.state * bit
    probabilities = Vector{Float64}(undef, batch_size(batch))
    for column in 1:batch_size(batch)
        probability = 0.0
        for i in axes(data, 1)
            weight = _checked_density_diagonal(data[i, i, column], tolerance)
            ((i - 1) & bit) == selected && (probability += Float64(weight))
        end
        probabilities[column] = _checked_postselection_weight(probability)
    end
    return probabilities
end
