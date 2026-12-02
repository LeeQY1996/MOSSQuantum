using Random
function check_measure_1()
	state = rand_state(Float64, 3)
	i, p = measure!(state, 1, auto_reset=true)
	tmp, i1, p1 = measure(state, 1)
	return i1 == 0 && isapprox(p1, 1, atol=1.0e-10)
end

function check_measure_2()
	state = rand_state(ComplexF64, 3)
	i, p = measure!(state, 2, auto_reset=false)
	tmp, i1, p1 = measure(state, 2)
	return i1 == i && isapprox(p1, 1, atol=1.0e-10)
end

function check_select_1()
	state = rand_state(Float64, 3)
	post_select!(state, 2, 0)
	tmp, i1, p1 = measure(state, 2)
	return i1 == 0 && isapprox(p1, 1, atol=1.0e-10)
end

function check_select_2()
	state = rand_state(Float64, 3)
	post_select!(state, 3, 1)
	tmp, i1, p1 = measure(state, 3)
	return i1 == 1 && isapprox(p1, 1, atol=1.0e-10)
end

function check_select_3()
	state = (sqrt(2)/2) * (qubit_encoding([0, 0]) + qubit_encoding([1, 1]))
	r, p = post_select(state, 1, 0)
	return isapprox(storage(r), Gates.ZERO)
end

function check_select_4()
	state = (sqrt(2)/2) * (qubit_encoding([0, 0]) + qubit_encoding([1, 1]))
	r, p = post_select(state, 1, 1)
	return isapprox(storage(r), Gates.ONE)
end

@testset "check quantum measure" begin
	@test check_measure_1()
	@test check_measure_2()
end

@testset "check quantum select" begin
	@test check_select_1()
	@test check_select_2()
	@test check_select_3()
	@test check_select_4()
end

struct RareMeasurementRNG <: Random.AbstractRNG end
Random.rand(::RareMeasurementRNG) = 0.9999999

struct ZeroMeasurementRNG <: Random.AbstractRNG end
Random.rand(::ZeroMeasurementRNG) = 0.0

@testset "Float32 Born weights are accumulated in Float64" begin
    amplitude = 1f-23
    weight = abs2(Float64(amplitude))
    input = Float32[amplitude, 1]
    rng = ZeroMeasurementRNG()
    state = StateVector(input; copy=true)
    @test probabilities(state)[1] == weight
    @test measure!(state, 1; auto_reset=false, rng) == (0, weight)
    @test storage(state) == Float32[1, 0]

    batch = BatchStateVector(reshape(copy(input), 2, 1))
    @test probabilities(batch)[1, 1] == weight
    @test measure!(batch, 1; auto_reset=false, rng) == ([0], [weight])
    @test vec(storage(batch)) == Float32[1, 0]

    circuit = QCircuit([QMeasure(1; auto_reset=false)])
    result = execute(circuit, StateVector(input); shots=1, rng)
    @test only(result.samples) == 0
    @test only(only(result.measurements)).probability == weight
end

@testset "In-place measurement agrees with explicit projection and reset" begin
    rng = MersenneTwister(144)
    v = normalize(randn(rng, ComplexF64, 16))
    w = normalize(randn(rng, ComplexF64, 16))
    ρ = 0.7 * (v * v') + 0.3 * (w * w')
    for position in 1:4, outcome in 0:1, reset in (false, true)
        local_map = zeros(Float64, 2, 2)
        local_map[(reset ? 0 : outcome)+1, outcome+1] = 1
        P = kron(Matrix{Float64}(I, 2^(4-position), 2^(4-position)), local_map,
                 Matrix{Float64}(I, 2^(position-1), 2^(position-1)))
        draw = outcome == 0 ? ZeroMeasurementRNG() : RareMeasurementRNG()

        state = StateVector(v; copy=true)
        expected = P * v
        probability = sum(abs2, expected)
        actual_outcome, actual_probability = measure!(state, position; auto_reset=reset, rng=draw)
        @test actual_outcome == outcome
        @test actual_probability ≈ probability
        @test storage(state) ≈ expected / sqrt(probability)

        expected_density = P * ρ * P'
        probability = real(tr(expected_density))
        state = DensityMatrix(ρ; copy=true)
        actual_outcome, actual_probability = measure!(state, position; auto_reset=reset, rng=draw)
        @test actual_outcome == outcome
        @test actual_probability ≈ probability
        @test storage(state) ≈ expected_density / probability

        batch = BatchDensityMatrix(cat(ρ, ρ; dims=3))
        outcomes, weights = measure!(batch, position; auto_reset=reset, rng=draw)
        @test outcomes == [outcome, outcome]
        @test weights ≈ [probability, probability]
        @test all(sample -> sample ≈ expected_density / probability, eachslice(storage(batch); dims=3))
    end

    tiny = nextfloat(0.0)
    density = ComplexF64[tiny 0; 0 1]
    state = DensityMatrix(density; copy=true)
    @test measure!(state, 1; rng=ZeroMeasurementRNG()) == (0, tiny)
    @test storage(state) ≈ ComplexF64[1 0; 0 0]
    batch = BatchDensityMatrix(reshape(copy(density), 2, 2, 1))
    @test measure!(batch, 1; rng=ZeroMeasurementRNG()) == ([0], [tiny])
    @test storage(batch)[:, :, 1] ≈ ComplexF64[1 0; 0 0]

    batch = BatchDensityMatrix(reshape(copy(density), 2, 2, 1))
    measured, outcomes, weights = measure(batch, 1; rng=ZeroMeasurementRNG())
    @test outcomes == [0] && weights == [tiny]
    @test only(storage(measured)) ≈ 1
    reduced, weights = post_select(batch, 1, 0)
    @test weights == [tiny]
    @test only(storage(reduced)) ≈ 1
    @test storage(batch)[:, :, 1] == density
end

@testset "Subnormal measurement weights still produce normalized states" begin
    initial = [2e-162, 1.0]
    rng = ZeroMeasurementRNG()
    w = nextfloat(0.0)
    state = StateVector(copy(initial))
    selected, outcome, weight = measure(state, 1; rng)
    @test outcome == 0 && weight == w
    @test norm(selected) ≈ 1
    @test measure!(state, 1; rng) == (0, w)
    @test norm(state) ≈ 1

    batch = BatchStateVector(hcat(initial, initial))
    selected, outcomes, weights = measure(batch, 1; rng)
    @test outcomes == [0, 0] && weights == [w, w]
    @test storage(selected) ≈ [1.0 1.0]
    @test measure!(batch, 1; rng) == ([0, 0], [w, w])
    @test storage(batch) ≈ [1.0 1.0; 0.0 0.0]
end

@testset "Density resets preserve coherences across column partitions" begin
    input = zeros(ComplexF64, 512)
    input[[1, 5, 257, 261]] .= [1, 2, 1, 3im]
    normalize!(input)
    state = DensityMatrix(StateVector(input))
    outcome, p = measure!(state, 3; rng=RareMeasurementRNG())
    @test outcome == 1
    @test p ≈ 13 / 15

    expected = zeros(ComplexF64, 512)
    expected[[1, 257]] .= [2, 3im] / sqrt(13)
    @test storage(state) ≈ expected * expected'
end

@testset "Scalar measurement validates and normalizes both outcomes" begin
    input = Float32[sqrt(1 - 1e-6), sqrt(1e-6)]
    for state in (StateVector(input; copy=true), DensityMatrix(StateVector(input)))
        expected = probabilities(state)[2]
        outcome, probability = measure!(state, 1; auto_reset=false, rng=RareMeasurementRNG())
        @test outcome == 1
        @test probability ≈ expected
        @test probabilities(state) ≈ [0, 1]
    end
    state = StateVector(input)
    collapsed, outcome, probability = measure(state, 1; rng=RareMeasurementRNG())
    @test outcome == 1 && probability ≈ probabilities(state)[2]
    @test norm(collapsed) ≈ 1
    for state in (StateVector(zeros(2)), DensityMatrix(zeros(2, 2)))
        rng = Xoshiro(2)
        before = copy(rng)
        @test_throws ArgumentError measure!(state, 1; rng)
        @test all(iszero, storage(state))
        @test rand(rng) == rand(before)
    end
end




