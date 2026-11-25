
function swap!(qstate::AbstractVector, i::Int, j::Int)
	(i == j) && return 
	if i < j
		fsize = 2^(i-1)
		msize = 2^(j-i-1)
		bsize = div(length(qstate), (fsize*4*msize))
		s = reshape(qstate, (fsize, 2, msize, 2, bsize))

		# tmp = Tensor{T}(undef, fsize, msize, bsize)
		tmp = s[:, 1, :, 2, :]
		s[:, 1, :, 2, :] = s[:, 2, :, 1, :]
		s[:, 2, :, 1, :] = tmp
	else
		swap!(qstate, j, i)
	end
end

function _entropy(v::AbstractVector{<:Real}) 
    a = [(abs(item) <= 1.0e-12) ? 0. : item for item in v]
    a = [item for item in a if (item != 0.)]
    s = sum(a)
    a ./= s
    return -dot(a, log2.(a))
end

entropy(v::AbstractVector{<:Real}) = renyi_entropy(v)

"""
    renyi_entropy(v::AbstractVector{<:Real}; α=1)

Return the base-2 Rényi entropy of a normalized spectrum. Roundoff-sized
negative eigenvalues are treated as zero. Orders zero, one, and infinity
give the logarithm of the rank, von Neumann entropy, and min-entropy.
A negative order gives infinite entropy if any eigenvalue is zero.
"""
function renyi_entropy(v::AbstractVector{<:Real}; α::Real=1)
    isnan(α) && throw(ArgumentError("Rényi order must not be NaN"))
    α = float(α)
    total = sum(v; init=0)
    tolerance = max(1e-12, 8eps(float(one(total))))
    abs(total - 1) <= tolerance || throw(ArgumentError("spectrum must sum to one"))
    all(p -> p >= -tolerance, v) || throw(ArgumentError("spectrum cannot have negative eigenvalues"))
    probabilities = [float(p) for p in v if p > 0]
    probabilities ./= sum(probabilities)

    α == 0 && return log2(length(probabilities))
    α == 1 && return -dot(probabilities, log2.(probabilities))
    α < 0 && length(probabilities) < length(v) && return -log2(zero(first(probabilities)))
    reference = α < 0 ? minimum(probabilities) : maximum(probabilities)
    isinf(α) && return -log2(reference)
    if abs(α - 1) < 0.5
        deviation = sum(p * expm1((α - 1) * log(p)) for p in probabilities)
        return -log1p(deviation) / ((α - 1) * log(one(deviation) + one(deviation)))
    end
    scaled_sum = α < 0 ? sum((reference / p)^(-α) for p in probabilities) :
        sum((p / reference)^α for p in probabilities)
    return (α / (1 - α)) * log2(reference) + log2(scaled_sum) / (1 - α)
end
