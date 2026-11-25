# julia --project=. --threads=1 benchmark/execution_fusion.jl
using MOSSQuantum, LinearAlgebra, Random

function workload(n)
    circuit = QCircuit()
    for _ in 1:4, q in 1:n
        target = mod1(q + 1, n)
        push!(circuit, HGate(q))
        push!(circuit, TGate(q))
        push!(circuit, CNOTGate(q, target))
        push!(circuit, SGate(target))
    end
    return circuit
end

function compare(run)
    run(false)
    run(true)
    timings = (Float64[], Float64[])
    for trial in 1:7
        for fusion in (isodd(trial) ? (false, true) : (true, false))
            elapsed = @elapsed run(fusion)
            push!(timings[1 + Int(fusion)], 1000 * elapsed)
        end
    end
    # Middle of seven warmed runs, including the cost of building the blocks.
    return map(samples -> sort!(samples)[4], timings)
end

BLAS.set_num_threads(1)
println("Julia ", VERSION, ", threads=", Threads.nthreads(), ", BLAS threads=", BLAS.get_num_threads())
println("qubits\tgates\toperation\tfusion_off_ms\tfusion_on_ms\tspeedup")
for n in (8, 18)
    c = workload(n)
    state = StateVector(n)
    runstate(fusion) = simulate(c, state; fusion).state
    runshots(fusion) = execute(c, state; fusion, shots=1000, qubits=[1, 2], rng=Xoshiro(42)).counts
    @assert runstate(false) ≈ runstate(true)
    @assert runshots(false) == runshots(true)
    for (name, run) in (("simulate", runstate), ("execute_1000", runshots))
        off, on = compare(run)
        println(join((n, length(c), name, round(off; digits=3), round(on; digits=3),
                      round(off/on; digits=2)), '\t'))
    end
end
