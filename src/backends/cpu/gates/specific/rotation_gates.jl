# Rx has off-diagonal coefficients -im*s, so it mixes opposite components.
@inline function _rotate_pair(::Type{RxGate}, a, b, c, s)
    ar, ai = reim(a)
    br, bi = reim(b)
    return complex(muladd(c, ar, s * bi), muladd(c, ai, -s * br)),
           complex(muladd(c, br, s * ai), muladd(c, bi, -s * ar))
end

@inline function _rotate_pair(::Type{RyGate}, a, b, c, s)
    ar, ai = reim(a)
    br, bi = reim(b)
    return complex(muladd(c, ar, -s * br), muladd(c, ai, -s * bi)),
           complex(muladd(c, br, s * ar), muladd(c, bi, s * ai))
end

function _apply_rotation_range!(first, last, data, stride, rotation::Type{G}, c, s) where G
    if stride == 1
        @inbounds @simd ivdep for pair in first:last
            low = 2pair + 1
            data[low], data[low + 1] = _rotate_pair(rotation, data[low], data[low + 1], c, s)
        end
        return nothing
    end

    mask = stride - 1
    if stride < 8
        @inbounds @simd ivdep for pair in first:last
            low = pair + (pair & ~mask) + 1
            high = low + stride
            data[low], data[high] = _rotate_pair(rotation, data[low], data[high], c, s)
        end
        return nothing
    end

    # Stop each contiguous span before its next pair crosses a target-bit boundary.
    pair = first
    while pair <= last
        offset = pair & mask
        count = min(last - pair + 1, stride - offset)
        low = 2pair - offset + 1
        @inbounds @simd ivdep for index in low:(low + count - 1)
            high = index + stride
            data[index], data[high] = _rotate_pair(rotation, data[index], data[high], c, s)
        end
        pair += count
    end
    return nothing
end

function _apply_rotation!(gate::Union{RxGate,RyGate}, data::Vector{Complex{T}},
                          schedule::F) where {T<:Union{Float32,Float64},F<:Function}
    angle = parameters(gate)[1]
    target = only(positions(gate))
    if !isfinite(angle)
        return _apply_gate_threaded2!(target, ordered_mat(gate), data, schedule)
    end

    s, c = sincos(angle / 2)
    stride = 1 << (target - 1)
    # The generic one-qubit scheduler counts blocks of eight pairs.
    return schedule(length(data) ÷ 2, Threads.nthreads(), _apply_rotation_range!,
                    data, stride, typeof(gate), T(c), T(s); min_work=8 * _CPU_DENSE_GATE_MIN_WORK)
end

function apply_threaded!(gate::Union{RxGate,RyGate}, data::Vector{Complex{T}}) where {T<:Union{Float32,Float64}}
    length(data) < 32 && return apply_serial!(gate, data)
    return _apply_rotation!(gate, data, parallel_run)
end
