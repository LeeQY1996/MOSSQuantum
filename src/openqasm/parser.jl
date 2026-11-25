const identifier = r"^[\p{L}_][\p{L}_0-9]*$"
const reserved = Set(split("OPENQASM include defcalgrammar def defcal gate extern box let break continue if else end return for while in switch case default pragma input output const readonly mutable qreg qubit creg bool bit int uint float angle complex array void duration stretch gphase inv pow ctrl negctrl dim durationof delay reset measure barrier cal true false U pi π tau τ euler ℇ"))
const token_pattern = r"""\s+|//[^\r\n]*|/\*[\s\S]*?\*/|"(?:[^"\r\n]*)"|[\p{L}_][\p{L}_0-9]*|(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|->|==|."""

mutable struct Parser
    tokens::Vector{Tuple{String,Int}}
    index::Int
    program::OpenQASMProgram
    stdgates::Bool
    gates::Dict{String,Tuple}
end

function Parser(source)
    line = 1
    tokens = Tuple{String,Int}[]
    for m in eachmatch(token_pattern, source)
        s = m.match
        if !isspace(first(s)) && !startswith(s,"//") && !startswith(s,"/*")
            push!(tokens, (s, line))
        end
        line += count(==('\n'), s)
    end
    push!(tokens, ("", line))
    return Parser(tokens, 1, OpenQASMProgram(QCircuit(), Register[], Register[]), false, Dict{String,Tuple}())
end
peek(p) = p.tokens[p.index][1]
fail(p, message) = throw(ArgumentError("OpenQASM line $(p.tokens[p.index][2]): $message"))
function take!(p::Parser)
    value = peek(p)
    isempty(value) && fail(p, "unexpected end of input")
    p.index += 1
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
    return take!(p)
end

function fresh_name!(p)
    name = name!(p)
    any(r -> r.name == name, Iterators.flatten((p.program.cregs,p.program.qregs))) &&
        fail(p, "duplicate identifier '$name'")
    (haskey(p.gates, name) || (p.stdgates && haskey(standard, name))) &&
        fail(p, "'$name' already names a gate")
    return name
end

function declaration!(p, regs)
    scalar = !accept!(p, "[")
    width = scalar ? 1 : integer!(p)
    scalar || expect!(p, "]")
    width > 0 || fail(p, "register width must be positive")
    name = fresh_name!(p)
    offset = isempty(regs) ? 0 : last(regs).first - 1 + last(regs).width
    width <= typemax(Int) - offset || fail(p, "register layout exceeds integer range")
    push!(regs, Register(name, width, scalar, offset + 1))
    return last(regs)
end

function operand!(p, regs)
    name = peek(p)
    index = findfirst(r -> r.name == name, regs)
    isnothing(index) && fail(p, "unknown register '$name' in this operand")
    take!(p)
    r = regs[index]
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
        []
    end
    length(angles) == na || fail(p, "'$name' expects $na angle(s)")
    return (; name, nq, build, angles, inverse)
end

function build_call(call, qs, bindings, phase_wire)
    angles = [Float64(angle_value(a, bindings)) for a in call.angles]
    all(isfinite, angles) || throw(ArgumentError("OpenQASM angle exceeds finite range"))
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
    function build(args...)
        bindings = Dict(zip(Symbol.(params), args[nq+1:end]))
        circuit = QCircuit()
        for (call, indices) in body
            push!(circuit, build_call(call, [args[i] for i in indices], bindings, first(args)))
        end
        return circuit
    end
    p.gates[name] = (nq, length(params), build)
end

function gate!(p, circuit)
    call = call_head!(p, ())
    if call.nq == 0
        push!(circuit, build_call(call, (), (), isempty(p.program.qregs) ? 0 : 1))
        return
    end
    args = list!(() -> operand!(p, p.program.qregs), p)
    length(args) == call.nq || fail(p, "'$(call.name)' expects $(call.nq) quantum operand(s)")
    widths = unique(length(a.indices) for a in args if !a.scalar)
    length(widths) <= 1 || fail(p, "broadcast register widths differ")
    for i in 1:(isempty(widths) ? 1 : only(widths))
        qs = map(a -> qpos(a,i), args)
        allunique(qs) || fail(p, "a gate cannot use a qubit twice")
        push!(circuit, build_call(call, qs, (), first(qs)))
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
    qregs, cregs = p.program.qregs, p.program.cregs
    if global_scope && accept!(p, "include")
        expect!(p, "\"stdgates.inc\"")
        any(r -> haskey(standard, r.name), Iterators.flatten((qregs,cregs))) &&
            fail(p, "standard gate name already declared")
        any(k -> haskey(standard, k), keys(p.gates)) && fail(p, "standard gate already defined")
        p.stdgates = true
    elseif global_scope && accept!(p, "gate")
        gate_definition!(p)
        return
    elseif global_scope && accept!(p, "qubit")
        declaration!(p, qregs)
    elseif global_scope && accept!(p, "bit")
        r = declaration!(p, cregs)
        if accept!(p, "=")
            expect!(p, "measure")
            measure!(p, circuit, operand!(p,qregs), (reg=r, indices=1:r.width, scalar=r.scalar))
        end
    elseif accept!(p, "measure")
        src = operand!(p, qregs)
        dest = accept!(p, "->") ? operand!(p, cregs) : nothing
        measure!(p, circuit, src, dest)
    elseif any(r -> r.name == peek(p), cregs)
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
