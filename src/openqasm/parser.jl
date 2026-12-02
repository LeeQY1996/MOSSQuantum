const identifier = r"^[\p{L}_][\p{L}_0-9]*$"
const reserved = Set(split("OPENQASM include defcalgrammar def defcal gate extern box let break continue if else end return for while in switch case default pragma input output const readonly mutable qreg qubit creg bool bit int uint float angle complex array void duration stretch gphase inv pow ctrl negctrl dim durationof delay reset measure barrier cal true false U pi π tau τ euler ℇ"))
const token_pattern = r"""\s+|//[^\r\n]*|/\*[\s\S]*?\*/|"(?:[^"\r\n]*)"|[\p{L}_][\p{L}_0-9]*|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|->|==|."""

mutable struct Parser
    source::String
    offset::Int
    token::SubString{String}
    line::Int
    program::OpenQASMProgram
    stdgates::Bool
    gates::Dict{String,Tuple}
    qregs_by_name::Dict{String,Register}
    cregs_by_name::Dict{String,Register}
end

function Parser(source)
    parser = Parser(String(source), 1, SubString(""), 1,
                    OpenQASMProgram(QCircuit(), Register[], Register[]), false,
                    Dict{String,Tuple}(), Dict{String,Register}(), Dict{String,Register}())
    return advance!(parser)
end

function advance!(p::Parser)
    while true
        matched = match(token_pattern, p.source, p.offset)
        if isnothing(matched)
            p.token = SubString("")
            return p
        end
        token = matched.match
        p.offset = matched.offset + ncodeunits(token)
        # Only whitespace and comments can span lines in this lexer.
        if isspace(first(token)) || startswith(token, "//") || startswith(token, "/*")
            p.line += count(==('\n'), token)
        else
            p.token = token
            return p
        end
    end
end
peek(p) = p.token
fail(p, message) = throw(ArgumentError("OpenQASM line $(p.line): $message"))
function take!(p::Parser)
    value = peek(p)
    isempty(value) && fail(p, "unexpected end of input")
    advance!(p)
    return value
end
function accept!(p, value)
    peek(p) == value || return false
    take!(p)
    return true
end
expect!(p, value) = accept!(p, value) || fail(p, "expected '$value', found '$(peek(p))'")

function integer!(p)
    s = peek(p)
    v = occursin(r"^[0-9]+$", s) ? tryparse(Int, s) : nothing
    isnothing(v) && fail(p, "expected a nonnegative integer")
    take!(p)
    return v
end

function angle!(p, params, minimum=0)
    s = peek(p)
    if accept!(p, "-")
        value = Expr(:negate, angle!(p, params, 3))
    elseif accept!(p, "(")
        value = angle!(p, params)
        expect!(p, ")")
    elseif s in params
        value = Symbol(take!(p))
    elseif s in ("pi","π","tau","τ","euler","ℇ")
        take!(p)
        value = s in ("pi","π") ? Float64(pi) : s in ("tau","τ") ? 2pi : exp(1)
    else
        value = occursin(r"^[0-9]+$", s) ? tryparse(BigInt, s) : tryparse(Float64, s)
        (isnothing(value) || !isfinite(value)) && fail(p, "expected a finite numeric angle, found '$s'")
        take!(p)
    end
    while true
        op = peek(p)
        precedence = op in ("+","-") ? 1 : op in ("*","/") ? 2 : -1
        precedence < minimum && break
        take!(p)
        rhs = angle!(p, params, precedence + 1)
        value = Expr(Symbol(op), value, rhs)
    end
    return value
end

angle_value(v::Number, _) = v
angle_value(v::Symbol, bindings) = bindings[v]
function angle_value(e::Expr, bindings)
    left = angle_value(first(e.args), bindings)
    e.head === :negate && return -left
    right = angle_value(last(e.args), bindings)
    e.head === :+ && return left + right
    e.head === :- && return left - right
    e.head === :* && return left * right
    iszero(right) && throw(ArgumentError("OpenQASM angle division by zero"))
    return left isa Integer && right isa Integer ? div(left, right) : left / right
end

function name!(p)
    s = peek(p)
    occursin(identifier, s) && !(s in reserved) || fail(p, "invalid identifier '$s'")
    return String(take!(p))
end

function fresh_name!(p)
    name = name!(p)
    (haskey(p.qregs_by_name, name) || haskey(p.cregs_by_name, name)) &&
        fail(p, "duplicate identifier '$name'")
    (haskey(p.gates, name) || (p.stdgates && haskey(standard, name))) &&
        fail(p, "'$name' already names a gate")
    return name
end

function declaration!(p, regs, regs_by_name)
    scalar = !accept!(p, "[")
    width = scalar ? 1 : integer!(p)
    scalar || expect!(p, "]")
    width > 0 || fail(p, "register width must be positive")
    name = fresh_name!(p)
    offset = isempty(regs) ? 0 : last(regs).first - 1 + last(regs).width
    width <= typemax(Int) - offset || fail(p, "register layout exceeds integer range")
    register = Register(name, width, scalar, offset + 1)
    push!(regs, register)
    regs_by_name[name] = register
    return register
end

function operand!(p, regs_by_name)
    name = peek(p)
    r = get(regs_by_name, name, nothing)
    isnothing(r) && fail(p, "unknown register '$name' in this operand")
    take!(p)
    if accept!(p, "[")
        r.scalar && fail(p, "scalar '$name' cannot be indexed")
        i = integer!(p)
        i < r.width || fail(p, "index $i outside '$name'")
        expect!(p, "]")
        return (reg=r, indices=(i+1:i+1), scalar=true)
    end
    return (reg=r, indices=1:r.width, scalar=r.scalar)
end
qpos(arg, i) = arg.reg.first + (arg.indices[arg.scalar ? 1 : i] - 1)
bitkeys(arg) = [Symbol(wire(arg.reg, i)) for i in arg.indices]

function list!(f, p, element_type=nothing)
    first_value = f()
    T = isnothing(element_type) ? typeof(first_value) : element_type
    result = T[first_value]
    while accept!(p, ",")
        push!(result, f())
    end
    return result
end

# Gate definitions capture only earlier signatures and formal parameters.
# They are parsed even when the gate is never called.
function call_head!(p, params)
    inverse = accept!(p, "inv")
    inverse && expect!(p, "@")
    name = take!(p)
    signature = if name == "U"
        builtin_u
    elseif name == "gphase"
        (0, 1, nothing)
    elseif haskey(p.gates, name)
        p.gates[name]
    elseif p.stdgates
        get(standard, name, nothing)
    end
    isnothing(signature) && fail(p, "unsupported or undeclared gate '$name'")
    nq, na, build = signature
    angles = if accept!(p, "(") && !accept!(p, ")")
        expressions = list!(() -> angle!(p, params), p, Union{Number,Symbol,Expr})
        expect!(p, ")")
        expressions
    else
        ()
    end
    length(angles) == na || fail(p, "'$name' expects $na angle(s)")
    return (; name, nq, build, angles, inverse)
end

function call_angles(call, bindings)
    isempty(call.angles) && return ()
    angles = Float64[angle_value(a, bindings) for a in call.angles]
    all(isfinite, angles) || throw(ArgumentError("OpenQASM angle exceeds finite range"))
    return angles
end

function build_call(call, qs, angles, phase_wire)
    if call.name == "gphase"
        phase_wire > 0 || throw(ArgumentError("gphase requires a declared qubit"))
        op = QuantumGate(phase_wire, cis(only(angles)) * I₂)
    else
        op = call.build(qs..., angles...)
    end
    return call.inverse ? op' : op
end

function gate_definition!(p)
    name = fresh_name!(p)
    params = if accept!(p, "(") && !accept!(p, ")")
        names = list!(() -> name!(p), p)
        expect!(p, ")")
        names
    else
        String[]
    end
    wires = list!(() -> name!(p), p)
    allunique(vcat(params, wires)) || fail(p, "duplicate formal in gate '$name'")
    expect!(p, "{")
    body = []
    while !accept!(p, "}")
        call = call_head!(p, params)
        indices = if call.nq > 0
            list!(p) do
                index = findfirst(==(peek(p)), wires)
                isnothing(index) && fail(p, "expected a formal qubit in gate '$name'")
                take!(p)
                index
            end
        else
            Int[]
        end
        length(indices) == call.nq && allunique(indices) || fail(p, "invalid operands for '$(call.name)'")
        expect!(p, ";")
        push!(body, (call, indices))
    end
    nq = length(wires)
    parameters = Symbol.(params)
    function build(args...)
        bindings = isempty(parameters) ? () : Dict(zip(parameters, args[nq+1:end]))
        circuit = QCircuit()
        for (call, indices) in body
            push!(circuit, build_call(call, [args[i] for i in indices], call_angles(call, bindings), first(args)))
        end
        return circuit
    end
    p.gates[name] = (nq, length(params), build)
end

function gate!(p, circuit)
    call = call_head!(p, ())
    if call.nq == 0
        push!(circuit, build_call(call, (), call_angles(call, ()), isempty(p.program.qregs) ? 0 : 1))
        return
    end
    args = list!(() -> operand!(p, p.qregs_by_name), p)
    length(args) == call.nq || fail(p, "'$(call.name)' expects $(call.nq) quantum operand(s)")
    width = nothing
    for arg in args
        arg.scalar && continue
        count = length(arg.indices)
        isnothing(width) || width == count || fail(p, "broadcast register widths differ")
        width = count
    end
    angles = nothing
    qs = Vector{Int}(undef, length(args))
    for i in 1:something(width, 1)
        for j in eachindex(args)
            qs[j] = qpos(args[j], i)
        end
        allunique(qs) || fail(p, "a gate cannot use a qubit twice")
        isnothing(angles) && (angles = call_angles(call, ()))
        push!(circuit, build_call(call, qs, angles, first(qs)))
    end
end

function measure!(p::Parser, circuit, src, dest)
    if !isnothing(dest)
        src.scalar == dest.scalar && length(src.indices) == length(dest.indices) ||
            fail(p, "measurement source and destination must have the same shape")
    end
    for (j,i) in enumerate(src.indices)
        key = isnothing(dest) ? nothing : Symbol(wire(dest.reg, dest.indices[j]))
        push!(circuit, QMeasure(src.reg.first + (i-1); auto_reset=false, key))
    end
end

function branch!(p)
    circuit = QCircuit()
    if accept!(p, "{")
        while !accept!(p, "}")
            statement!(p, circuit)
        end
    else
        statement!(p, circuit)
    end
    return circuit
end

function statement!(p, circuit; global_scope=false)
    qregs, cregs = p.qregs_by_name, p.cregs_by_name
    if global_scope && accept!(p, "include")
        expect!(p, "\"stdgates.inc\"")
        any(name -> haskey(standard, name), Iterators.flatten((keys(qregs), keys(cregs)))) &&
            fail(p, "standard gate name already declared")
        any(k -> haskey(standard, k), keys(p.gates)) && fail(p, "standard gate already defined")
        p.stdgates = true
    elseif global_scope && accept!(p, "gate")
        gate_definition!(p)
        return
    elseif global_scope && accept!(p, "qubit")
        declaration!(p, p.program.qregs, qregs)
    elseif global_scope && accept!(p, "bit")
        r = declaration!(p, p.program.cregs, cregs)
        if accept!(p, "=")
            expect!(p, "measure")
            measure!(p, circuit, operand!(p,qregs), (reg=r, indices=1:r.width, scalar=r.scalar))
        end
    elseif accept!(p, "measure")
        src = operand!(p, qregs)
        dest = accept!(p, "->") ? operand!(p, cregs) : nothing
        measure!(p, circuit, src, dest)
    elseif haskey(cregs, peek(p))
        dest = operand!(p, cregs)
        expect!(p, "=")
        expect!(p, "measure")
        measure!(p, circuit, operand!(p,qregs), dest)
    elseif accept!(p, "reset")
        a = operand!(p,qregs)
        for i in a.indices
            push!(circuit, ResetChannel(a.reg.first + (i-1)))
        end
    elseif accept!(p, "barrier")
        peek(p) == ";" || list!(() -> operand!(p,qregs), p)
    elseif accept!(p, "if")
        expect!(p, "(")
        negated = accept!(p, "!")
        arg = operand!(p, cregs)
        value = if !negated && accept!(p, "==")
            accept!(p, "true") ? 1 : accept!(p, "false") ? 0 : integer!(p)
        else
            length(arg.indices) == 1 || fail(p, "register conditions require an integer comparison")
            Int(!negated)
        end
        expect!(p, ")")
        condition = ClassicalCondition(bitkeys(arg), value)
        yes = branch!(p)
        no = accept!(p, "else") ? branch!(p) : QCircuit()
        push!(circuit, Conditional(condition, yes; otherwise=no))
        return
    else
        gate!(p, circuit)
    end
    expect!(p, ";")
end

"""Parse OpenQASM 3.0 circuit source into an executable program. See the OpenQASM guide for supported statements."""
function parse_qasm(source::AbstractString)
    p = Parser(source)
    if accept!(p, "OPENQASM")
        peek(p) in ("3", "3.0") || fail(p, "expected OpenQASM version 3.0")
        take!(p)
        expect!(p, ";")
    end
    while !isempty(peek(p))
        statement!(p, p.program.circuit; global_scope=true)
    end
    return p.program
end

"""Read OpenQASM 3.0 source from an IO stream or a file path."""
read_qasm(source::Union{IO,AbstractString}) = parse_qasm(read(source, String))
