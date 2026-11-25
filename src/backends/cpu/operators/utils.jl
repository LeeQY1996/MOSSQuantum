

_get_mat(x::Tuple{Vector{AbstractMatrix}, Number}) = isempty(x[1]) ?
    reshape([x[2]], 1, 1) : QuantumCircuits._kron_ops(reverse(x[1])) * x[2]
_get_mat(x::QubitsTerm) = isempty(oplist(x)) ?
    reshape([coeff(x)], 1, 1) : QuantumCircuits._kron_ops(reverse(oplist(x))) * coeff(x)

function _get_mat(n::Int, x::QuantumCircuits.QOP_DATA_VALUE_TYPE)
    m = zeros(_scalar_type(x), 2^n, 2^n)
    for item in x
        if isempty(item[1])
            m[1, 1] += item[2]
        else
            tmp = QuantumCircuits._kron_ops(reverse(item[1]))
            alpha = item[2]
            @. m += alpha * tmp
        end
    end
    return m
end


function _scalar_type(x::QuantumCircuits.QOP_DATA_VALUE_TYPE)
	T = Int
	for (k, coef) in x
		T = promote_type(T, typeof(coef))
		for item in k
			T = promote_type(T, eltype(item))
		end
	end
	return T
end


function _term_hermiticity(matrices, coefficient)
    iszero(coefficient) && return true
    all(ishermitian, matrices) || return nothing
    return isreal(coefficient) || any(iszero, matrices)
end

# Exact Pauli coefficients preserve cancellations without rounding or dense matrices.
_hermitian_number(x::Union{AbstractFloat,Integer,Rational}) = Rational{BigInt}(x)
_hermitian_number(x::Complex) = complex(_hermitian_number(real(x)), _hermitian_number(imag(x)))
_hermitian_number(x::Number) = x

function _hermitian_pauli_factors(matrix)
    a, b, c, d = _hermitian_number(matrix[1, 1]), _hermitian_number(matrix[1, 2]),
                 _hermitian_number(matrix[2, 1]), _hermitian_number(matrix[2, 2])
    return ((a + d) / 2, (b + c) / 2, -im * (c - b) / 2, (a - d) / 2)
end

function _add_imaginary_paulis!(imaginary, word, sites, factors, index, coefficient)
    if index > length(sites)
        value = imag(coefficient)
        iszero(value) && return
        key = Tuple(word)
        imaginary[key] = get(imaginary, key, zero(value)) + value
        return
    end
    for (axis, factor) in enumerate(factors[index])
        iszero(factor) && continue
        axis == 1 || push!(word, (sites[index], axis))
        _add_imaginary_paulis!(imaginary, word, sites, factors, index + 1, coefficient * factor)
        axis == 1 || pop!(word)
    end
end

function _accumulate_imaginary_paulis!(imaginary, sites, matrices, coefficient)
    any(iszero, matrices) && return true
    isfinite(coefficient) && all(matrix -> all(isfinite, matrix), matrices) || return false
    factors = map(_hermitian_pauli_factors, matrices)
    _add_imaginary_paulis!(imaginary, Tuple{Int,Int}[], sites, factors, 1, _hermitian_number(coefficient))
    return true
end

function LinearAlgebra.ishermitian(x::QubitsTerm)
    result = _term_hermiticity(oplist(x), coeff(x))
    isnothing(result) || return result
    imaginary = Dict{Tuple,Real}()
    return _accumulate_imaginary_paulis!(imaginary, positions(x), oplist(x), coeff(x)) &&
        all(iszero, values(imaginary))
end

function LinearAlgebra.ishermitian(x::QubitsOperator)
    imaginary = Dict{Tuple,Real}()
    for (sites, terms) in x.data, (matrices, coefficient) in terms
        _term_hermiticity(matrices, coefficient) === true && continue
        _accumulate_imaginary_paulis!(imaginary, sites, matrices, coefficient) || return false
    end
    return all(iszero, values(imaginary))
end
