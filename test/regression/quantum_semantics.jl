using Test
using LinearAlgebra
using MOSSQuantum
using MOSSQuantum.Utilities

@testset "Squared Uhlmann fidelity" begin
    zero_state = onehot_encoding([0])
    one_state = onehot_encoding([1])
    maximally_mixed = DensityMatrix(Matrix{ComplexF64}(I, 2, 2) / 2)
    @test fidelity(zero_state, one_state) == 0
    @test fidelity(DensityMatrix(zero_state), DensityMatrix(one_state)) == 0
    @test fidelity(zero_state, maximally_mixed) ≈ 0.5
    @test fidelity(maximally_mixed, zero_state) ≈ 0.5
    @test fidelity(DensityMatrix(zero_state), maximally_mixed) ≈ 0.5
    @test fidelity(maximally_mixed, maximally_mixed) ≈ 1

    @testset "Small diagonal populations" begin
        for T in (Float32, Float64), population in (eps(T)^2, floatmin(T))
            rare = DensityMatrix(Diagonal(T[1, population]))
            occupied = DensityMatrix(Diagonal(T[0, 1]))
            @test fidelity(rare, occupied) ≈ population rtol=8eps(T)
            @test fidelity(occupied, rare) ≈ fidelity(rare, one_state) rtol=8eps(T)
        end

        population = 1e-18
        rare = DensityMatrix(Diagonal([1, population, 4population, 0]))
        subspace = ComplexF64[0.6 0.15im; -0.15im 0.4]
        matrix = zeros(ComplexF64, 4, 4)
        matrix[2:3, 2:3] .= subspace
        coherent = DensityMatrix(matrix)
        scaled = Diagonal([1, 4]) * subspace
        expected = population * (real(tr(scaled)) + 2sqrt(real(det(scaled))))
        @test fidelity(rare, coherent) ≈ expected rtol=1e-12
        @test fidelity(coherent, rare) ≈ expected rtol=1e-12
        @test_throws ArgumentError fidelity(DensityMatrix(Diagonal([Inf, 0.0])), DensityMatrix(one_state))
    end

    @testset "Borderline eigenvalues in coherent states" begin
        amplitudes = ComplexF64[
            0.12118534068629172 + 0.2779890920320371im,
            0.3811044575731126 + 1.0483950480039506im,
            -0.5490045801973059 - 1.1809551154684046im,
            -0.17337901876070408 - 0.450651383809485im,
        ]
        projector = amplitudes * amplitudes'
        pure = DensityMatrix(projector ./ real(tr(projector)))
        uniform = DensityMatrix(Diagonal(fill(0.25, 4)))
        @test fidelity(pure, uniform) ≈ 0.25 atol=1e-12
        @test fidelity(uniform, pure) ≈ 0.25 atol=1e-12

        population = 5eps(Float64)
        rare = zeros(ComplexF64, 4, 4)
        rare[1, 1] = 1 - population
        rare[2:3, 2:3] .= (population / 2) .* [1 im; -im 1]
        occupied = DensityMatrix(StateVector(ComplexF64[0, 1, -im, 0] / sqrt(2)))
        @test fidelity(DensityMatrix(rare), occupied) ≈ population rtol=2e-12
    end

    @testset "Pure-state representation invariance" begin
        for (a, b) in (
            (ComplexF64[1, 2im], ComplexF64[2 + im, -1]),
            (ComplexF64[1, 2im, -3, 4 - im], ComplexF64[2im, -1, 4 + im, 3]),
        )
            x, y = StateVector(normalize(a)), StateVector(normalize(b))
            expected = abs2(dot(normalize(a), normalize(b)))
            rho, sigma = DensityMatrix(x), DensityMatrix(y)
            @test fidelity(x, y) ≈ expected atol=1e-12
            @test fidelity(x, sigma) ≈ expected atol=1e-12
            @test fidelity(rho, y) ≈ expected atol=1e-12
            @test fidelity(rho, sigma) ≈ expected atol=1e-12
            @test fidelity(sigma, rho) ≈ expected atol=1e-12
            @test fidelity(rho, rho) ≈ 1 atol=1e-12
        end
    end

    @testset "Commuting and noncommuting mixed states" begin
        rho = DensityMatrix([0.8 0.0; 0.0 0.2])
        diagonal = DensityMatrix([0.3 0.0; 0.0 0.7])
        @test fidelity(rho, diagonal) ≈ (sqrt(0.8 * 0.3) + sqrt(0.2 * 0.7))^2

        sigma = DensityMatrix(ComplexF64[0.5 0.2im; -0.2im 0.5])
        @test !isapprox(storage(rho) * storage(sigma), storage(sigma) * storage(rho))
        # Independent closed form for the squared fidelity of two qubit states.
        expected = real(tr(storage(rho) * storage(sigma))) +
            2sqrt(real(det(storage(rho)) * det(storage(sigma))))
        @test fidelity(rho, sigma) ≈ expected atol=1e-12
        @test fidelity(sigma, rho) ≈ expected atol=1e-12
        @test fidelity(sigma, sigma) ≈ 1 atol=1e-12
        @test fidelity(cat(rho, rho), cat(sigma, sigma)) ≈ expected^2 atol=1e-12

        rho32 = DensityMatrix(Float32[0.8 0.0; 0.0 0.2])
        sigma32 = DensityMatrix(ComplexF32[0.5 0.2im; -0.2im 0.5])
        @test fidelity(rho32, sigma32) ≈ expected atol=2e-6
        @test_throws DimensionMismatch fidelity(rho, DensityMatrix(2))
        @test_throws DomainError fidelity(DensityMatrix([1.1 0.0; 0.0 -0.1]), sigma)
    end
end

@testset "Two-sided density-matrix time evolution" begin
    h = QubitsOperator(QubitsTerm(1 => "Z"))
    psi = StateVector(normalize(ComplexF64[1, 2im]))
    rho = DensityMatrix(psi)
    original_psi, original_rho = copy(psi), copy(rho)

    @testset "Analytic Z evolution and pure-state consistency" begin
        for time in (0.0, 0.37, -0.29)
            coefficient = -im * time
            unitary = Diagonal(ComplexF64[cis(-time), cis(time)])
            evolved_psi = time_evolution(h, coefficient, psi; tol=1e-12)
            evolved_rho = time_evolution(h, coefficient, rho; tol=1e-12)
            expected = unitary * storage(rho) * unitary'
            @test storage(evolved_psi) ≈ unitary * storage(psi) atol=1e-12
            @test storage(evolved_rho) ≈ expected atol=1e-12
            @test evolved_rho ≈ DensityMatrix(evolved_psi) atol=1e-12
            @test tr(evolved_rho) ≈ 1 atol=1e-12
            @test storage(evolved_rho) ≈ storage(evolved_rho)' atol=1e-12
            @test minimum(eigvals(Hermitian(storage(evolved_rho)))) >= -1e-12
        end
        @test psi == original_psi
        @test rho == original_rho
    end

    @testset "Mixed-state complex and imaginary-time coefficients" begin
        mixed = DensityMatrix(ComplexF64[0.6 0.12 + 0.18im; 0.12 - 0.18im 0.4])
        original = copy(mixed)
        for coefficient in (-0.23im, 0.2, 0.12 - 0.19im)
            propagator = Diagonal(exp.(coefficient .* [1, -1]))
            expected = propagator * storage(mixed) * propagator'
            evolved = time_evolution(h, coefficient, mixed; tol=1e-12)
            @test storage(evolved) ≈ expected atol=1e-12
            @test storage(evolved) ≈ storage(evolved)' atol=1e-12
            @test minimum(eigvals(Hermitian(storage(evolved)))) >= -1e-12
        end
        imaginary_time = time_evolution(h, 0.2, mixed; tol=1e-12)
        @test tr(imaginary_time) ≈ 0.6exp(0.4) + 0.4exp(-0.4) atol=1e-12
        @test !isapprox(tr(imaginary_time), 1)
        @test mixed == original
    end

    @testset "Multi-qubit threaded operator path" begin
        # Three-qubit density storage exceeds the threaded kernel threshold.
        # A Y term also makes an accidental transpose observable in this test.
        h3 = QubitsOperator(QubitsTerm(1 => "Y"; coeff=0.31),
            QubitsTerm(3 => "Z"; coeff=-0.24),
            QubitsTerm(1 => "X", 2 => "Z"; coeff=0.17))
        a = ComplexF64[sin(i) + im * cos(2i) for i in 1:8]
        b = ComplexF64[cos(3i) - im * sin(2i) for i in 1:8]
        mixed = 0.65 * DensityMatrix(StateVector(normalize(a))) +
            0.35 * DensityMatrix(StateVector(normalize(b)))
        propagator = exp(-0.21im * Matrix(matrix(3, h3)))
        expected = propagator * storage(mixed) * propagator'
        evolved = time_evolution(h3, -0.21im, mixed; tol=1e-12)
        @test storage(evolved) ≈ expected atol=1e-11
        @test tr(evolved) ≈ 1 atol=1e-11
        @test storage(evolved) ≈ storage(evolved)' atol=1e-11
        @test minimum(eigvals(Hermitian(storage(evolved)))) >= -1e-11
        @test time_evolution(h3, 0.21im, evolved; tol=1e-12) ≈ mixed atol=1e-11
    end
end
@testset "Rényi entropy orders and spectrum roundoff" begin
    for α in (0, 0.5, 1, 2, Inf)
        @test iszero(renyi_entropy([1, 0]; α))
        @test iszero(renyi_entropy(DensityMatrix([1.0 0; 0 -eps()]); α))
        @test renyi_entropy([0.5, 0.5]; α) ≈ 1
    end
    @test renyi_entropy([1.0, 1e-15]; α=0) == 1
    @test renyi_entropy([0.8, 0.2]; α=nextfloat(1.0)) ≈ renyi_entropy([0.8, 0.2])
    @test renyi_entropy([0.8, 0.2]; α=floatmax(Float64)) ≈ -log2(0.8)
    @test renyi_entropy([0.8, 0.2]; α=-1) ≈ log2(inv(0.8) + inv(0.2)) / 2
    @test renyi_entropy([0.8, 0.2]; α=-Inf) ≈ -log2(0.2)
    @test renyi_entropy([1, 0]; α=-1) == Inf
    @test_throws ArgumentError renyi_entropy([0.8, 0.2]; α=NaN)
    @test_throws ArgumentError renyi_entropy([NaN, 0.0])
    @test_throws ArgumentError renyi_entropy([1.2, -0.2])
end

@testset "Distance preserves small state differences" begin
    pure_x, pure_y = StateVector([1.0, 0.0]), StateVector([1.0, 1e-10])
    mixed_x, mixed_y = DensityMatrix([0.5 0; 0 0.5]), DensityMatrix([0.5 1e-10; 1e-10 0.5])
    for (x, y, exact) in ((pure_x, pure_y, 1e-10), (mixed_x, mixed_y, sqrt(2) * 1e-10))
        @test distance(x, y) ≈ exact
        @test distance2(x, y) ≈ exact^2
    end
    @test distance(BatchStateVector(pure_x), BatchStateVector(pure_y)) ≈ [1e-10]
    @test distance2(BatchStateVector(pure_x), BatchStateVector(pure_y)) ≈ [1e-20]
    batch_x = BatchDensityMatrix(reshape(storage(mixed_x), 2, 2, 1))
    batch_y = BatchDensityMatrix(reshape(storage(mixed_y), 2, 2, 1))
    @test distance(batch_x, batch_y) ≈ [sqrt(2) * 1e-10]
    @test distance2(batch_x, batch_y) ≈ [2e-20]
    unsigned_x, unsigned_y = StateVector(UInt8[0, 1]), StateVector(UInt8[1, 0])
    @test distance(unsigned_x, unsigned_y) ≈ sqrt(2)
    @test distance2(BatchStateVector(unsigned_x), BatchStateVector(unsigned_y)) == [2]
    @test distance2(StateVector(Bool[0, 1]), StateVector(Bool[1, 0])) == 2
end

@testset "Thermal relaxation preserves representable coherence" begin
    initial = DensityMatrix([0.5 0.5; 0.5 0.5])
    tiny = nextfloat(0.0)
    for (T1, T2, duration) in ((Inf, 1.0, 20.0), (1.0, 2.0, 40.0),
                              (Inf, Inf, floatmax(Float64)), (tiny, tiny, tiny))
        channel = ThermalRelaxation(1; T1, T2, duration)
        output = apply!(channel, copy(initial))
        @test storage(output)[1, 2] ≈ 0.5 * exp(-duration / T2)
        @test tr(output) ≈ 1
    end
end
