using Test, Random, MOSSQuantum

@testset "Static gate fusion during CPU execution" begin
    initial = rand_state(Xoshiro(21), 3)
    snapshot = copy(initial)
    rotation = RyGate(2, 0.19; isparas=true)
    circuit = QCircuit([HGate(3), CNOTGate(3, 1), TGate(1), rotation,
                        QCircuit([SGate(2), HGate(2)])])

    fused = MOSSQuantum._fuse_execution(circuit)
    @test length(fused) == 3
    @test fused[2] === rotation
    @test length(fused[3]) == 1
    for angle in (0.19, 0.7)
        reset_parameters!(circuit, [angle])
        expected = simulate(circuit, initial).state
        @test simulate(circuit, initial; fusion=true).state ≈ expected
        for result in (:full, :counts)
            run(fusion) = execute(circuit, initial; shots=96, qubits=[3, 1], result,
                                  rng=Xoshiro(4), fusion)
            @test run(true).counts == run(false).counts
        end
    end
    @test initial == snapshot
    @test length(circuit) == 5

    for mode in (:simulate, :execute)
        @test execution_capability(circuit, initial; mode, fusion=true).status === :supported
        @test execution_capability(circuit, DensityMatrix(initial); mode, fusion=true).status === :unsupported
    end
    @test execution_capability(circuit, initial; mode=:apply, fusion=true).status === :unsupported

    # Keep the existing promotion and per-gate normalization rules for mixed precision.
    low_precision = QuantumGate(1, Float32.(H))
    mixed = QCircuit([HGate(1), low_precision, SGate(1), TGate(1)])
    @test MOSSQuantum._fuse_execution(mixed)[2] === low_precision
    for T in (Float32, Float64)
        state = StateVector(T, 1)
        opt = simulate(mixed, state; fusion=true).state
        ref = simulate(mixed, state).state
        @test typeof(opt) === typeof(ref) && opt ≈ ref
    end

    # The noisy/trajectory preflight sees the original gates, including invalid ones.
    model = NoiseModel(rules=[NoiseRule(XGate, g -> AmplitudeDamping(1; γ=1))])
    noisy = QCircuit([XGate(1), XGate(1), HGate(2), HGate(2)])
    for method in (DensityMatrixEvolution(), KrausTrajectory())
        for fusion in (false, true)
            s = StateVector(2)
            @test probabilities(simulate(noisy, s; noise_model=model, method, fusion).state) ≈ [1,0,0,0] atol=1e-12
            @test execute(noisy, s; noise_model=model, method, fusion, shots=12).counts == Dict("00"=>12)
        end
    end
    # If fusion ran before expansion, the rule would miss the first X and return |0>.
    before = NoiseModel(rules=[NoiseRule(XGate, g -> ResetChannel(1); when=:before)])
    @test execute(noisy, StateVector(2); shots=12, noise_model=before, fusion=true).counts == Dict("10"=>12)
    bad = QCircuit([QuantumGate(1, 2X), QuantumGate(1, X/2)])
    @test_throws ArgumentError execute(bad, StateVector(1); shots=0, method=KrausTrajectory(), fusion=true)
    @test_throws ArgumentError simulate(QCircuit([CNOTGate(1,1), HGate(1)]), StateVector(1); fusion=true)

    measured = QCircuit([HGate(1), TGate(1), QMeasure(1; auto_reset=false),
                         HGate(2), TGate(2), QSelect(2,1), XGate(1), SGate(1)])
    s = StateVector(2)
    for result in (:full, :counts)
        options = (; shots=96, result)
        ref = execute(measured, s; options..., rng=Xoshiro(5))
        opt = execute(measured, s; options..., rng=Xoshiro(5), fusion=true)
        @test ref.counts == opt.counts
        @test 0 < sum(values(opt.counts)) < 96
        if result === :full
            @test ref.samples == opt.samples && ref.accepted == opt.accepted
            @test [[r.outcome for r in row] for row in ref.measurements] ==
                  [[r.outcome for r in row] for row in opt.measurements]
        end
    end
    ref = simulate(measured, s; rng=Xoshiro(7))
    opt = simulate(measured, s; rng=Xoshiro(7), fusion=true)
    @test ref.state ≈ opt.state
    @test getproperty.(ref.measurements,:probability) ≈ getproperty.(opt.measurements,:probability)

    dynamic = QCircuit([HGate(1), SGate(1), QMeasure(1; key=:m), Conditional(:m, XGate(2)),
                        HGate(2), ZGate(2)])
    for seed in 1:4
        ref = simulate(dynamic, s; rng=Xoshiro(seed))
        opt = simulate(dynamic, s; rng=Xoshiro(seed), fusion=true)
        @test ref.classical == opt.classical && ref.state ≈ opt.state
    end
    for state in (DensityMatrix(2), rand_batch(Xoshiro(8), 2, 2))
        @test_throws ArgumentError simulate(circuit, state; fusion=true)
        @test_throws ArgumentError execute(circuit, state; shots=0, fusion=true)
    end
end

@testset "Caller-selected static fusion width" begin
    circuit = QCircuit()
    for q in (6, 2, 5, 1, 4)
        push!(circuit, HGate(q))
        push!(circuit, TGate(q))
    end
    state = rand_state(Xoshiro(73), 6)
    expected = simulate(circuit, state).state
    prepare(width) = MOSSQuantum.Utilities.fuse_gates(circuit, CPUBackend(); max_qubits=width)
    for width in 1:5
        fused = prepare(width)
        @test length(fused) == cld(5, width)
        @test maximum(nqubits, fused) == width
        reference = simulate(fused, state).state
        actual = simulate(circuit, state; fusion=true, max_qubits=width).state
        @test actual ≈ expected
        @test storage(actual) == storage(reference)
        for result in (:full, :counts)
            shots(c; kw...) = execute(c, state; shots=64, result, rng=Xoshiro(22), kw...).counts
            @test shots(circuit; fusion=true, max_qubits=width) == shots(fused)
        end
        @test execution_capability(circuit, state; fusion=true, max_qubits=width).status === :supported
    end
    @test length(MOSSQuantum.Utilities.fuse_gates(circuit, CPUBackend())) == length(prepare(2))
    @test storage(simulate(circuit, state; max_qubits=5).state) == storage(expected)

    measured = QCircuit([QMeasure(3; auto_reset=false), circuit])
    for method in (DensityMatrixEvolution(), KrausTrajectory())
        options = (; method, fusion=true, max_qubits=5)
        @test simulate(measured, state; options..., rng=Xoshiro(5)).state ≈
              simulate(measured, state; method, rng=Xoshiro(5)).state
        @test execute(measured, state; options..., rng=Xoshiro(5), shots=32).samples ==
              execute(measured, state; method, rng=Xoshiro(5), shots=32).samples
    end
    noisy = QCircuit([AmplitudeDamping(3; γ=0.2), circuit])
    @test simulate(noisy, state; fusion=true, max_qubits=5).state ≈ simulate(noisy, state).state

    low = QuantumGate(1, Float32.(H))
    mixed = QCircuit([HGate(1), low, TGate(1)])
    @test MOSSQuantum.Utilities.fuse_gates(mixed, CPUBackend(); max_qubits=5)[2] === low
    for bad in (0, 6)
        @test_throws ArgumentError prepare(bad)
        for enabled in (false, true)
            opts = (; fusion=enabled, max_qubits=bad)
            @test_throws ArgumentError simulate(circuit, state; opts...)
            @test_throws ArgumentError execute(circuit, state; opts..., shots=0)
            @test execution_capability(circuit, state; opts...).status === :unsupported
        end
    end
end
