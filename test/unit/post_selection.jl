using Test, LinearAlgebra, MOSSQuantum

@testset "Post-selection preserves tiny branch weights and storage precision" begin
    for amplitude in (Float16(1e-4), 1f-23, ComplexF32(0, 1f-23))
        input = [amplitude, one(amplitude)]
        expected_weight = abs2(convert(promote_type(Float64, typeof(amplitude)), amplitude))
        selected = amplitude / abs(amplitude)
        state = StateVector(input)
        for keep in (true, false)
            result, weight = post_select(state, 1, 0; keep)
            @test weight == expected_weight
            @test eltype(result) === eltype(input)
            @test storage(result) == (keep ? [selected, zero(selected)] : [selected])
        end
        parent = copy(input)
        state = StateVector(parent)
        @test post_select!(state, 1, 0) == expected_weight
        @test parent == [selected, zero(selected)]

        source = hcat(input, input)
        batch = BatchStateVector(source)
        for keep in (true, false)
            result, weights = post_select(batch, 1, 0; keep)
            @test weights == fill(expected_weight, 2)
            @test eltype(result) === eltype(input)
            @test size(storage(result), 1) == (keep ? 2 : 1)
            @test storage(result)[1, :] == fill(selected, 2)
        end
        @test storage(batch) == hcat(input, input)
        @test post_select!(batch, 1, 0) == fill(expected_weight, 2)
        @test storage(batch) == hcat(parent, parent)
    end
end

@testset "Invalid post-selection weights preserve initial storage" begin
    for value in (1e200, Inf, NaN, 0.0)
        v = [value, 1.0]
        state = StateVector(copy(v))
        for keep in (false, true)
            @test_throws DomainError post_select(state, 1, 0; keep)
        end
        @test_throws DomainError post_select!(state, 1, 0)
        @test isequal(storage(state), v)

        values = hcat([1.0, 0.0], v)
        batch = BatchStateVector(copy(values))
        @test_throws DomainError post_select!(batch, 1, 0)
        @test isequal(storage(batch), values)
    end
end

function reduced_density_allocations()
    original = BatchDensityMatrix(8, 4)
    run() = post_select(original, 4, 0)
    run()
    return (@allocated run()), sizeof(ComplexF64) * 128^2 * 4
end

@testset "Reduced density post-selection writes directly to output" begin
    allocated, output_bytes = reduced_density_allocations()
    @test allocated < (3 * output_bytes) ÷ 2
end

@testset "Subnormal branch weights still produce normalized states" begin
    single = [2e-162, 1.0]
    distributed = [1e-162, 1.0, 1e-162, 0.0, 1e-162, 0.0, 1e-162, 0.0]
    for amplitudes in (single, distributed)
        branch = amplitudes[1:2:end]
        exact = fill(inv(sqrt(length(branch))), length(branch))
        retained = zeros(length(amplitudes))
        retained[1:2:end] .= exact
        w = nextfloat(0.0)
        state = StateVector(copy(amplitudes))
        for (keep, expected) in ((false, exact), (true, retained))
            selected, weight = post_select(state, 1, 0; keep)
            @test weight == w
            @test storage(selected) ≈ expected
        end
        @test post_select!(state, 1, 0) == w
        @test storage(state) ≈ retained

        batch = BatchStateVector(hcat(amplitudes, amplitudes))
        selected, weights = post_select(batch, 1, 0)
        @test weights == [w, w]
        @test storage(selected) ≈ hcat(exact, exact)
        @test post_select!(batch, 1, 0) == [w, w]
        @test storage(batch) ≈ hcat(retained, retained)
    end
end
