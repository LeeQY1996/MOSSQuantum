module OpenQASM

using ..MOSSQuantum
using ..MOSSQuantum.Gates: I₂
using LinearAlgebra: I
import ..MOSSQuantum: nqubits, simulate, execute

# A scalar and an array of length one have different broadcasting rules.
struct Register
    name::String
    width::Int
    scalar::Bool
    first::Int
end
wire(r::Register, i) = r.scalar ? r.name : "$(r.name)[$(i - 1)]"

"""An imported OpenQASM 3.0 circuit and its declared quantum and classical registers."""
struct OpenQASMProgram
    circuit::QCircuit
    qregs::Vector{Register}
    cregs::Vector{Register}
end
nqubits(p::OpenQASMProgram) = sum(r -> r.width, p.qregs; init=0)

function initial_bits(p)
    isempty(p.cregs) && return nothing
    return Dict(Symbol(wire(r, i)) => 0 for r in p.cregs for i in 1:r.width)
end

function simulate(p::OpenQASMProgram, state=StateVector(nqubits(p)); kwargs...)
    nqubits(state) == nqubits(p) || throw(DimensionMismatch("state must match the declared qubit count"))
    return simulate(p.circuit, state; classical=initial_bits(p), kwargs...)
end

function execute(p::OpenQASMProgram, state=StateVector(nqubits(p)); kwargs...)
    nqubits(state) == nqubits(p) || throw(DimensionMismatch("state must match the declared qubit count"))
    return execute(p.circuit, state; classical=initial_bits(p), kwargs...)
end

# name => (number of qubits, number of angles, constructor)
const standard = Dict(
    "x" => (1,0,XGate), "y" => (1,0,YGate), "z" => (1,0,ZGate),
    "h" => (1,0,HGate), "s" => (1,0,SGate), "t" => (1,0,TGate),
    "sdg" => (1,0,q -> SGate(q)'), "tdg" => (1,0,q -> TGate(q)'),
    "sx" => (1,0,sqrtXGate), "id" => (1,0,q -> PHASEGate(q, 0.0)),
    "rx" => (1,1,RxGate), "ry" => (1,1,RyGate), "rz" => (1,1,RzGate),
    "p" => (1,1,PHASEGate), "cx" => (2,0,CNOTGate), "cz" => (2,0,CZGate),
    "swap" => (2,0,SWAPGate), "ccx" => (3,0,TOFFOLIGate), "cswap" => (3,0,FREDKINGate),
    "crx" => (2,1,CRxGate), "cry" => (2,1,CRyGate), "crz" => (2,1,CRzGate),
    "cp" => (2,1,CPHASEGate), "ch" => (2,0,(a,b) -> CONTROLGate(a,b,H)),
    "cy" => (2,0,(a,b) -> CONTROLGate(a,b,Y)),
    "cu" => (2,4,(a,b,t,p,l,g) -> CONTROLGate(a,b,cis(g)*u_matrix(t,p,l))),
)
u_matrix(t,p,l) = [cos(t/2) -cis(l)*sin(t/2); cis(p)*sin(t/2) cis(p+l)*cos(t/2)]
# The published 3.0 definition of U includes exp(i*theta/2).
const builtin_u = (1,3,(q,t,p,l) -> QuantumGate(q, cis(t/2)*u_matrix(t,p,l)))

include("parser.jl")
include("writer.jl")

end
using .OpenQASM: OpenQASMProgram, parse_qasm, read_qasm, write_qasm
