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

function classical_wire(registers, key)
    name = String(key)
    register = get(registers, name, nothing)
    !isnothing(register) && register.scalar && return (register, 1)
    indexed = match(r"^(.+)\[(0|[1-9][0-9]*)\]$", name)
    isnothing(indexed) && return nothing
    register = get(registers, indexed.captures[1], nothing)
    (isnothing(register) || register.scalar) && return nothing
    index = tryparse(Int, indexed.captures[2])
    return !isnothing(index) && index < register.width ? (register, index + 1) : nothing
end

function condition_text(cond, bit::B) where {B}
    cond.source == :reported || throw(ArgumentError("cannot export physical-only feedback"))
    first_wire = bit(first(cond.keys))
    if !isnothing(first_wire)
        if length(cond.keys) == 1
            # A single bit compares to a bit literal, also accepted by Qiskit.
            return "$(only(cond.keys)) == $(cond.value == 1 ? "true" : "false")"
        end
        register, _ = first_wire
        if length(cond.keys) == register.width &&
                all(i -> bit(cond.keys[i]) == (register, i), eachindex(cond.keys))
            return "$(register.name) == $(cond.value)"
        end
    end
    throw(ArgumentError("condition must compare one declared bit or one complete register"))
end

function emit_line!(io, indent, qname::Q, positions, prefix...) where {Q}
    print(io, indent, prefix...)
    join(io, (qname(position) for position in positions), ", ")
    println(io, ';')
end

function emit!(io, circuit, qname::Q, bit::B, indent="") where {Q,B}
    for op in circuit
        if op isa QCircuit
            emit!(io, op, qname, bit, indent)
            continue
        elseif op isa Conditional
            condition = condition_text(op.condition, bit)
            println(io, indent, "if (", condition, ") {")
            emit!(io, op.then_branch, qname, bit, indent * "  ")
            if !isempty(op.else_branch)
                println(io, indent, "} else {")
                emit!(io, op.else_branch, qname, bit, indent * "  ")
            end
            println(io, indent, "}")
            continue
        end
        pos = positions(op)
        allunique(pos) || throw(ArgumentError("a gate cannot use a qubit twice"))
        if op isa QMeasure
            op.keep || throw(ArgumentError("OpenQASM measurement must keep the qubit"))
            isnothing(op.key) || !isnothing(bit(op.key)) || throw(ArgumentError("undeclared bit $(op.key)"))
            if isnothing(op.key)
                emit_line!(io, indent, qname, pos, "measure ")
            else
                emit_line!(io, indent, qname, pos, op.key, " = measure ")
            end
            op.auto_reset && emit_line!(io, indent, qname, pos, "reset ")
        elseif op isa QuantumMap{1} && kraus_matrices(op) == kraus_matrices(ResetChannel(1))
            emit_line!(io, indent, qname, pos, "reset ")
        elseif op isa AdjointQuantumGate && op.parent isa Union{SGate,TGate}
            name = op.parent isa SGate ? "sdg " : "tdg "
            emit_line!(io, indent, qname, pos, name)
        elseif op isa Gate && haskey(gate_names, typeof(op isa AdjointQuantumGate ? op.parent : op))
            parent = op isa AdjointQuantumGate ? op.parent : op
            pars = parameters(parent)
            isnothing(pars) || all(isfinite, pars) || throw(ArgumentError("gate angles must be finite"))
            angles = isnothing(pars) ? "" : "(" * join(pars, ", ") * ")"
            prefix = op isa AdjointQuantumGate ? "inv @ " : ""
            emit_line!(io, indent, qname, pos, prefix, gate_names[typeof(parent)], angles, ' ')
        elseif op isa CONTROLGate || (op isa AdjointQuantumGate && op.parent isa CONTROLGate)
            target = op isa CONTROLGate ? op.target : op.parent.target'
            angles = euler_angles(target)
            emit_line!(io, indent, qname, pos, "cu(", join(angles, ", "), ") ")
        elseif op isa Gate{1}
            t, phi, lambda, g = euler_angles(mat(op))
            iszero(lambda) || emit_line!(io, indent, qname, pos, "p(", lambda, ") ")
            iszero(t) || emit_line!(io, indent, qname, pos, "ry(", t, ") ")
            iszero(phi) || emit_line!(io, indent, qname, pos, "p(", phi, ") ")
            iszero(g) || println(io, indent, "gphase(", g, ");")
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
    # Resolve only the wires referenced by instructions.
    register_ends = cumsum(Int[r.width for r in p.qregs])
    qnames = Dict{Int,String}()
    qname(position) = get!(qnames, position) do
        index = searchsortedfirst(register_ends, position)
        offset = index == 1 ? 0 : register_ends[index-1]
        wire(p.qregs[index], position - offset)
    end
    registers = Dict(r.name => r for r in p.cregs)
    bits = Dict{Symbol,Union{Nothing,Tuple{Register,Int}}}()
    bit(key) = get!(bits, key) do
        classical_wire(registers, key)
    end
    emit!(io, p.circuit, qname, bit)
    return String(Base.take!(io))
end

"""Serialize a native circuit. Supply nqubits to include unused trailing qubits."""
write_qasm(c::QCircuit; nqubits::Int=maximum(positions(c); init=0)) = write_qasm(native_layout(c, nqubits))

"""Write a supported circuit or program to an IO stream or file path."""
function write_qasm(dest::Union{IO,AbstractString}, circuit; kwargs...)
    source = write_qasm(circuit; kwargs...)
    return write(dest, source)
end
