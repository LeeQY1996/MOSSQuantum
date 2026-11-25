const gate_names = Dict(build => name for (name, (_,_,build)) in standard if build isa Type)

function classical_keys!(keys, circuit)
    for op in circuit
        if op isa QMeasure && !isnothing(op.key)
            push!(keys, op.key)
        elseif op isa Conditional
            append!(keys, op.condition.keys)
            classical_keys!(keys, op.then_branch)
            classical_keys!(keys, op.else_branch)
        elseif op isa QCircuit
            classical_keys!(keys, op)
        end
    end
    return unique!(keys)
end

function native_layout(circuit, width)
    width >= 0 || throw(ArgumentError("qubit count must be nonnegative"))
    cregs = Register[]
    for key in classical_keys!(Symbol[], circuit)
        name = String(key)
        occursin(identifier, name) && !(name in reserved) && !haskey(standard, name) ||
            throw(ArgumentError("classical key '$name' needs a valid OpenQASM scalar name or an imported register layout"))
        push!(cregs, Register(name, 1, true, length(cregs)+1))
    end
    name = "q"
    while any(r -> r.name == name, cregs)
        name *= "_"
    end
    qregs = width == 0 ? Register[] : [Register(name, width, false, 1)]
    return OpenQASMProgram(circuit, qregs, cregs)
end

# Factor a single-qubit unitary as exp(i*g) P(p) Ry(t) P(l).
function euler_angles(m)
    size(m) == (2,2) || throw(ArgumentError("expected a single-qubit target matrix"))
    precision = eps(real(float(one(eltype(m)))))
    isapprox(m' * m, I; rtol=max(1e-12, 8precision)) ||
        throw(ArgumentError("OpenQASM gates require a unitary matrix"))
    a, c, b, d = m
    t = 2atan(abs(c), abs(a))
    if abs(a) >= abs(c)
        g = angle(a)
        p = iszero(c) ? 0.0 : angle(c) - g
        l = angle(d) - g - p
    else
        g = iszero(a) ? 0.0 : angle(a)
        p = angle(c) - g
        l = angle(-b) - g
    end
    return t,p,l,g
end

function condition_text(cond, cregs, bits)
    cond.source == :reported || throw(ArgumentError("cannot export physical-only feedback"))
    if length(cond.keys) == 1 && only(cond.keys) in bits
        # A single bit compares to a bit literal, also accepted by Qiskit.
        return "$(only(cond.keys)) == $(cond.value == 1 ? "true" : "false")"
    end
    for r in cregs
        if length(cond.keys) == r.width && all(cond.keys[i] == Symbol(wire(r,i)) for i in 1:r.width)
            return "$(r.name) == $(cond.value)"
        end
    end
    throw(ArgumentError("condition must compare one declared bit or one complete register"))
end

function emit!(io, circuit, p, qnames, bits, indent="")
    for op in circuit
        if op isa QCircuit
            emit!(io, op, p, qnames, bits, indent)
            continue
        elseif op isa Conditional
            condition = condition_text(op.condition, p.cregs, bits)
            println(io, indent, "if (", condition, ") {")
            emit!(io, op.then_branch, p, qnames, bits, indent * "  ")
            if !isempty(op.else_branch)
                println(io, indent, "} else {")
                emit!(io, op.else_branch, p, qnames, bits, indent * "  ")
            end
            println(io, indent, "}")
            continue
        end
        pos = positions(op)
        allunique(pos) || throw(ArgumentError("a gate cannot use a qubit twice"))
        args = join((qnames[i] for i in pos), ", ")
        line(s) = println(io, indent, s, ";")
        if op isa QMeasure
            op.keep || throw(ArgumentError("OpenQASM measurement must keep the qubit"))
            isnothing(op.key) || op.key in bits || throw(ArgumentError("undeclared bit $(op.key)"))
            dest = isnothing(op.key) ? "" : "$(op.key) = "
            line(dest * "measure " * args)
            op.auto_reset && line("reset " * args)
        elseif op isa QuantumMap{1} && kraus_matrices(op) == kraus_matrices(ResetChannel(1))
            line("reset " * args)
        elseif op isa AdjointQuantumGate && op.parent isa Union{SGate,TGate}
            line((op.parent isa SGate ? "sdg " : "tdg ") * args)
        elseif op isa Gate && haskey(gate_names, typeof(op isa AdjointQuantumGate ? op.parent : op))
            parent = op isa AdjointQuantumGate ? op.parent : op
            pars = parameters(parent)
            isnothing(pars) || all(isfinite, pars) || throw(ArgumentError("gate angles must be finite"))
            angles = isnothing(pars) ? "" : "(" * join(pars, ", ") * ")"
            prefix = op isa AdjointQuantumGate ? "inv @ " : ""
            line(prefix * gate_names[typeof(parent)] * angles * " " * args)
        elseif op isa CONTROLGate || (op isa AdjointQuantumGate && op.parent isa CONTROLGate)
            target = op isa CONTROLGate ? op.target : op.parent.target'
            angles = euler_angles(target)
            line("cu(" * join(angles, ", ") * ") " * args)
        elseif op isa Gate{1}
            t, phi, lambda, g = euler_angles(mat(op))
            iszero(lambda) || line("p($lambda) $args")
            iszero(t) || line("ry($t) $args")
            iszero(phi) || line("p($phi) $args")
            iszero(g) || line("gphase($g)")
        else
            throw(ArgumentError("unsupported OpenQASM export instruction $(typeof(op))"))
        end
    end
end

"""Serialize an imported program to OpenQASM 3.0 text, preserving register declarations."""
function write_qasm(p::OpenQASMProgram)
    validate_positions(p.circuit, nqubits(p))
    io = IOBuffer()
    println(io, "OPENQASM 3.0;\ninclude \"stdgates.inc\";")
    for (kind, regs) in (("qubit",p.qregs), ("bit",p.cregs)), r in regs
        haskey(standard, r.name) && throw(ArgumentError("register '$(r.name)' collides with stdgates.inc"))
        size = r.scalar ? "" : "[$(r.width)]"
        println(io, kind, size, " ", r.name, ";")
    end
    qnames = [wire(r,i) for r in p.qregs for i in 1:r.width]
    bits = Set(Symbol(wire(r,i)) for r in p.cregs for i in 1:r.width)
    emit!(io, p.circuit, p, qnames, bits)
    return String(Base.take!(io))
end

"""Serialize a native circuit. Supply nqubits to include unused trailing qubits."""
write_qasm(c::QCircuit; nqubits::Int=maximum(positions(c); init=0)) = write_qasm(native_layout(c, nqubits))

"""Write a supported circuit or program to an IO stream or file path."""
function write_qasm(dest::Union{IO,AbstractString}, circuit; kwargs...)
    source = write_qasm(circuit; kwargs...)
    return write(dest, source)
end
