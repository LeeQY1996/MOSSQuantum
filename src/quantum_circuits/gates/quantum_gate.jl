
"""
    QuantumGate(positions, matrix)

Store an independent snapshot of the local gate matrix. `mat` and `ordered_mat`
return borrowed, read-only matrices. Construct a new gate to change its matrix.
"""
struct QuantumGate{N, T<:Number} <: Gate{N}
	pos::NTuple{N, Int}
	data::Matrix{T}
	ordered_pos::NTuple{N, Int}
	ordered_data::Matrix{T}

    function QuantumGate{N,T}(pos::NTuple{N,Int}, matrix::AbstractMatrix) where {N,T<:Number}
        dimension = 2^N
        size(matrix) == (dimension, dimension) ||
            throw(DimensionMismatch("gate matrix dimensions must match its register"))
        data = Matrix{T}(matrix)
        _is_pos_ordered(pos) && return new(pos, data, pos, data)
        ordered_pos, ordered = _get_norm_order(pos, reshape(data, ntuple(_ -> 2, 2N)))
        return new(pos, data, ordered_pos, Matrix{T}(reshape(ordered, dimension, dimension)))
    end
end
QuantumGate(pos::NTuple{N,Int}, matrix::AbstractMatrix{T}) where {N,T<:Number} = QuantumGate{N,T}(pos, matrix)

function QuantumGate{N,T}(pos, matrix, ordered_pos, ordered_data) where {N,T<:Number}
    gate = QuantumGate{N,T}(convert(NTuple{N,Int}, pos), matrix)
    ordered_positions(gate) == ordered_pos && isequal(ordered_mat(gate), ordered_data) ||
        throw(ArgumentError("gate matrix representations must agree"))
    return gate
end
QuantumGate(pos::NTuple{N,Int}, matrix::Matrix{T}, ordered_pos::NTuple{N,Int}, ordered_data::Matrix{T}) where {N,T<:Number} =
    QuantumGate{N,T}(pos, matrix, ordered_pos, ordered_data)


QuantumGate(pos::Vector{Int}, m::AbstractMatrix) = QuantumGate(Tuple(pos), m)
QuantumGate(pos::Int, m::AbstractMatrix) = QuantumGate((pos,), m)

positions(x::QuantumGate) = x.pos
mat(x::QuantumGate) = x.data
ordered_positions(x::QuantumGate) = x.ordered_pos
ordered_mat(x::QuantumGate) = x.ordered_data
change_positions(x::QuantumGate{N}, m::AbstractDict) where N = QuantumGate(ntuple(i->m[x.pos[i]], N), mat(x))

gate(pos::Union{NTuple, Vector, Int}, m::AbstractMatrix) = QuantumGate(pos, m)

struct AdjointQuantumGate{N, G<:Gate{N}} <: Gate{N}
	parent::G
end

positions(x::AdjointQuantumGate) = positions(x.parent)
mat(x::AdjointQuantumGate) = mat(x.parent)'
ordered_positions(x::AdjointQuantumGate) = ordered_positions(x.parent)
ordered_mat(x::AdjointQuantumGate) = ordered_mat(x.parent)'
change_positions(x::AdjointQuantumGate, m::AbstractDict) = change_positions(x.parent, m)'


Base.adjoint(x::Gate) = AdjointQuantumGate(x)
Base.adjoint(x::AdjointQuantumGate) = x.parent


