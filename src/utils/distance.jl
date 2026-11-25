
_distance_delta(a, b) = a - b
_distance_integer(x::Integer) = signed(widen(x))
_distance_integer(x::Bool) = Int(x)
_distance_delta(a::Integer, b::Integer) = float(_distance_integer(a) - _distance_integer(b))
_distance_delta(a::Complex{<:Integer}, b::Complex{<:Integer}) =
    complex(_distance_delta(real(a), real(b)), _distance_delta(imag(a), imag(b)))

_distance_difference(x, y) = _state_broadcast(_distance_delta, storage(x), storage(y))
_squared_norm(data) = sum(abs2, data)
_distance2(x, y) = _squared_norm(_distance_difference(x, y))
_distance(x, y) = norm(_distance_difference(x, y))

function _batch_distances(f, x, y)
    _check_batch_pair(x, y)
    difference = _distance_difference(x, y)
    return map(f, eachslice(difference; dims=ndims(difference)))
end
