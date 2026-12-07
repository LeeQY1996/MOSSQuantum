

"""
    specialized for CZ gate
"""
function apply_threaded!(gt::CZGate, v::AbstractVector)
    (length(v) < 32) && return apply_serial!(gt, v)
    L = length(v)
    q1, q2 = ordered_positions(gt)
    pos1, pos2 = 1 << (q1-1), 1 << (q2-1)

    mask0 = pos1 - 1
    mask1 = xor(pos2 - 1, 2 * pos1 - 1)
    mask2 = xor(L - 1, 2 * pos2 - 1)

    f(ist::Int, ifn::Int, posab1::Int, m1::Int, m2::Int, m3::Int, p::AbstractVector) = begin
        @inbounds for i in ist:ifn
            l = (4 * i & m3) | (2 * i & m2) | (i & m1) + posab1
            p[l] = -p[l]
        end
    end

    total_itr = div(L, 4)
    parallel_run(total_itr, Threads.nthreads(), f, pos1+pos2+1, mask0, mask1, mask2, v;
                 min_work=_CPU_PHASE_MIN_WORK)
end

function _swap_cnot_pairs!(first, last, data, low_mask, middle_mask, high_mask, control_bit, target_bit)
    @inbounds for group in first:last
        base = (4group & high_mask) | (2group & middle_mask) | (group & low_mask)
        selected = base + control_bit + 1
        flipped = selected + target_bit
        data[selected], data[flipped] = data[flipped], data[selected]
    end
    return nothing
end

function _apply_cnot!(data::AbstractVector, control::Int, target::Int,
                      schedule::F=parallel_run) where {F<:Function}
    control_bit, target_bit = 1 << (control - 1), 1 << (target - 1)
    lower, upper = minmax(control_bit, target_bit)
    # Insert two zero bits while retaining the batch index in the higher bits.
    low_mask = lower - 1
    middle_mask = (upper - 1) & ~(2lower - 1)
    high_mask = ~(2upper - 1)
    return schedule(length(data) ÷ 4, Threads.nthreads(), _swap_cnot_pairs!,
        data, low_mask, middle_mask, high_mask, control_bit, target_bit;
        min_work=_CPU_SWAP_MIN_WORK)
end

apply_threaded!(gate::CNOTGate, data::AbstractVector) = _apply_cnot!(data, positions(gate)...)

function apply_threaded!(gate::CNOTGate, batch::BatchStateVector)
    _apply_cnot!(vec(storage(batch)), positions(gate)...)
    return batch
end

function _dm_apply_threaded!(gate::CNOTGate, data::AbstractVector, n::Int)
    control, target = positions(gate)
    _apply_cnot!(data, control, target)
    return _apply_cnot!(data, control + n, target + n)
end

function apply_threaded!(gate::CNOTGate, batch::BatchDensityMatrix)
    _dm_apply_threaded!(gate, vec(storage(batch)), nqubits(batch))
    return batch
end

"""
    specialized for CPHASE gate
"""
function apply_threaded!(gt::CPHASEGate, v::AbstractVector)
    (length(v) < 32) && return apply_serial!(gt, v)

    L = length(v)
    q1, q2 = ordered_positions(gt)
    pos1, pos2 = 1 << (q1-1), 1 << (q2-1)

    mask0 = pos1 - 1
    mask1 = xor(pos2 - 1, 2 * pos1 - 1)
    mask2 = xor(L - 1, 2 * pos2 - 1)

    f(ist::Int, ifn::Int, posab1::Int, m1::Int, m2::Int, m3::Int, alpha::Number, p::AbstractVector) = begin
        @inbounds for i in ist:ifn
            l = (4 * i & m3) | (2 * i & m2) | (i & m1) + posab1
            @fastmath p[l] *= alpha
        end
    end

    exp_phi = convert(eltype(v), exp(im * parameters(gt)[1] ))

    total_itr = div(L, 4)
    parallel_run(total_itr, Threads.nthreads(), f, pos1+pos2+1, mask0, mask1, mask2, exp_phi, v;
                 min_work=_CPU_PHASE_MIN_WORK)
end
