using LinearAlgebra, MOSSQuantum, Random, Test

@testset "CPU Rx and Ry state-vector kernels" begin
    rotations = ((RxGate, ComplexF64[0 1; 1 0]), (RyGate, ComplexF64[0 -im; im 0]))
    rng = MersenneTwister(1823)

    function reference_rotation(input, pauli, target, angle)
        matrix = exp((-im * angle / 2) * pauli)
        bit = 1 << (target - 1)
        output = similar(input)
        for index in eachindex(input)
            basis = index - 1
            row = iszero(basis & bit) ? 1 : 2
            partner = (basis ⊻ bit) + 1
            output[index] = matrix[row, row] * input[index] + matrix[row, 3 - row] * input[partner]
        end
        return output
    end

    @testset "Dense complex vectors select a rotation kernel" begin
        kernel = MOSSQuantum.apply_threaded!
        for T in (ComplexF32, ComplexF64), (rotation, _) in rotations
            generic = which(kernel, (Gate, Vector{T}))
            @test which(kernel, (rotation, Vector{T})) !== generic
        end
    end

    @testset "Pauli convention and target bit order" begin
        for T in (ComplexF32, ComplexF64), n in (4, 13)
            input = normalize!(randn(rng, T, 1 << n))
            tolerance = 32eps(real(one(T)))
            for (rotation, pauli) in rotations, target in unique((1, 2, 3, 4, n)), angle in (0.0, 0.73, -1.2)
                expected = reference_rotation(input, pauli, target, angle)
                state = StateVector(copy(input))
                data = storage(state)
                @test apply!(rotation(target, angle), state) === state
                @test storage(state) === data
                @test norm(data - expected) ≤ tolerance
            end
        end
    end

    @testset "Global phase and inverse" begin
        for T in (ComplexF32, ComplexF64), (rotation, _) in rotations
            input = normalize!(randn(rng, T, 32))
            tolerance = 32eps(real(one(T)))
            state = StateVector(copy(input))
            apply!(rotation(5, 2π), state)
            @test norm(storage(state) + input) ≤ tolerance

            gate = rotation(2, -1.37)
            state = StateVector(copy(input))
            apply!(gate, state)
            @test apply!(gate', state) === state
            @test norm(storage(state) - input) ≤ tolerance
        end
    end

    @testset "Rx promotes real storage and Ry preserves it" begin
        for T in (Float32, Float64)
            data = T[1, 0, 0, 0]
            state = StateVector(data)
            amplitude = sqrt(T(0.5))
            tolerance = 8eps(T)

            promoted = apply!(RxGate(2, π / 2), state)
            @test eltype(promoted) === Complex{T}
            @test storage(promoted) ≈ Complex{T}[amplitude, 0, -im * amplitude, 0] atol=tolerance
            @test data == T[1, 0, 0, 0]

            @test apply!(RyGate(2, π / 2), state) === state
            @test storage(state) === data
            @test data ≈ T[amplitude, 0, amplitude, 0] atol=tolerance
        end
    end

    @testset "Circuit workers preserve rotation order" begin
        n = 17
        specs = repeat([(1, 1, 0.31), (2, n, 0.77), (1, n, -0.52), (2, 1, -0.23)], 4)
        circuit = QCircuit(Gate[rotations[axis][1](target, angle) for (axis, target, angle) in specs])
        for T in (ComplexF32, ComplexF64)
            input = normalize!(randn(rng, T, 1 << n))
            expected = input
            for (axis, target, angle) in specs
                expected = reference_rotation(expected, rotations[axis][2], target, angle)
            end
            state = StateVector(copy(input))
            @test apply!(circuit, state; reuse_gate_workers=true) === state
            @test norm(storage(state) - expected) ≤ 64eps(real(one(T)))
            if Threads.nthreads() > 1
                copyto!(storage(state), input)
                @test MOSSQuantum._try_apply_cpu_gate_jobs!(circuit, state)
                @test norm(storage(state) - expected) ≤ 64eps(real(one(T)))
            end
        end
    end
end
