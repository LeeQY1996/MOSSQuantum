using LinearAlgebra, MOSSQuantum, Random, Test

@testset "CPU RZ state-vector kernel" begin
    @testset "Small dense states need no gate-matrix allocation" begin
        allocations(gate, data) = @allocated MOSSQuantum.apply_threaded!(gate, data)
        gate = RzGate(1, 0.73)
        for T in (ComplexF32, ComplexF64)
            data = zeros(T, 16)
            allocations(gate, data)
            @test allocations(gate, data) == 0
        end
    end

    @testset "Both phases and storage precision" begin
        rng = MersenneTwister(415)
        for T in (ComplexF32, ComplexF64), n in (4, 18)
            input = normalize!(randn(rng, T, 1 << n))
            for q in unique((1, 2, 3, 4, n)), angle in (0.0, 0.73, -1.2)
                gate = RzGate(q, angle)
                state = StateVector(copy(input))
                reference = StateVector(copy(input))
                MOSSQuantum.apply_serial!(gate, reference)

                @test apply!(gate, state) === state
                @test eltype(state) === T
                @test norm(storage(state) - storage(reference)) ≤ 32eps(real(one(T)))
            end
        end
    end

    @testset "Circuit composition and real-state promotion" begin
        gates = [RzGate(1, -0.6), HGate(1), CNOTGate(1, 2), RzGate(8, 1.3)]
        state = StateVector(8)
        reference = copy(state)
        for gate in gates
            MOSSQuantum.apply_serial!(gate, reference)
        end
        @test apply!(QCircuit(gates), state) === state
        @test storage(state) ≈ storage(reference) atol=1e-14 rtol=0

        for T in (Float32, Float64)
            real_state = StateVector(T, 4)
            promoted = apply!(RzGate(2, 0.7), real_state)
            @test eltype(promoted) === Complex{T}
            @test storage(promoted)[1] ≈ Complex{T}(cis(-0.35))
            @test isone(storage(real_state)[1])
        end
    end
end
