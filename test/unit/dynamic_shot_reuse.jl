using Test, Random, MOSSQuantum

function _independent_shots(execute_one, count, rng)
    results = [execute_one(rng) for _ in 1:count]
    return (samples=reduce(vcat, (r.samples for r in results)),
            measurements=reduce(vcat, (r.measurements for r in results)),
            accepted=reduce(vcat, (r.accepted for r in results)),
            classical=reduce(vcat, (r.classical for r in results)))
end

function _check_independent_shots(actual, reference)
    @test actual.samples == reference.samples
    @test actual.measurements == reference.measurements
    @test actual.accepted == reference.accepted
    @test actual.classical == reference.classical
end

@testset "Dynamic shot reuse preserves seeded independent attempts" begin
    prefix = QCircuit([HGate(1), QCircuit([SGate(1), CNOTGate(1, 2)])])
    real_prefix = QCircuit([HGate(1), QCircuit([HGate(3), CNOTGate(1, 2)])])
    suffix = QCircuit([QMeasure(1; auto_reset=false), YGate(3), QSelect(2, 1), HGate(3)])
    circuit = QCircuit([prefix, suffix])
    feedback = QCircuit([real_prefix, QMeasure(1; key=:first, auto_reset=false),
                        Conditional(:first, YGate(3); otherwise=XGate(3)),
                        QSelect(2, 1), HGate(3)])
    readout = ReadoutError(1; p0_to_1=0.17, p1_to_0=0.23, scope=:all)
    input = StateVector(Float64, 3)
    shots = 31
    qubits = [3, 1, 2]
    for (initial, fusion) in ((input, false), (input, true), (DensityMatrix(input), false))
        original = copy(initial)
        rng, reference_rng = Xoshiro(117), Xoshiro(117)
        reference = _independent_shots(shots, reference_rng) do r
            execute(circuit, initial; shots=1, qubits, rng=r, fusion)
        end
        actual = execute(circuit, initial; shots, qubits, rng, fusion)
        _check_independent_shots(actual, reference)
        @test rand(rng) == rand(reference_rng)
        @test 0 < count(actual.accepted) < shots
        @test initial == original

        rng, reference_rng = Xoshiro(126), Xoshiro(126)
        reference = _independent_shots(shots, reference_rng) do r
            execute(feedback, initial; shots=1, qubits, rng=r, readout, fusion)
        end
        actual = execute(feedback, initial; shots, qubits, rng, readout, fusion, chunk_size=7)
        _check_independent_shots(actual, reference)
        @test rand(rng) == rand(reference_rng)
        @test initial == original
        if !fusion
            plan = bind_execution(prepare_execution(feedback, initial; qubits, readout))
            prepared = execute(plan; shots, rng=Xoshiro(126), chunk_size=8)
            _check_independent_shots(prepared, reference)
        end
    end
end

function _dynamic_shot_allocations()
    initial = StateVector(12)
    prefix = QCircuit([HGate(1), HGate(7), CNOTGate(1, 9)])
    circuit = QCircuit([prefix, QMeasure(1; auto_reset=false), HGate(3)])
    shots = 64
    qubits = [3, 1, 9]
    run() = execute(circuit, initial; shots, qubits, rng=Xoshiro(15))
    run()
    return (@allocated run()), sizeof(storage(initial)) * shots
end

@testset "Dynamic shots reuse dense state storage" begin
    allocated, replayed_bytes = _dynamic_shot_allocations()
    @test allocated < replayed_bytes ÷ 2
end

@testset "Kraus prefix reuse keeps mixed-precision trajectory draws" begin
    prefix = QCircuit([RyGate(1, 0.71), HGate(2), QCircuit([SGate(2), CNOTGate(1, 3)])])
    suffix = QCircuit([AmplitudeDamping(1; γ=0.31), QMeasure(1; key=:m, auto_reset=false),
                       Conditional(:m, XGate(2)), QSelect(2, 0)])
    circuit = QCircuit([prefix, suffix])
    initial = StateVector(Float32, 3)
    original = copy(initial)
    method = KrausTrajectory()
    shots = 39
    qubits = [3, 1]
    reference_rng = Xoshiro(87)
    reference = _independent_shots(shots, reference_rng) do r
        execute(circuit, initial; shots=1, qubits, method, rng=r)
    end
    bound = bind_execution(prepare_execution(circuit, initial; qubits, method))
    workspace = ExecutionWorkspace(bound)
    for parallel in (false, true)
        rng = Xoshiro(87)
        actual = execute(bound; shots, rng, parallel, workspace, chunk_size=9)
        _check_independent_shots(actual, reference)
        @test rand(rng) == rand(copy(reference_rng))
    end
    @test initial == original
end

module ShotStateOwnershipFixture
using MOSSQuantum

struct RetainingGate <: Gate{1}
    pos::NTuple{1,Int}
    states::Vector{StateVector}
end
MOSSQuantum.mat(::RetainingGate) = [1.0 0; 0 1.0]

function MOSSQuantum.apply!(::CPUBackend, gate::RetainingGate, state::StateVector)
    push!(gate.states, state)
    return state
end
end

@testset "External gates receive independent shot states" begin
    for result in (:full, :counts)
        gate = ShotStateOwnershipFixture.RetainingGate((1,), StateVector[])
        circuit = QCircuit([HGate(1), gate, QMeasure(1; auto_reset=false)])
        execute(circuit, StateVector(1); shots=8, result, rng=Xoshiro(8))
        @test length(gate.states) == 8
        @test allunique(objectid(storage(state)) for state in gate.states)
    end
end
