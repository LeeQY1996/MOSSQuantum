function _checked_postselection_weight(weight)
    isfinite(weight) && weight > 0 ||
        throw(DomainError(weight, "post-selection weight must be positive and finite"))
    return weight
end

function _postselection_weight(selected)
    weight = sum(_born_weight, selected)
    return _tiny_statevector_weight(weight) ? _born_weight(_scaled_branch_norm(selected)) : weight
end

function _cpu_apply!(x::QSelect, qstate::StateVector)
    selected = _qubit_slice(qstate, x.position, x.state)
    weight = _checked_postselection_weight(_postselection_weight(selected))
    _collapse_measurement!(storage(qstate), x.position, x.state, weight, false)
    return weight
end

function _normalize_postselected(state::StateVector{T}, weight) where {T}
    S = typeof(one(T) / sqrt(real(one(T))))
    branch = storage(state)
    data = _state_broadcast(branch, _statevector_branch_norm(branch, weight)) do amplitude, scale
        convert(S, amplitude / scale)
    end
    return StateVector(data, nqubits(state); preserve_storage=true)
end

function _cpu_apply(x::QSelect, qstate::StateVector; keep::Bool=false)
    selected = _apply_impl(x, qstate; keep)
    weight = _checked_postselection_weight(_postselection_weight(storage(selected)))
    return _normalize_postselected(selected, weight), weight
end

"""
	post_select!(qstate::StateVector, key::Int, state::Int=0)

Post-select and normalize a branch in place. Return its raw squared norm. The
weight must be positive and finite before the state is changed.
"""
post_select!(qstate::StateVector, key::Int, state::Int=0) = apply!(QSelect(key, state), qstate)

"""
	post_select(qstate::StateVector, key::Int, state::Int=0; keep::Bool=false)
Return the normalized state and the raw weight of the selected branch.
If `keep=false`, remove the selected qubit and retain the relative order of the
remaining qubits. If `keep=true`, preserve the original number of qubits.
"""
post_select(qstate::StateVector, key::Int, state::Int=0; keep::Bool=false) = apply(QSelect(key, state), qstate, keep=keep)





function _apply_throw_impl(x::QSelect, qstate::StateVector)
	r = vec(copy(_qubit_slice(qstate, x.position, x.state)))
	return StateVector(r, nqubits(qstate)-1)
end

function _apply_keep_impl(x::QSelect, qstate::StateVector)
    _check_measurement_position(x.position, nqubits(qstate))
    result = copy(qstate)
    _collapse_measurement!(storage(result), x.position, x.state, one(real(eltype(result))), false)
    return result
end

function _apply_impl(x::QSelect, qstate::StateVector; keep::Bool=false)
	return keep ? _apply_keep_impl(x, qstate) : _apply_throw_impl(x, qstate)
end

"""
    post_select!(batch::BatchStateVector, position, outcome=0)

Post-select the same outcome in every batch column, keeping the measured qubit.
Return one probability per column. Every column must have a positive finite
probability; all columns are checked before any state data is changed.
"""
post_select!(batch::BatchStateVector, position::Int, outcome::Int=0) =
    apply!(QSelect(position, outcome), batch)

function _cpu_apply!(instruction::QSelect, batch::BatchStateVector)
    probabilities = _batch_postselection_probabilities(batch, instruction)
    for column in 1:batch_size(batch)
        _collapse_batch_column!(batch, column, instruction.position, instruction.state,
                                probabilities[column], false)
    end
    return probabilities
end

"""
    post_select(batch::BatchStateVector, position, outcome=0; keep=false)

Return `(collapsed_batch, probabilities)` in column order without changing the
input. Remove the selected qubit unless `keep=true`. Empty batches preserve
their batch size and return an empty probability vector.
"""
post_select(batch::BatchStateVector, position::Int, outcome::Int=0; keep::Bool=false) =
    apply(QSelect(position, outcome), batch; keep=keep)

function _cpu_apply(instruction::QSelect, batch::BatchStateVector; keep::Bool=false)
    probabilities = _batch_postselection_probabilities(batch, instruction)
    if keep
        result = copy(batch)
        for column in 1:batch_size(batch)
            _collapse_batch_column!(result, column, instruction.position, instruction.state,
                                    probabilities[column], false)
        end
        return result, probabilities
    end
    data = Matrix{eltype(batch)}(undef, 2^(nqubits(batch) - 1), batch_size(batch))
    for column in 1:batch_size(batch)
        branch = _batch_qubit_slice(batch, instruction.position, instruction.state, column)
        data[:, column] .= vec(branch) ./ _statevector_branch_norm(branch, probabilities[column])
    end
    return BatchStateVector(data, nqubits(batch) - 1, batch_size(batch)), probabilities
end

function _batch_postselection_probabilities(batch::BatchStateVector, instruction::QSelect)
    _check_measurement_position(instruction.position, nqubits(batch))
    probabilities = Vector{Float64}(undef, batch_size(batch))
    for column in 1:batch_size(batch)
        selected = _batch_qubit_slice(batch, instruction.position, instruction.state, column)
        probabilities[column] = _checked_postselection_weight(Float64(_postselection_weight(selected)))
    end
    return probabilities
end

cnorm(x::AbstractVector) = sqrt(dot(x, x))
