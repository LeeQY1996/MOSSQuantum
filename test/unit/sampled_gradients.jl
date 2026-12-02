using Random, LinearAlgebra

@testset "Large-angle rotation gradients" begin
    θ = 1e17
    single = ExpectationObjective(QCircuit([RyGate(1,0.;isparas=true)]),
                                  QubitsTerm(1=>Z), StateVector(1))
    controlled = ExpectationObjective(QCircuit([HGate(1),CRxGate(1,2,0.;isparas=true)]),
                                      QubitsTerm(1=>X), StateVector(2))
    for method in (AdjointGradient(), ParameterShift())
        @test last(value_and_gradient(method,single,[θ]))[1] ≈ -sin(θ) atol=1e-12
        @test last(value_and_gradient(method,controlled,[θ]))[1] ≈ -sin(θ/2)/2 atol=1e-12
    end
end

@testset "Exact parameter-shift and independent shared slots" begin
    for construct in (RxGate,RyGate,RzGate,PHASEGate), inverse in (false,true)
        g = construct(1,.0;isparas=true)
        circuit = QCircuit([RyGate(1,.41),inverse ? g' : g,RxGate(1,.28)])
        objective = ExpectationObjective(circuit,QubitsTerm(1=>Z)+.3QubitsTerm(1=>X),StateVector(1))
        x = [.43]
        result = estimate_gradient(ParameterShift(),objective,x)
        value,truth = value_and_gradient(AdjointGradient(),objective,x)
        @test result.value ≈ value
        @test result.gradient ≈ truth atol=1e-12
        @test result.shots==0 && result.evaluations==3
        @test result.stderr == [0]
    end
    for construct in (CRxGate,CRyGate,CRzGate,CPHASEGate), inverse in (false,true)
        g = construct(1,2,.0;isparas=true)
        c = QCircuit([RyGate(1,.71),RyGate(2,.51),g,RxGate(1,.31),RxGate(2,.28)])
        inverse && (c[3]=g')
        h = QubitsTerm(1=>X)+.3QubitsTerm(1=>Y,2=>Z)+.7QubitsTerm(2=>Y)
        objective = ExpectationObjective(c,h,StateVector(2))
        result = estimate_gradient(ParameterShift(),objective,[.43])
        _,truth = value_and_gradient(AdjointGradient(),objective,[.43])
        @test result.gradient ≈ truth atol=1e-12
        @test result.evaluations == (construct==CPHASEGate ? 3 : 5)
    end
    c = QCircuit([RyGate(1,0.;isparas=true),RyGate(1,0.;isparas=true)])
    map = ParameterMap([1,1])
    objective = ExpectationObjective(c,QubitsTerm(1=>Z),StateVector(1);parameter_map=map)
    result = estimate_gradient(ParameterShift(),objective,[.4])
    @test result.gradient[1] ≈ -2sin(.8)
    @test result.evaluations == 5
    @test active_parameters(c) == [0,0]
    @test_throws UnsupportedGradient estimate_gradient(ParameterShift(),x->sum(x),[1.])
    @test_throws ArgumentError FiniteDifference(step=0)
    @test_throws ArgumentError SPSAGradient(directions=0)
    @test_throws DimensionMismatch estimate_gradient(ParameterShift(),objective,[1.,2.])
    @test_throws ArgumentError estimate_gradient(ParameterShift(),objective,[NaN])
    measured = ExpectationObjective(QCircuit([RyGate(1,0.;isparas=true),QMeasure(1)]),QubitsTerm(1=>Z),StateVector(1))
    @test !supports_gradient(ParameterShift(),measured)
    @test !supports_gradient(FiniteDifference(),measured)
end

@testset "Representable finite-difference spacing" begin
    method = FiniteDifference(step=1e-16)
    @test value_and_gradient(method, only, [1.0]) == (1.0, [1.0])
    result = estimate_gradient(FiniteDifference(step=1e-200), only, [0.0])
    @test result.gradient == [1.0]
    @test result.sampling_covariance == zeros(1, 1)
    @test result.evaluations == 3
    @test_throws ArgumentError value_and_gradient(method, only, [100.0])
    slope = floatmax(Float64) / 2
    large = estimate_gradient(FiniteDifference(step=1.5), x -> slope * only(x), [0.0])
    @test large.gradient ≈ [slope]
    @test large.covariance == zeros(1, 1)

    values = zeros(3)
    function mutating_objective(x)
        value = sum(x)
        x .= 99.0
        return value
    end
    @test value_and_gradient(FiniteDifference(), mutating_objective, values) == (0.0, ones(3))
    @test values == zeros(3)

    many_values = zeros(512)
    @test value_and_gradient(FiniteDifference(), sum, many_values) == (0.0, ones(512))
    @test (@allocated value_and_gradient(FiniteDifference(), sum, many_values)) < 2^20
end

@testset "SPSA uses representable perturbations" begin
    method = SPSAGradient(step=7e-17, directions=4)
    @test estimate_gradient(method, only, [1.0]; rng=Xoshiro(2)).gradient == [1.0]
    for step in (1e-200, nextfloat(0.0))
        tiny = SPSAGradient(; step, directions=2)
        @test estimate_gradient(tiny, only, [0.0]; rng=Xoshiro(2)).gradient == [1.0]
        @test estimate_gradient(tiny, only, [0.0]; rng=Xoshiro(2)).sampling_covariance == zeros(1, 1)
    end
    slope = floatmax(Float64) / 2
    large = estimate_gradient(SPSAGradient(step=1.5, directions=3), x -> slope * only(x), [0.0]; rng=Xoshiro(2))
    @test large.gradient ≈ [slope]
    @test large.covariance == zeros(1, 1)

    calls = Ref(0)
    objective = x -> (calls[] += 1; only(x))
    for step in (eps(1.0) / 16, floatmax(Float64))
        invalid = SPSAGradient(; step, directions=2)
        rng, untouched = Xoshiro(2), Xoshiro(2)
        @test_throws ArgumentError estimate_gradient(invalid, objective, [1.0]; rng)
        @test calls[] == 0
        @test rand(rng, UInt64) == rand(untouched, UInt64)
    end
end

@testset "Unrepresentable numerical steps leave the shot budget intact" begin
    circuit = QCircuit([RyGate(1, 0.0; isparas=true)])
    objective = ShotExpectationObjective(circuit, QubitsTerm(1 => Z), StateVector(1); shots=8)
    for constructor in (FiniteDifference, SPSAGradient), step in (eps(1.0) / 16, floatmax(Float64))
        method = constructor(; step)
        budget = ShotBudget(64)
        rng, untouched = Xoshiro(13), Xoshiro(13)
        @test_throws ArgumentError required_shots(method, objective, [1.0])
        @test_throws ArgumentError estimate_gradient(method, objective, [1.0]; rng, budget)
        @test remaining_shots(budget) == 64
        @test rand(rng, UInt64) == rand(untouched, UInt64)
    end
end

@testset "SPSA value and gradient skip covariance allocation" begin
    x = zeros(512)
    method = SPSAGradient(step=0.125, directions=5)
    seed = 23
    reference = estimate_gradient(method, sum, x; rng=Xoshiro(seed))
    @test value_and_gradient(method, sum, x; rng=Xoshiro(seed)) == (reference.value, reference.gradient)
    @test (@allocated value_and_gradient(method, sum, x; rng=Xoshiro(seed))) < 2^20
end

@testset "SPSA streaming covariance preserves seeded shot order" begin
    circuit = QCircuit([RyGate(1, 0.0; isparas=true), RyGate(2, 0.0; isparas=true)])
    observable = QubitsTerm(1 => Z) + 0.4QubitsTerm(2 => Z)
    objective = ShotExpectationObjective(circuit, observable, StateVector(2); shots=48)
    method = SPSAGradient(step=0.19, directions=5)
    x = [0.8, 1.1]
    rng, reference_rng = Xoshiro(45), Xoshiro(45)
    budget = ShotBudget(required_shots(method, objective, x))
    result = estimate_gradient(method, objective, x; rng, budget)

    value = estimate(objective, x; rng=reference_rng)
    directions = zeros(2, method.directions)
    sampling = zeros(2, 2)
    for j in axes(directions, 2)
        signs = [rand(reference_rng, Bool) ? 1 : -1 for _ in x]
        plus, minus = x .+ method.step .* signs, x .- method.step .* signs
        a = estimate(objective, plus; rng=reference_rng)
        b = estimate(objective, minus; rng=reference_rng)
        spacing = plus - minus
        directions[:, j] .= (a.value - b.value) ./ spacing
        response = sqrt(a.variance + b.variance) ./ spacing ./ method.directions
        sampling .+= response * response'
    end
    gradient = vec(sum(directions; dims=2)) ./ method.directions
    centered = directions .- gradient
    covariance = centered * centered' / (method.directions * (method.directions - 1))
    @test result.value == value.value && result.value_variance == value.variance
    @test result.gradient ≈ gradient
    @test result.sampling_covariance ≈ sampling
    @test result.covariance ≈ covariance
    @test issymmetric(result.sampling_covariance) && issymmetric(result.covariance)
    @test result.shots == 528 && result.evaluations == 11 && remaining_shots(budget) == 0
    @test rand(rng, UInt64) == rand(reference_rng, UInt64)
    @test value_and_gradient(method, objective, x; rng=Xoshiro(45)) == (result.value, result.gradient)
end

@testset "Finite shot gradients, budgets and covariance" begin
    c = QCircuit([RyGate(1,0.;isparas=true),Depolarizing(1;p=.1)])
    h = QubitsTerm(1=>Z)
    objective = ShotExpectationObjective(c,h,StateVector(1);shots=600)
    @test supports_gradient(ParameterShift(),objective)
    result = estimate_gradient(ParameterShift(),objective,[.6];rng=Xoshiro(4))
    @test abs(result.gradient[1]+.9sin(.6)) < 6result.stderr[1]
    @test result.shots==1800 && result.evaluations==3
    @test result.sampling_covariance == result.covariance
    @test result.value_variance >= 0
    a = estimate_gradient(ParameterShift(),objective,[.6];rng=Xoshiro(3))
    b = estimate_gradient(ParameterShift(),objective,[.6];rng=Xoshiro(3))
    @test a.gradient == b.gradient && a.value == b.value
    gradients,variances = Float64[],Float64[]
    for seed in 1:25
        r = estimate_gradient(ParameterShift(),objective,[.6];rng=Xoshiro(seed))
        push!(gradients,r.gradient[1]);push!(variances,r.covariance[1,1])
    end
    mean = sum(gradients)/length(gradients)
    variance = sum(abs2,gradients.-mean)/(length(gradients)-1)
    @test abs(mean+.9sin(.6)) < .03
    @test .3 < variance/(sum(variances)/length(variances)) < 3
    shotfd = estimate_gradient(FiniteDifference(step=.2),objective,[.6];rng=Xoshiro(5))
    @test abs(shotfd.gradient[1]+.9sin(.6)) < 6shotfd.stderr[1]+.01
    @test shotfd.shots == 1800
    shotsp = estimate_gradient(SPSAGradient(step=.2,directions=4),objective,[.6];rng=Xoshiro(8))
    @test shotsp.shots == 5400 && shotsp.evaluations==9
    @test length(shotsp.stderr)==1
    one_direction = estimate_gradient(SPSAGradient(directions=1),objective,[.6];rng=Xoshiro(8))
    @test isnothing(one_direction.stderr) && isnothing(one_direction.covariance)
    @test one_direction.sampling_covariance[1,1] >= 0
    @test_throws ArgumentError ShotExpectationObjective(c,h,StateVector(1);shots=1)
    @test_throws ArgumentError ShotExpectationObjective(c,h,BatchStateVector(1,2);shots=100)
    constant = ShotExpectationObjective(c,QubitsOperator(2),StateVector(1);shots=0)
    r = estimate_gradient(ParameterShift(),constant,[.2])
    @test r.gradient == [0.] && r.shots==0 && r.value==2
    input = [.6]
    value,gradient = value_and_gradient(ParameterShift(),objective,input;rng=Xoshiro(3))
    @test input == [.6] && value == a.value && gradient == a.gradient
    @test active_parameters(objective.template) == [0.]
end

@testset "Numerical strategies and feedback gradients" begin
    f = x->sum(abs2,x)
    r = estimate_gradient(FiniteDifference(step=1e-4),f,[.3,.6])
    @test r.gradient ≈ [.6,1.2] atol=1e-10
    @test r.evaluations==5 && r.shots==0
    r = estimate_gradient(SPSAGradient(step=.1,directions=1000),f,[.3,.6];rng=Xoshiro(9))
    @test norm(r.gradient-[.6,1.2]) < .15
    @test r.sampling_covariance == zeros(2,2)
    @test minimum(eigvals(Symmetric(r.covariance))) >= -1e-12
    circuit = QCircuit([RyGate(1,0.;isparas=true),QMeasure(1;key=:m),Conditional(:m,XGate(2))])
    objective = ShotExpectationObjective(circuit,QubitsTerm(2=>Z),StateVector(2);shots=2000,method=KrausTrajectory())
    r = estimate_gradient(ParameterShift(),objective,[.7];rng=Xoshiro(11))
    @test abs(r.gradient[1]+sin(.7)) < 6r.stderr[1]
    @test r.shots==6000
    flip = ReadoutError(1;p0_to_1=1,p1_to_0=1,scope=:measurement)
    noisy = ShotExpectationObjective(circuit,QubitsTerm(2=>Z),StateVector(2);shots=2000,readout=flip)
    r = estimate_gradient(ParameterShift(),noisy,[.7];rng=Xoshiro(12))
    @test abs(r.gradient[1]-sin(.7)) < 6r.stderr[1]
    # Differentiating an active gate inside a branch must retain flat slot order.
    c = QCircuit([HGate(1),QMeasure(1;key=:m),Conditional(:m,RyGate(2,0.;isparas=true))])
    conditional = ShotExpectationObjective(c,QubitsTerm(2=>Z),StateVector(2);shots=3000)
    r = estimate_gradient(ParameterShift(),conditional,[.7];rng=Xoshiro(21))
    @test abs(r.gradient[1]+.5sin(.7)) < 6r.stderr[1]
end
