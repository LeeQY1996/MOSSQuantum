using LinearAlgebra, MOSSQuantum

const ROTATIONS = Dict("RX" => RxGate, "RY" => RyGate, "RZ" => RzGate)

function pin_workers(cores)
    length(cores) == Threads.nthreads() || error("CPU list must match the Julia thread count")
    all(>=(0), cores) && allunique(cores) || error("Expected distinct, nonnegative CPU indices")
    mask_words = max(16, div(maximum(cores), 64) + 1)
    actual = similar(cores)
    Threads.@threads :static for worker in eachindex(cores)
        cpu = cores[worker]
        mask = zeros(UInt64, mask_words)
        mask[div(cpu, 64) + 1] = UInt64(1) << (cpu % 64)
        code = ccall(:sched_setaffinity, Cint, (Cint, Csize_t, Ptr{UInt64}), 0, sizeof(mask), mask)
        code == 0 || error("Could not pin Julia worker $worker to CPU $cpu")
        actual[worker] = ccall(:sched_getcpu, Cint, ())
    end
    actual == cores || error("Julia workers are running on $actual instead of $cores")
    return actual
end

function load_fixture(path)
    open(path) do io
        n = parse(Int, readline(io))
        circuit = QCircuit()
        for line in eachline(io)
            gate, index, parameter = split(line, '\t')
            q = parse(Int, index) + 1
            instruction = gate == "CNOT" ? CNOTGate(q, parse(Int, parameter) + 1) :
                          ROTATIONS[gate](q, parse(Float64, parameter))
            push!(circuit, instruction)
        end
        return n, circuit
    end
end

function measure_case!(csv, directory, name, warmups, samples)
    n, circuit = load_fixture(joinpath(directory, "$name.tsv"))
    state = StateVector(ComplexF64, n)
    data = storage(state)
    initial_path = joinpath(directory, "input$n.c128")
    filesize(initial_path) == sizeof(data) || error("Invalid state size in $initial_path")
    initial = read!(initial_path, similar(data))
    initial_norm = norm(initial)
    modes = ("default",)
    if Threads.nthreads() > 1 && n >= 17 && length(circuit) >= 16 &&
       all(MOSSQuantum._cpu_gate_job_supported, circuit)
        # Public application validates the fixture before testing the internal path.
        copyto!(data, initial)
        apply!(circuit, state)
        copyto!(data, initial)
        MOSSQuantum._try_apply_cpu_gate_jobs!(circuit, state) ||
            error("Worker reuse was unavailable for eligible circuit $name")
        modes = ("default", "reuse")
    end

    for trial in 1:(warmups + samples)
        for mode in (isodd(trial) ? modes : reverse(modes))
            copyto!(data, initial)
            reuse = mode == "reuse"
            elapsed = @elapsed result = apply!(circuit, state; reuse_gate_workers=reuse)
            result === state || error("Circuit $name replaced its state")
            trial > warmups && println(csv, name, ',', mode, ',', elapsed)
        end
    end
    # Save the retained result first and reproduce any other mode outside timing.
    final_order = isodd(warmups + samples) ? modes : reverse(modes)
    for (i, mode) in enumerate(reverse(final_order))
        if i > 1
            copyto!(data, initial)
            apply!(circuit, state; reuse_gate_workers=mode == "reuse") === state ||
                error("Circuit $name replaced its state")
        end
        isapprox(norm(data), initial_norm; rtol=1e-10, atol=0) ||
            error("Circuit $name changed its state norm in $mode mode")
        write(joinpath(directory, "moss-$name-$mode.c128"), data)
    end
end

function main(args)
    length(args) >= 5 || error("Expected RUN_DIRECTORY CPU_LIST WARMUPS SAMPLES CASE [CASE ...]")
    directory, cpu_list, warmup_count, sample_count, cases... = args
    warmups, samples = parse.(Int, (warmup_count, sample_count))
    warmups >= 0 && samples >= 1 || error("Warmups must be nonnegative and samples must be positive")
    BLAS.set_num_threads(1)
    cores = pin_workers(parse.(Int, split(cpu_list, ',')))

    open(joinpath(directory, "moss-meta.tsv"), "w") do io
        println(io, "version\t", VERSION)
        println(io, "package_version\t", Base.pkgversion(MOSSQuantum))
        println(io, "source\t", pathof(MOSSQuantum))
        println(io, "threads\t", Threads.nthreads())
        println(io, "blas_threads\t", BLAS.get_num_threads())
        println(io, "cpus\t", join(cores, ','))
    end
    open(joinpath(directory, "moss.csv"), "w") do csv
        for name in cases
            measure_case!(csv, directory, name, warmups, samples)
            flush(csv)
        end
    end
end

main(ARGS)
