OPENQASM 3.0;
include "stdgates.inc";
gate entangle _gate_q_0, _gate_q_1 {
  ry(0.64) _gate_q_1;
  cx _gate_q_1, _gate_q_0;
}
qubit[4] q;
h q[2];
s q[2];
entangle q[2], q[0];
crx(-0.39) q[0], q[1];
swap q[0], q[2];
