using Test, Random, MOSSQuantum

@testset "Finite-shot circuit expectations" begin
    z = QubitsTerm(1 => "Z")
    initial = StateVector(1)
    rotation = QCircuit([RyGate(1, 0.4)])
    prepared = rotation * initial
    from_state = estimate(z, prepared; shots=1000, rng=MersenneTwister(61))
    from_circuit = estimate(z, rotation, initial; shots=1000, rng=MersenneTwister(61))
    @test from_circuit.value == from_state.value
    @test from_circuit.variance == from_state.variance
    @test initial == StateVector(1)
    noisy = QCircuit([XGate(1), AmplitudeDamping(1; γ=1)])
    @test estimate(z, noisy, initial; shots=17).value == 1

    # The last Z measurement must average over independent intermediate
    # measurements, rather than sample one already collapsed trajectory.
    measured = QCircuit([HGate(1), QMeasure(1; auto_reset=false)])
    result = estimate(z, measured, initial; shots=1024, rng=MersenneTwister(62))
    shots = execute(measured, initial; shots=1024, rng=MersenneTwister(62))
    energies = 1 .- 2 .* shots.samples[:, 1]
    mean = sum(energies) / length(energies)
    variance = sum(abs2(value - mean) for value in energies) / (length(energies) - 1)
    @test result.value ≈ mean
    @test result.variance ≈ variance / 1024
    @test -1 < result.value < 1
    @test result.stderr > 0
    @test result.shots == 1024
    @test estimate(z, QCircuit([HGate(1), QMeasure(1)]), initial; shots=17).value == 1

    mixed = DensityMatrix(ComplexF64[0.5 0; 0 0.5])
    result = estimate(z, measured, mixed; shots=1024, rng=MersenneTwister(63))
    @test abs(result.value) < 0.12
    @test result.variance > 0
    @test_throws ArgumentError estimate(z, QCircuit([QSelect(1, 0)]), initial; shots=10)
    @test_throws ArgumentError estimate(z, QCircuit([XGate(2)]), initial; shots=10)
    constant = QubitsTerm(Int[], Matrix{ComplexF64}[], 3.0)
    @test estimate(constant, measured, initial; shots=0).value == 3
    @test estimate(constant, measured, initial; shots=0).shots == 0
    @test_throws ArgumentError estimate(constant, measured, 2 * initial; shots=0)

    batch = BatchStateVector([onehot_encoding([0]), onehot_encoding([1])])
    for inputs in (batch, BatchDensityMatrix(batch))
        values = estimate(z, QCircuit([XGate(1)]), inputs; shots=11)
        @test getproperty.(values, :value) == [-1, 1]
        @test getproperty.(values, :shots) == [11, 11]
    end
    @test isempty(estimate(z, QCircuit(), BatchStateVector(1, 0); shots=2))
    @test_throws ArgumentError estimate(z, QCircuit(), BatchStateVector(1, 0); shots=1)
end

@testset "Finite-shot estimation with large Pauli coefficients" begin
    initial = StateVector(1)
    circuit = QCircuit()
    z = QubitsTerm(1 => "Z")
    identity_error = ReadoutError(1; p0_to_1=0.0, p1_to_0=0.0)
    fixed = estimate(1e200 * z, circuit, initial; shots=100,
        readout=[identity_error], rng=Xoshiro(2))
    @test fixed.value == 1e200
    @test only(fixed.groups).sample_variance == fixed.variance == 0.0

    readout = [ReadoutError(1; p0_to_1=0.01, p1_to_0=0.0)]
    shots = 256
    seed = 8
    counts = execute(circuit, initial; shots, readout, result=:counts, rng=Xoshiro(seed)).counts
    zero_weight = counts["0"]
    one_weight = counts["1"]
    coefficient = 3e154
    noisy = estimate(coefficient * z, circuit, initial; shots, readout, rng=Xoshiro(seed))
    expected = abs2(coefficient * (2 * sqrt((zero_weight / shots) * (one_weight / (shots - 1)))))
    @test isfinite(expected) && expected > 0
    @test noisy.value ≈ coefficient * ((zero_weight - one_weight) / shots)
    @test only(noisy.groups).sample_variance ≈ expected
    @test noisy.variance ≈ expected / shots

    biased = StateVector(sqrt.([0.99, 0.01]))
    counts = execute(circuit, biased; shots, result=:counts, rng=Xoshiro(seed)).counts
    zero_weight, one_weight = counts["0"], counts["1"]
    expected = abs2(coefficient * (2 * sqrt((zero_weight / shots) * (one_weight / (shots - 1)))))
    direct = estimate(coefficient * z, biased; shots, rng=Xoshiro(seed))
    plan = prepare_estimation(circuit, coefficient * z, biased)
    streamed = estimate(plan; shots, chunk_size=13, rng=Xoshiro(seed))
    @test isfinite(expected) && expected > 0
    @test direct.value ≈ coefficient * ((zero_weight - one_weight) / shots)
    @test only(direct.groups).sample_variance ≈ expected
    @test direct.variance ≈ expected / shots
    @test streamed.value == direct.value
    @test streamed.variance == direct.variance
end

@testset "Histogram variance retains subnormal values" begin
    nqubits = 8
    coefficient = 2e-162
    observable = sum(coefficient * QubitsTerm(q => "Z") for q in 1:nqubits)
    group = only(measurement_plan(observable).groups)
    counts = Dict{String,Int}(last(bitstring(outcome), nqubits) => 100
                             for outcome in 0:((1 << nqubits) - 1))
    shots = sum(values(counts))
    expected = Float64(nqubits * BigFloat(coefficient)^2 * shots / (shots - 1))
    @test expected > 0
    @test MOSSQuantum._group_estimate(group, counts).sample_variance == expected
end
