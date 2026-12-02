using Test, Random, MOSSQuantum

module ShotExecutionBackendFixture
using MOSSQuantum, Random
struct ProbeBackend <: AbstractBackend
    reads::Base.RefValue{Int}
    malformed::Symbol
end

# An independent backend that deliberately has no probability-table path.
struct DirectBackend <: AbstractBackend
    validations::Base.RefValue{Int}
end
struct DirectSampler <: AbstractVector{Int}
    state::StateVector
    qubits::Vector{Int}
end
Base.size(s::DirectSampler) = (length(s.qubits),)
Base.getindex(s::DirectSampler, index::Int) = s.qubits[index]
MOSSQuantum.supports(::DirectBackend, ::QCircuit, ::StateVector; action=:apply) = action === :apply
MOSSQuantum.probabilities(::DirectBackend, ::StateVector; qubits=()) = error("probability table requested")
function MOSSQuantum.validate_terminal_sampling(b::DirectBackend, state::StateVector, qubits)
    b.validations[] += 1
    probabilities(CPUBackend(), state; qubits=())
    return nothing
end
MOSSQuantum.prepare_terminal_sampling(::DirectBackend, state::StateVector, qubits) =
    DirectSampler(state, collect(qubits))
function MOSSQuantum.draw_terminal_samples(rng::AbstractRNG, sampler::DirectSampler, shots::Integer)
    distribution = probabilities(CPUBackend(), sampler.state; qubits=sampler.qubits)
    return BitMatrix(MOSSQuantum._draw_samples!(Matrix{Int}(undef, shots, length(sampler.qubits)),
                                                rng, distribution, shots, length(sampler.qubits)))
end
MOSSQuantum.supports(::ProbeBackend, ::QCircuit, ::StateVector; action=:apply) = action === :apply
function MOSSQuantum.probabilities(b::ProbeBackend, state::StateVector; qubits=1:nqubits(state))
    b.reads[] += 1
    b.malformed === :complex && return ComplexF64[1, 0]
    b.malformed === :shape && return [0.5, 0.25, 0.25]
    return probabilities(CPUBackend(), state; qubits=qubits)
end
end

@testset "Terminal sampler extension" begin
    chosen = ShotExecutionBackendFixture.DirectBackend(Ref(0))
    state = StateVector(2)
    result = execute(QCircuit(), state; shots=12, backend=chosen, qubits=[2,1],
                     rng=MersenneTwister(10))
    @test result.counts == Dict("00" => 12)
    @test chosen.validations[] > 0
    @test execute(QCircuit(), state; shots=0, backend=chosen).shots == 0
    readout = ReadoutError(2; p0_to_1=1.0, p1_to_0=1.0)
    @test execute(QCircuit(), state; shots=12, backend=chosen, qubits=[2,1],
                  readout=readout).counts == Dict("10" => 12)
    @test execute(QCircuit(), state; shots=12, backend=chosen, qubits=[2,1],
                  result=:counts).counts == Dict("00" => 12)
    @test execute(QCircuit(), state; shots=12, backend=chosen, qubits=[2,1],
                  readout=readout, result=:counts).counts == Dict("10" => 12)
    @test estimate(QubitsTerm(1=>"Z"), state; shots=10, backend=chosen).value == 1
end

@testset "Terminal histogram handles bit matrices and word boundaries" begin
    for width in (0, 4, 8sizeof(UInt), 8sizeof(UInt) + 1)
        draws = falses(3, width)
        if width > 0
            draws[1, 1] = true
            draws[2:end, end] .= true
        end
        labels = [join(Int.(row)) for row in eachrow(draws)]
        expected = Dict(label => count(==(label), labels) for label in labels)
        @test MOSSQuantum._sample_counts(Matrix{Int}(draws)) == expected
        @test MOSSQuantum._sample_counts(draws) == expected
    end
end

@testset "Dense terminal counts reuse the sample stream" begin
    circuit = QCircuit([HGate(1), HGate(3), CNOTGate(1, 2)])
    pure = circuit * StateVector(3)
    batch = BatchStateVector(hcat(storage(pure), storage(StateVector(3))))
    states = (pure, DensityMatrix(pure), batch, BatchDensityMatrix(batch),
              BatchStateVector(3, 0), BatchDensityMatrix(3, 0))
    for state in states, qubits in ((3, 1), (2, 3, 1), ()), shots in (0, 37)
        sample_rng, count_rng = Xoshiro(71), Xoshiro(71)
        draws = sample(sample_rng, state, shots; qubits)
        expected = ndims(draws) == 2 ? MOSSQuantum._sample_counts(draws) :
            [MOSSQuantum._sample_counts(view(draws, :, :, i)) for i in axes(draws, 3)]
        @test counts(count_rng, state, shots; qubits) == expected
        @test rand(count_rng) == rand(sample_rng)
    end

    error_model = ReadoutError(1; p0_to_1=1.0, p1_to_0=1.0)
    @test counts(Xoshiro(71), StateVector(1), 4; readout=error_model) == Dict("1" => 4)
    @test_throws ArgumentError counts(Xoshiro(71), StateVector([2.0, 0]), 0)
    @test_throws ArgumentError counts(Xoshiro(71), pure, 0; qubits=(2, 2))
    @test_throws ArgumentError counts(Xoshiro(71), pure, -1)
end

@testset "Dense terminal counts avoid allocating shot matrices" begin
    state, batch, rng = StateVector(12), BatchStateVector(12, 3), Xoshiro(51)
    counts(rng, state, 2)
    counts(rng, batch, 2)
    @test (@allocated counts(rng, state, 10_000)) < 500_000
    @test (@allocated counts(rng, batch, 10_000)) < 650_000
end

@testset "Full deterministic execution avoids per-shot histogram allocation" begin
    circuit, state, rng = QCircuit(), StateVector(12), Xoshiro(1)
    execute(circuit, state; shots=10, rng)
    execute(circuit, state; shots=10, qubits=(), rng)
    metadata_bytes = @allocated execute(circuit, state; shots=10_000, qubits=(), rng)
    full_bytes = @allocated execute(circuit, state; shots=10_000, rng)
    @test full_bytes - metadata_bytes < 1_500_000
end

@testset "CPU terminal preflight avoids an outcome table" begin
    backend, state, qubits = CPUBackend(), StateVector(12), 1:12
    @test MOSSQuantum.validate_terminal_sampling(backend, state, qubits) === nothing
    @test (@allocated MOSSQuantum.validate_terminal_sampling(backend, state, qubits)) < 4096
    @test_throws ArgumentError MOSSQuantum.validate_terminal_sampling(backend, state, [1, 1])
    storage(state)[1] = 0
    @test_throws ArgumentError MOSSQuantum.validate_terminal_sampling(backend, state, qubits)
end

@testset "Circuit shots and terminal readout" begin
    bell = QCircuit([HGate(1), CNOTGate(1, 2)])
    initial = StateVector(2)
    before = copy(initial)
    result = execute(bell, initial; shots=128, rng=MersenneTwister(51))
    @test result.shots == 128
    @test result.qubits == [1, 2]
    @test all(result.accepted)
    @test all(isempty, result.measurements)
    @test result.samples[:, 1] == result.samples[:, 2]
    @test sum(values(result.counts)) == 128
    @test result.samples == sample(MersenneTwister(51), bell * initial, 128)
    @test result.samples == sample(MersenneTwister(51), bell, initial, 128)
    @test result.counts == counts(bell, initial, 128; rng=MersenneTwister(51))
    @test initial == before
    @test execute(QCircuit(), onehot_encoding([1, 0]); shots=4, qubits=[2, 1]).counts == Dict("01" => 4)
    @test execute(bell, DensityMatrix(initial); shots=128, rng=MersenneTwister(51)).samples == result.samples
    noisy = QCircuit([XGate(1), AmplitudeDamping(1; γ=1)])
    @test execute(noisy, StateVector(1); shots=32).counts == Dict("0" => 32)
end

@testset "Shot execution respects selected backend and register contract" begin
    fixture = ShotExecutionBackendFixture
    chosen = fixture.ProbeBackend(Ref(0), :none)
    @test execute(QCircuit(), StateVector(1); shots=4, backend=chosen).counts == Dict("0" => 4)
    @test chosen.reads[] == 2
    # The backend claims circuit support, but the shot protocol itself cannot
    # preserve its output columns if a measurement removes a qubit.
    @test_throws UnsupportedOperation execute(QCircuit([QCircuit([QMeasure(1; keep=false)])]),
        StateVector(1); shots=4, backend=chosen)
    @test_throws ArgumentError execute(QCircuit(), StateVector(1); shots=4,
        backend=fixture.ProbeBackend(Ref(0), :complex))
    @test_throws DimensionMismatch execute(QCircuit(), StateVector(1); shots=4,
        backend=fixture.ProbeBackend(Ref(0), :shape))
end

@testset "Each shot replays intermediate measurements" begin
    inner = QCircuit([HGate(1), QMeasure(1; auto_reset=false)])
    circuit = QCircuit([inner, XGate(1), QMeasure(1; auto_reset=false)])
    initial = StateVector(1)
    before = copy(initial)
    result = execute(circuit, initial; shots=256, rng=MersenneTwister(72))
    @test length(result.measurements) == 256
    first_outcomes = [records[1].outcome for records in result.measurements]
    @test Set(first_outcomes) == Set([0, 1])
    @test all(length(records) == 2 for records in result.measurements)
    @test all(records[2].outcome == 1 - records[1].outcome for records in result.measurements)
    @test result.samples[:, 1] == 1 .- first_outcomes
    @test all(records[1].probability ≈ 0.5 for records in result.measurements)
    @test all(records[2].probability ≈ 1 for records in result.measurements)
    @test result.samples == execute(circuit, initial; shots=256, rng=MersenneTwister(72)).samples
    @test initial == before
    reset_circuit = QCircuit([HGate(1), QMeasure(1; auto_reset=true)])
    reset_result = execute(reset_circuit, initial; shots=256, rng=MersenneTwister(21))
    @test reset_result.counts == Dict("0" => 256)
    @test Set(records[1].outcome for records in reset_result.measurements) == Set([0, 1])
end

@testset "Post-selection consumes attempted shots" begin
    selection = QCircuit([HGate(1), CNOTGate(1, 2),
                          QCircuit([QSelect(1, 1), XGate(2)]),
                          QMeasure(2; auto_reset=false)])
    for initial in (StateVector(2), DensityMatrix(2))
        before = copy(initial)
        result = execute(selection, initial; shots=256, rng=MersenneTwister(83))
        accepted = count(result.accepted)
        @test 0 < accepted < result.shots == 256
        @test size(result.samples) == (accepted, 2)
        @test result.counts == Dict("10" => accepted)
        @test length(result.measurements) == 256
        @test all(result.accepted[i] == (records[1].outcome == 1)
                  for (i, records) in enumerate(result.measurements))
        @test all(length(records) == (result.accepted[i] ? 2 : 1)
                  for (i, records) in enumerate(result.measurements))
        @test all(records[1].kind == :postselection for records in result.measurements)
        @test initial == before
    end
    impossible = execute(QCircuit([QSelect(1, 1)]), StateVector(1); shots=10)
    @test !any(impossible.accepted)
    @test size(impossible.samples) == (0, 1)
    @test isempty(impossible.counts)
end

@testset "Shot boundaries and batches" begin
    @test execute(QCircuit(), StateVector(0); shots=3).counts == Dict("" => 3)
    empty = execute(QCircuit(), StateVector(2); shots=0)
    @test size(empty.samples) == (0, 2)
    @test isempty(empty.measurements)
    @test isempty(empty.accepted)
    @test isempty(empty.counts)
    registers = execute(QCircuit(), StateVector(1); shots=2).classical
    registers[1][:sample] = 1
    @test isempty(registers[2])
    @test registers[1].values !== registers[1].physical
    @test_throws ArgumentError execute(QCircuit(), StateVector(1); shots=-1)
    @test_throws ArgumentError execute(QCircuit(), StateVector(1); shots=true)
    @test_throws ArgumentError execute(QCircuit(), StateVector([2.0, 0]); shots=0)
    @test_throws ArgumentError execute(QCircuit(), StateVector(1); shots=1, qubits=[1, 1])
    @test_throws ArgumentError execute(QCircuit([XGate(2)]), StateVector(1); shots=1)
    @test_throws UnsupportedOperation execute(QCircuit([QMeasure(1; keep=false)]), StateVector(1); shots=1)
    pure = BatchStateVector([onehot_encoding([0]), onehot_encoding([1])])
    for batch in (pure, BatchDensityMatrix(pure))
        results = execute(QCircuit(), batch; shots=4)
        @test length(results) == 2
        @test results[1].counts == Dict("0" => 4)
        @test results[2].counts == Dict("1" => 4)
        @test counts(QCircuit(), batch, 4) == [Dict("0" => 4), Dict("1" => 4)]
    end
    @test isempty(execute(QCircuit(), BatchStateVector(1, 0); shots=2))
    @test_throws ArgumentError execute(QCircuit(), BatchStateVector(1, 0); shots=-1)
end

@testset "Terminal sampler retains its cumulative distribution" begin
    cpu = CPUBackend()
    state = StateVector(13)
    sampler = prepare_terminal_sampling(cpu, state, 1:13)
    rng = Xoshiro(17)
    @test draw_terminal_samples(rng, sampler, 2) == zeros(Int, 2, 13)
    @test (@allocated draw_terminal_samples(rng, sampler, 2)) < 2^13 * sizeof(Float64)
end
