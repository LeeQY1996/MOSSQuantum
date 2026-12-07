function _apply_rz_range!(first, last, data, stride, low_phase, high_phase)
    mask = stride - 1
    if stride < 8
        @inbounds @simd for pair in first:last
            low = pair + (pair & ~mask) + 1
            data[low] *= low_phase
            data[low + stride] *= high_phase
        end
        return nothing
    end

    # The two streams are contiguous and disjoint within a target-bit block.
    pair = first
    while pair <= last
        offset = pair & mask
        count = min(last - pair + 1, stride - offset)
        low = 2pair - offset + 1
        @inbounds @simd ivdep for index in low:(low + count - 1)
            data[index] *= low_phase
            data[index + stride] *= high_phase
        end
        pair += count
    end
    return nothing
end

function _apply_rz!(gate::RzGate, data::Vector{Complex{T}},
                    schedule::F) where {T<:Union{Float32,Float64},F<:Function}
    low, high = Gates._rz_phases(parameters(gate)[1])
    low_phase, high_phase = Complex{T}(low), Complex{T}(high)
    stride = 1 << (only(positions(gate)) - 1)
    pairs = length(data) ÷ 2
    threads = Threads.nthreads()
    if schedule === parallel_run && _cpu_partition_count(pairs, threads, _CPU_PHASE_MIN_WORK, threads) == 1
        return _apply_rz_range!(0, pairs - 1, data, stride, low_phase, high_phase)
    end
    return schedule(pairs, threads, _apply_rz_range!, data, stride, low_phase, high_phase;
                    min_work=_CPU_PHASE_MIN_WORK)
end

apply_threaded!(gate::RzGate, data::Vector{Complex{T}}) where {T<:Union{Float32,Float64}} =
    _apply_rz!(gate, data, parallel_run)

"""
    specialization for PHASEGate
"""
function apply_threaded!(gt::PHASEGate, v::AbstractVector)
    (length(v) < 32) && return apply_serial!(gt, v)
    L = length(v)
    sizek = 1 << (ordered_positions(gt)[1] - 1)
    mask0 = sizek - 1
    mask1 = xor(L - 1, 2 * sizek - 1)
    f(ist::Int, ifn::Int, pos::Int, m1::Int, m2::Int, alpha::Number, p::AbstractVector) = begin
        @inbounds for i in ist:ifn
            l = (2 * i & m2) | (i & m1) + pos
            @fastmath p[l] *= alpha
        end
    end

    exp_phi = convert(eltype(v), exp(im * parameters(gt)[1] ))
    total_itr = div(L, 2)
    parallel_run(total_itr, Threads.nthreads(), f, sizek+1, mask0, mask1, exp_phi, v;
                 min_work=_CPU_PHASE_MIN_WORK)
end

"""
    specialization for XGate
"""
function apply_threaded!(gt::XGate, v::AbstractVector)
    (length(v) < 32) && return apply_serial!(gt, v)
    L = length(v)
    sizek = 1 << (ordered_positions(gt)[1] - 1)
    mask0 = sizek - 1
    mask1 = xor(L - 1, 2 * sizek - 1)
    f(ist::Int, ifn::Int, pos::Int, m1::Int, m2::Int, p::AbstractVector) = begin
        @inbounds for i in ist:ifn
            l = (2 * i & m2) | (i & m1) + 1
            l1 = l + pos
            @fastmath p[l], p[l1] = p[l1], p[l]
        end
    end

    total_itr = div(L, 2)
    parallel_run(total_itr, Threads.nthreads(), f, sizek, mask0, mask1, v;
                 min_work=_CPU_SWAP_MIN_WORK)
end
