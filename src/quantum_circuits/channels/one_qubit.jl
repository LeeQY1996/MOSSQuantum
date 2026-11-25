# Physical channel constructors retain the historical depolarizing and phase
# damping parameter conventions. General QuantumMap remains available for CP maps.
function _noise_probability(value::Real, name; upper=1)
    isfinite(value) && 0 <= value <= upper ||
        throw(ArgumentError("$name must be finite and between 0 and $upper"))
    return float(value)
end

function AmplitudeDamping(pos::Int; γ::Real)
    γ = _noise_probability(γ, "γ")
    return QuantumMap(pos, [[1 0; 0 sqrt(1-γ)], [0 sqrt(γ); 0 0]]; check_tp=true)
end

"""Phase damping with off-diagonal multiplier `sqrt(1-γ)`."""
function PhaseDamping(pos::Int; γ::Real)
    γ = _noise_probability(γ, "γ")
    return QuantumMap(pos, [[1 0; 0 sqrt(1-γ)], [0 0; 0 sqrt(γ)]]; check_tp=true)
end

BitFlip(pos::Int; p::Real) = PauliChannel(pos, ["I", "X"], [1-_noise_probability(p,"p"), p])
PhaseFlip(pos::Int; p::Real) = PauliChannel(pos, ["I", "Z"], [1-_noise_probability(p,"p"), p])
BitPhaseFlip(pos::Int; p::Real) = PauliChannel(pos, ["I", "Y"], [1-_noise_probability(p,"p"), p])

"""
    PauliChannel(positions, words, probabilities)

Mixture of Pauli words. The first character acts on the first supplied position
(the least significant local bit). Probabilities must sum to one.
"""
function PauliChannel(pos, words::AbstractVector{<:AbstractString}, probabilities::AbstractVector{<:Real})
    register = pos isa Int ? (pos,) : Tuple(pos)
    1 <= length(register) <= 2 || throw(ArgumentError("PauliChannel supports one or two qubits"))
    length(words) == length(probabilities) && !isempty(words) || throw(ArgumentError("words and probabilities must match"))
    matrices = Matrix{ComplexF64}[]
    lookup = Dict('I'=>I₂, 'X'=>X, 'Y'=>Y, 'Z'=>Z)
    for word in words
        length(word) == length(register) && all(c -> haskey(lookup,c), word) ||
            throw(ArgumentError("Pauli words must match the register and contain I/X/Y/Z"))
        matrix = ones(ComplexF64, 1, 1)
        for c in word
            matrix = kron(lookup[c], matrix)
        end
        push!(matrices, matrix)
    end
    return MixedUnitary(register, matrices, probabilities)
end

"""Depolarizing channel `(1-p)ρ + p*tr(ρ)*I/d`, for one or two qubits."""
function Depolarizing(pos; p::Real)
    register = pos isa Int ? (pos,) : Tuple(pos)
    n = length(register)
    1 <= n <= 2 || throw(ArgumentError("Depolarizing supports one or two qubits"))
    count = 4^n
    p = _noise_probability(p, "p"; upper=count/(count-1))
    words = [join(digits) for digits in Iterators.product(ntuple(_ -> ('I','X','Y','Z'), n)...)]
    probabilities = fill(p/count, count)
    probabilities[1] = max(zero(p), 1-(count-1)*p/count)
    return PauliChannel(register, vec(words), probabilities)
end

"""A mixture of unitary matrices with finite, nonnegative probabilities summing to one."""
function MixedUnitary(pos, unitaries::AbstractVector{<:AbstractMatrix}, probabilities::AbstractVector{<:Real})
    length(unitaries) == length(probabilities) && !isempty(unitaries) || throw(ArgumentError("unitaries and probabilities must match"))
    T = promote_type(map(eltype, unitaries)..., Float64)
    weights = real(T)[_noise_probability(p,"probability") for p in probabilities]
    tolerance = max(_channel_tolerance(eltype(probabilities), nothing), 1e-14)
    isapprox(sum(weights), 1; atol=tolerance, rtol=0) || throw(ArgumentError("probabilities must sum to one"))
    weights ./= sum(weights)
    ks = map(unitaries, weights) do u, p
        size(u,1) == size(u,2) && all(isfinite,u) || throw(ArgumentError("unitaries must be finite square matrices"))
        input_tolerance = _channel_tolerance(eltype(u), nothing)
        isapprox(u'*u, Matrix{eltype(u)}(I,size(u)...); atol=input_tolerance, rtol=0) ||
            throw(ArgumentError("matrix is not unitary"))
        converted = Matrix{T}(u)
        if input_tolerance > _channel_tolerance(T, nothing)
            # Widening retains the rounding error. Keep the column phases when reorthogonalizing.
            factor = qr(converted)
            converted = Matrix(factor.Q) * Diagonal(sign.(diag(factor.R)))
        end
        return sqrt(p) * converted
    end
    return QuantumMap(pos isa Int ? (pos,) : Tuple(pos), ks; check_tp=true)
end

"""Generalized amplitude damping; `excited_population` is the equilibrium |1⟩ population."""
function GeneralizedAmplitudeDamping(pos::Int; γ::Real, excited_population::Real=0)
    γ = _noise_probability(γ,"γ")
    e = _noise_probability(excited_population,"excited_population")
    γ, e = promote(γ,e)
    return QuantumMap(pos, [sqrt(1-e)*[1 0; 0 sqrt(1-γ)],
        sqrt(1-e)*[0 sqrt(γ); 0 0], sqrt(e)*[sqrt(1-γ) 0; 0 1],
        sqrt(e)*[0 0; sqrt(γ) 0]]; check_tp=true)
end

"""With probability `p`, replace a qubit by `|state⟩`; otherwise leave it unchanged."""
function ResetChannel(pos::Int; state::Integer=0, p::Real=1)
    state in (0,1) || throw(ArgumentError("reset state must be 0 or 1"))
    p = _noise_probability(p,"p")
    a = zeros(typeof(p),2,2); b = copy(a)
    a[state+1,1] = sqrt(p); b[state+1,2] = sqrt(p)
    return QuantumMap(pos, [sqrt(1-p)*Matrix{typeof(p)}(I,2,2), a,b]; check_tp=true)
end

"""
    ThermalRelaxation(pos; T1, T2, duration, excited_population=0)

Relax population with T1 and coherence with T2, using a common time unit.
Positive infinite lifetimes are supported; require T2 ≤ 2T1 and finite duration ≥ 0.
"""
function ThermalRelaxation(pos::Int; T1::Real, T2::Real, duration::Real, excited_population::Real=0)
    T1 > 0 && T2 > 0 || throw(ArgumentError("T1 and T2 must be positive"))
    isfinite(duration) && duration >= 0 || throw(ArgumentError("duration must be finite and nonnegative"))
    e = _noise_probability(excited_population,"excited_population")
    T1,T2,duration,e = promote(float(T1),float(T2),float(duration),e)
    relaxation = duration / T1
    retained = exp(-relaxation / 2)
    transition = sqrt(-expm1(-relaxation))
    ratio = isinf(T1) ? zero(T1) : (T2 / T1) / 2
    ratio <= 1 || throw(ArgumentError("T2 must be at most 2T1"))
    scale = 1 - ratio
    coherence = duration / T2
    dephasing = isfinite(coherence) ? coherence * scale : duration * scale / T2
    phase = ([1 0; 0 exp(-dephasing)], [0 0; 0 sqrt(-expm1(-2dephasing))])
    amplitude = (sqrt(1-e)*[1 0; 0 retained], sqrt(1-e)*[0 transition; 0 0],
                 sqrt(e)*[retained 0; 0 1], sqrt(e)*[0 0; transition 0])
    return QuantumMap(pos, [b*a for a in amplitude for b in phase]; check_tp=true)
end
