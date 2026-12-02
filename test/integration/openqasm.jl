using MOSSQuantum, Test, Random

@testset "OpenQASM 3.0 circuit interchange" begin
    header = "OPENQASM 3.0; include \"stdgates.inc\"; "
    parse_body(body) = parse_qasm(header * body)
    bell = parse_body("""
        qubit[2] q; qubit idle; bit[2] c;
        h q[0]; /* control is the low bit */ cx q[0], q[1];
        barrier q; c = measure q;
        """)
    @test nqubits(bell) == 3
    @test positions(bell.circuit) == [1, 2]
    shots = execute(bell; shots=128, rng=MersenneTwister(41))
    keys = Symbol.(["c[0]", "c[1]"])
    hist = classical_counts(shots, keys)
    @test Set(Base.keys(hist)) == Set(["00", "11"])
    @test sum(values(hist)) == 128
    @test_throws DimensionMismatch simulate(bell, StateVector(2))
    @test_throws DimensionMismatch execute(bell, StateVector(2); shots=1)

    feedback = parse_body("""
        qubit[2] a; qubit b; bit[2] c; bit out;
        if (!out) x a[0];
        measure a -> c;
        if (c == 1) { x b; } else { z b; }
        out = measure b;
        reset a[0];
        """)
    for p in (feedback, read_qasm(IOBuffer(write_qasm(feedback))))
        result = simulate(p)
        @test classical_register(result)[:out] == 1
        @test classical_register(result)[keys[1]] == 1
        @test probabilities(result.state) ≈ [0,0,0,0,1,0,0,0]
    end
    broadcast = parse_body("qubit c; qubit[2] targs; x c; cx c, targs;")
    @test probabilities(simulate(broadcast).state)[8] ≈ 1

    custom = parse_body("""
        gate pair(θ) a,b { ry(θ/2) a; cx a,b; }
        gate undo(φ) a,b { inv @ pair(φ) a,b; }
        qubit[2] q; pair(pi) q[1],q[0]; undo(π) q[1],q[0];
        """)
    @test storage(simulate(custom).state) ≈ [1,0,0,0]
    @test storage(simulate(parse_qasm(write_qasm(custom))).state) ≈ [1,0,0,0]
    angle_circuit = parse_body("qubit q; rx(-(3 + 1) * pi / 2 + 3/2) q;")
    @test parameters(only(angle_circuit.circuit.operations)) ≈ [1-2pi]

    external = read_qasm(joinpath(@__DIR__, "../../examples/openqasm/entangle.qasm"))
    @test nqubits(external) == 4
    reference = QCircuit([HGate(3), SGate(3), RyGate(1, 0.64), CNOTGate(1, 3),
                          CRxGate(1, 2, -0.39), SWAPGate(1, 3)])
    @test storage(simulate(external).state) ≈ storage(simulate(reference, StateVector(4)).state)

    # Nontrivial inputs expose wrong phases and reversed control/target ordering.
    native = QCircuit([HGate(2), PHASEGate(2, 0.3), RyGate(1,-0.7), CRxGate(2,1,0.6),
                       SGate(1)', TGate(2)', TOFFOLIGate(3,1,2), FREDKINGate(1,3,2)])
    ψ = StateVector(ComplexF64[1,2im,-1,3,1+im,2,0,-im] ./ sqrt(22))
    @test storage(simulate(parse_qasm(write_qasm(native)), ψ).state) ≈ storage(simulate(native, ψ).state)
    single = QuantumGate(1, ComplexF32.(Ry(0.73)))
    @test storage(simulate(parse_qasm(write_qasm(QCircuit([single])))).state) ≈ mat(single)[:,1] atol=1e-7
    @test_throws ArgumentError write_qasm(QCircuit([QuantumGate(1, [1 1; 0 1])]))
    general = parse_qasm("qubit[2] q; U(1, -0.3, 2*pi/7) q[1]; gphase(-0.6);")
    expected = cis(0.5 - 0.6) .* [cos(0.5), 0, cis(-0.3)*sin(0.5), 0]
    @test storage(simulate(general).state) ≈ expected
    for text in ("cu(0.7,0.4,-1.2,0.3)", "cu(pi,0.1,0.2,0.4)", "ch", "cy", "inv @ cy", "inv @ crx(0.7)")
        p = parse_body("qubit[2] q; h q; $text q[1],q[0];")
        @test storage(simulate(parse_qasm(write_qasm(p))).state) ≈ storage(simulate(p).state)
    end
    @test storage(simulate(parse_qasm(write_qasm(general))).state) ≈ expected

    mktempdir() do dir
        file = joinpath(dir, "example.qasm")
        write_qasm(file, QCircuit([XGate(2), QMeasure(2; key=:m)]); nqubits=4)
        p = read_qasm(file)
        @test nqubits(p) == 4
        result = simulate(p)
        @test classical_register(result)[:m] == 1
        @test probabilities(result.state)[1] ≈ 1
        before = read(file, String)
        @test_throws ArgumentError write_qasm(file, QCircuit([QSelect(1,1)]))
        @test read(file, String) == before
    end
    for bad in ("qubit[0] q;", "qubit q; bit q;", "qubit q; x q[0];",
                "qubit[2] q; x q[2];", "qubit q; x q", "qubit q; rx() q;",
                "qubit q; x(2) q;", "qubit q; cx q,q;", "qubit q; mysterious q;",
                "qubit q; rx(1/0) q;", "qubit[1] a; qubit[2] b; cx a,b;",
                "qubit[1] q; bit b; b = measure q;", "qubit q; reset missing;",
                "gate bad a { unknown a; }", "gate bad a { bad a; }",
                "for int i in [0:1] { }", "include \"arbitrary.inc\";", "/* unfinished")
        @test_throws ArgumentError parse_body(bad)
    end
    @test_throws ArgumentError parse_qasm("OPENQASM 2.0;")
    @test_throws ArgumentError parse_qasm("qubit q; x q;")
    @test_throws ArgumentError write_qasm(QCircuit([BitFlip(1; p=0.2)]))
end

@testset "OpenQASM register order, broadcast angles and source lines" begin
    header = "OPENQASM 3.0; include \"stdgates.inc\";\n"
    n = 256
    declarations = join("qubit q$i; bit c$i;\n" for i in 1:n)
    operations = join("h q$i; c$i = measure q$i;\n" for i in 1:n)
    program = parse_qasm(header * declarations * operations)
    @test nqubits(program) == n
    @test length(program.circuit) == 2n
    @test all(i -> only(positions(program.circuit[2i - 1])) == i, 1:n)

    source = header * """
        /* Unicode identifier and
           a broadcast with a scalar operand. */
        gate rotated(φ) control, target { rx(φ/2) target; cx control,target; }
        qubit single;
        qubit[3] θ;
        x single;
        rotated(π) single,θ;
        rz((π + π)/8) θ;
        """
    broadcast = parse_qasm(SubString("  " * source, 3))
    reference = QCircuit([XGate(1)])
    for i in 2:4
        push!(reference, RxGate(i, pi/2))
        push!(reference, CNOTGate(1, i))
    end
    for i in 2:4
        push!(reference, RzGate(i, pi/4))
    end
    @test storage(simulate(broadcast).state) ≈ storage(simulate(reference, StateVector(4)).state)

    missing = join(("OPENQASM 3.0;", "include \"stdgates.inc\";", "/* comment", "continued */",
                    "qubit q;", "h missing;"), "\r\n")
    @test_throws "OpenQASM line 6: unknown register 'missing'" parse_qasm(missing)
    @test_throws "OpenQASM line 5" parse_qasm("OPENQASM 3.0;\nqubit q\n/* a\nb */\n")
end

@testset "OpenQASM exports sparse register references" begin
    source = """
        OPENQASM 3.0;
        include "stdgates.inc";
        qubit[20000] θ;
        qubit extra;
        bit[20000] δ;
        h θ[19999];
        cx θ[19999], extra;
        δ[19999] = measure extra;
        """
    program = parse_qasm(source)
    serialized = write_qasm(program)
    @test serialized == source
    @test (@allocated write_qasm(program)) < 200_000
    @test occursin("qubit[1000000] q;", write_qasm(QCircuit(); nqubits=1_000_000))

    push!(program.circuit, QMeasure(1; key=Symbol("δ[019999]")))
    @test_throws "undeclared bit" write_qasm(program)
    reordered = parse_qasm("qubit q; bit[2] c;")
    condition = ClassicalCondition((Symbol("c[1]"), Symbol("c[0]")), 1)
    push!(reordered.circuit, Conditional(condition, QCircuit([XGate(1)])))
    @test_throws "one complete register" write_qasm(reordered)
end
