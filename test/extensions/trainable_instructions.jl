# The main suite loads the external fixture module directly; separate package
# verification develops MOSSQuantum into the fixture's own independent environment.
include(joinpath(@__DIR__, "..", "fixtures", "MOSSQuantumDemoGates", "src", "MOSSQuantumDemoGates.jl"))
include(joinpath(@__DIR__, "..", "fixtures", "MOSSQuantumDemoGates", "test", "contract_checks.jl"))
DemoGateContractChecks.run(MOSSQuantumDemoGates.DemoRotation)

MOSSQuantum.parameter_shift_rule(::MOSSQuantumDemoGates.DemoRotation, ::Integer) =
    [(0.5, pi/2), (-0.5, -pi/2)]

@testset "Optimizer checks a named gate's shift rule at its initial value" begin
    gate = parameterize(MOSSQuantumDemoGates.DemoRotation(1, 0.0), Parameter(:theta))
    objective = ShotExpectationObjective(QCircuit([gate]), QubitsTerm(1 => Z), StateVector(1); shots=50)
    @test supports_gradient(ParameterShift(), objective, [0.3])
    result = MOSSQuantum.Optimization.minimize(objective, [0.3]; iterations=1, rng=Xoshiro(1))
    @test length(result.history) == 1
    @test result.shots == 200
end
