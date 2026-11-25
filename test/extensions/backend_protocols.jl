# Keep the normal test suite independent of package resolution. The same fixture
# is also tested with its own Project.toml in an isolated environment.
include(joinpath(@__DIR__, "..", "fixtures", "MOSSQuantumDemoBackend", "src", "MOSSQuantumDemoBackend.jl"))

module BackendContractFailures
import MOSSQuantum
import ..MOSSQuantumDemoBackend

struct BadReturn <: MOSSQuantum.AbstractInstruction end
MOSSQuantum.positions(::BadReturn) = ()
MOSSQuantum.supports(::MOSSQuantumDemoBackend.DemoBackend, ::BadReturn, ::MOSSQuantumDemoBackend.DemoState; action::Symbol=:apply) =
    action === :apply
MOSSQuantum.apply!(::MOSSQuantumDemoBackend.DemoBackend, ::BadReturn, ::MOSSQuantumDemoBackend.DemoState) = nothing

struct PreflightBackend <: MOSSQuantum.AbstractBackend end
struct MethodPreflightBackend <: MOSSQuantum.AbstractBackend end
const seen = Ref{Any}(nothing)
function MOSSQuantum.validate_backend_execution(::PreflightBackend, circuit::MOSSQuantum.QCircuit,
                                                state::MOSSQuantum.AbstractQuantumState; mode::Symbol=:apply)
    seen[] = (mode, circuit)
    throw(ArgumentError("preflight rejected circuit"))
end
MOSSQuantum.supports(::MethodPreflightBackend, ::MOSSQuantum.KrausTrajectory,
                     ::MOSSQuantum.AbstractQuantumState; action::Symbol=:apply) = action === :apply
function MOSSQuantum.validate_backend_execution(::MethodPreflightBackend, circuit::MOSSQuantum.QCircuit,
                                                state::MOSSQuantum.AbstractQuantumState, method; mode::Symbol=:apply)
    seen[] = (mode, circuit, method)
    throw(ArgumentError("preflight rejected circuit"))
end

struct RecordingBackend <: MOSSQuantum.AbstractBackend
    events::Vector{Symbol}
end
MOSSQuantum.supports(::RecordingBackend, ::Union{MOSSQuantum.Gate,MOSSQuantum.QMeasure},
                     ::MOSSQuantum.StateVector; action::Symbol=:apply) = action === :apply
function MOSSQuantum.apply!(backend::RecordingBackend, gate::MOSSQuantum.Gate, state::MOSSQuantum.StateVector)
    push!(backend.events, :gate)
    return MOSSQuantum.apply!(MOSSQuantum.CPUBackend(), gate, state)
end
MOSSQuantum.apply!(::RecordingBackend, ::MOSSQuantum.QCircuit, ::MOSSQuantum.StateVector) =
    error("the default simulation hook must retain per-instruction dispatch")
function MOSSQuantum.measure!(backend::RecordingBackend, state::MOSSQuantum.StateVector, position::Int;
                             auto_reset::Bool=true, rng)
    push!(backend.events, :measurement)
    return MOSSQuantum.measure!(MOSSQuantum.CPUBackend(), state, position; auto_reset, rng)
end

struct BadSimulationBackend <: MOSSQuantum.AbstractBackend end
MOSSQuantum.supports(::BadSimulationBackend, ::MOSSQuantum.QCircuit, ::MOSSQuantum.StateVector;
                     action::Symbol=:apply) = action === :apply
MOSSQuantum.simulate_circuit!(::BadSimulationBackend, ::MOSSQuantum.QCircuit, state, rng,
                             records::Vector{MOSSQuantum.MeasurementRecord}) = nothing
end

@testset "simulation hook preserves default dispatch and records" begin
    backend = BackendContractFailures.RecordingBackend(Symbol[])
    initial = StateVector(1)
    rng = MersenneTwister(781)
    untouched = copy(rng)
    gates = QCircuit([HGate(1), QCircuit([XGate(1)])])
    result = simulate(gates, initial; backend, rng)
    @test backend.events == [:gate, :gate]
    @test result.state ≈ gates * initial
    @test initial == StateVector(1)
    @test isempty(result.measurements)
    @test rand(rng) == rand(untouched)

    empty!(backend.events)
    circuit = QCircuit([HGate(1), QCircuit([QMeasure(1; auto_reset=false), XGate(1)]),
                        QMeasure(1; auto_reset=false)])
    rng, reference_rng = MersenneTwister(782), MersenneTwister(782)
    result = simulate(circuit, initial; backend, rng)
    reference = simulate(circuit, initial; rng=reference_rng)
    @test backend.events == [:gate, :measurement, :gate, :measurement]
    @test result.state ≈ reference.state
    @test getproperty.(result.measurements, :outcome) == getproperty.(reference.measurements, :outcome)
    @test getproperty.(result.measurements, :probability) ≈ getproperty.(reference.measurements, :probability)
    @test getproperty.(result.measurements, :position) == [1, 1]
    @test rand(rng) == rand(reference_rng)
    @test initial == StateVector(1)
    @test_throws ArgumentError simulate(QCircuit(), initial; backend=BackendContractFailures.BadSimulationBackend())
end

@testset "backend preflight hook" begin
    b = BackendContractFailures.PreflightBackend()
    state = StateVector(1)
    before = copy(storage(state))
    circuit = QCircuit([HGate(1), QSelect(1)])
    for (mode, run) in ((:apply, () -> apply!(b, circuit, state)),
                        (:simulate, () -> simulate(circuit, state; backend=b)),
                        (:execute, () -> execute(circuit, state; backend=b, shots=1)))
        @test_throws ArgumentError run()
        @test BackendContractFailures.seen[] == (mode, circuit)
        @test storage(state) == before
    end
    b = BackendContractFailures.MethodPreflightBackend()
    empty_circuit = QCircuit()
    method = KrausTrajectory()
    for (mode, run) in ((:simulate, () -> simulate(empty_circuit, state; backend=b, method)),
                        (:execute, () -> execute(empty_circuit, state; backend=b, method, shots=1)))
        @test_throws ArgumentError run()
        @test BackendContractFailures.seen[] == (mode, empty_circuit, method)
    end
end

@testset "public backend and instruction protocols" begin
    cpu = CPUBackend()
    state = StateVector(3)
    @test state isa AbstractQuantumState
    @test DensityMatrix(1) isa AbstractQuantumState
    @test BatchStateVector(1, 2) isa AbstractQuantumState
    @test MOSSQuantum.backend(state) isa CPUBackend
    @test supports(cpu, HGate(1), state)
    @test supports(cpu, ZGate(1), state; action=:expectation)
    @test !supports(cpu, HGate(1), state; action=:gradient)
    @test apply!(cpu, XGate(2), state) === state
    @test expectation(cpu, ZGate(2), state) ≈ -1
    @test expectation(cpu, QubitsTerm(2 => "Z"), state) ≈ -1
    @test expectation(cpu, Matrix{Float64}(I, 8, 8), BatchStateVector(3, 2)) ≈ [1, 1]
    @test_throws ArgumentError apply!(cpu, XGate(4), state)
    @test_throws ArgumentError expectation(cpu, ZGate(4), state)
    @test_throws DimensionMismatch expectation(cpu, ones(2, 2), state)
    @test_throws UnsupportedOperation expectation(cpu, ZGate(1), DensityMatrix(1))
    @test_throws UnsupportedOperation apply!(cpu, QSelect(1), DensityMatrix(1))
    @test !supports(cpu, QMeasure(1; keep=false), state)

    @test apply!(cpu, QCircuit(), state) === state
    measured = StateVector(1)
    metadata = apply!(cpu, QMeasure(1; auto_reset=false), measured)
    @test metadata == (0, 1.0)
    @test apply!(cpu, QCircuit([QMeasure(1), XGate(1)]), measured) === measured
    @test expectation(cpu, ZGate(1), measured) ≈ -1

    noisy = QCircuit([HGate(1), AmplitudeDamping(1; γ=0.1)])
    @test supports(cpu, noisy, StateVector(1))
    @test apply!(cpu, noisy, StateVector(1)) isa DensityMatrix
    invalid_after_noise = QCircuit([AmplitudeDamping(1; γ=0.1), QSelect(1)])
    @test !supports(cpu, invalid_after_noise, StateVector(1))
    @test_throws UnsupportedOperation apply!(cpu, invalid_after_noise, StateVector(1))
    nested_invalid = QCircuit([QCircuit([AmplitudeDamping(1; γ=0.1)]), QSelect(1)])
    @test !supports(cpu, nested_invalid, StateVector(1))

    large_gate = QuantumGate((1, 2, 3, 4, 5, 6), Matrix{Float64}(I, 64, 64))
    @test validate_positions(large_gate, 6) === nothing
    @test !supports(cpu, large_gate, StateVector(6))
    @test_throws UnsupportedOperation apply!(cpu, large_gate, StateVector(6))
    large_channel = QuantumMap((1, 2, 3), [Matrix{Float64}(I, 8, 8)])
    @test validate_positions(large_channel, 3) === nothing
    @test !supports(cpu, large_channel, state)
    @test_throws UnsupportedOperation apply!(cpu, large_channel, state)

    term = QubitsTerm(1 => "Z")
    @test !(term isa AbstractInstruction)
    @test_throws ArgumentError QCircuit([term])
    @test_throws ArgumentError push!(QCircuit(), term)
    circuit = QCircuit([XGate(1)])
    @test_throws ArgumentError setindex!(circuit, term, 1)
    @test_throws ArgumentError append!(circuit, [HGate(1), term])
    @test length(circuit) == 1
end

@testset "external implicit-state backend" begin
    DemoState = MOSSQuantumDemoBackend.DemoState
    DemoBackend = MOSSQuantumDemoBackend.DemoBackend
    DemoFlip = MOSSQuantumDemoBackend.DemoFlip
    state = DemoState(6)
    @test state isa AbstractQuantumState
    @test DemoFlip(1) isa AbstractInstruction
    @test MOSSQuantum.backend(state) isa DemoBackend
    @test !hasmethod(storage, Tuple{DemoState})
    @test !hasfield(DemoState, :data)
    @test copy(state).bits == state.bits
    @test copy(state).bits !== state.bits
    wide_state = DemoState(6)
    wide_operation = DemoFlip((1, 2, 3, 4, 5, 6))
    @test supports(MOSSQuantum.backend(wide_state), wide_operation, wide_state)
    @test apply!(wide_operation, wide_state).bits == trues(6)
    circuit = QCircuit([DemoFlip(1), XGate(6), QCircuit([DemoFlip(3)])])
    @test nparameters(circuit) == 0
    @test parameters(circuit) == []
    @test supports(MOSSQuantum.backend(state), circuit, state)
    @test apply!(circuit, state) === state
    @test state.bits == [true, false, true, false, false, true]
    @test expectation(ZGate(1), state) == -1
    @test expectation(MOSSQuantum.backend(state), ZGate(2), state) == 1
    @test_throws ArgumentError apply!(DemoFlip(7), state)
    @test !supports(CPUBackend(), DemoFlip(1), StateVector(1))
    @test !supports(MOSSQuantum.backend(state), HGate(1), state)
    @test !supports(MOSSQuantum.backend(state), AmplitudeDamping(1; γ=0.1), state)
    @test !supports(MOSSQuantum.backend(state), ZGate(1), state; action=:gradient)
    @test_throws UnsupportedOperation apply!(HGate(1), state)
    @test_throws UnsupportedOperation apply!(AmplitudeDamping(1; γ=0.1), state)
    @test_throws UnsupportedOperation expectation(XGate(1), state)
    @test_throws UnsupportedOperation apply!(CPUBackend(), DemoFlip(1), StateVector(1))
    @test_throws UnsupportedOperation expectation(CPUBackend(), ZGate(1), state)
    bad_circuit = QCircuit([DemoFlip(2), HGate(1)])
    before = copy(state.bits)
    @test_throws UnsupportedOperation apply!(bad_circuit, state)
    @test state.bits == before
    error = try
        apply!(HGate(1), state)
    catch caught
        caught
    end
    @test occursin("DemoBackend", sprint(showerror, error))
    @test occursin("HGate", sprint(showerror, error))

    bad_return = QCircuit([BackendContractFailures.BadReturn()])
    @test_throws ArgumentError apply!(bad_return, DemoState(1))
    @test_throws ArgumentError simulate(bad_return, DemoState(1))
end
