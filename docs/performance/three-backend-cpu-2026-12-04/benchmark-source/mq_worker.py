"""Time unfused public mqvector circuit application with exact state restoration."""

from collections import Counter
import csv
import hashlib
import json
import os
from pathlib import Path
import sys
import time

import mindquantum as mq
from mindquantum.core.circuit import Circuit
from mindquantum.core.gates import RX, RY, RZ, X
from mindquantum.simulator import Simulator
import numpy as np

ROTATIONS = {"RX": RX, "RY": RY, "RZ": RZ}


def native_threads():
    threads = {}
    for task in Path("/proc/self/task").iterdir():
        try:
            status = (task / "status").read_text()
            fields = (task / "stat").read_text().rsplit(")", 1)[1].split()
        except FileNotFoundError:
            continue
        mask = next(line.split(":", 1)[1].strip() for line in status.splitlines()
                    if line.startswith("Cpus_allowed_list:"))
        threads[task.name] = mask, int(fields[11]) + int(fields[12])
    return threads


def load_circuit(path):
    qubits, *rows = path.read_text().splitlines()
    gates = []
    for row in rows:
        gate, qubit, value = row.split("\t")
        q = int(qubit)
        gates.append(X.on(int(value), q) if gate == "CNOT" else ROTATIONS[gate](float(value)).on(q))
    circuit = Circuit(gates)
    if len(circuit.get_cpp_obj()) != len(gates) or circuit.params_name:
        raise RuntimeError(f"unexpected native circuit for {path.name}")
    return int(qubits), circuit


def verify_affinity(cpus):
    masks = [mask for mask, _ in native_threads().values()]
    if set(masks) != set(cpus.split(",")):
        raise RuntimeError(f"MindQuantum threads did not bind to {cpus}: {masks}")
    return sorted(masks, key=int)


def main(directory, cpus, warmups, samples, *cases):
    root = Path(directory)
    warmups, samples = int(warmups), int(samples)
    if int(os.environ["OMP_NUM_THREADS"]) != len(cpus.split(",")):
        raise RuntimeError("OpenMP thread cap and CPU list differ")
    core = Path(mq._mq_vector.__file__)
    metadata = dict(version=mq.__version__, numpy=np.__version__, cpus=cpus, simulator="mqvector",
                    binary_sha256=hashlib.sha256(core.read_bytes()).hexdigest())
    verify_on_first_case = True
    with (root / "mindquantum.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        for case in cases:
            n, circuit = load_circuit(root / f"{case}.tsv")
            initial = np.fromfile(root / f"input{n}.c128", dtype=np.complex128)
            simulator = Simulator("mqvector", n, seed=9142, dtype=mq.complex128)
            if simulator.backend.name != "mqvector" or simulator.dtype != mq.complex128:
                raise RuntimeError("MindQuantum did not select CPU mqvector double precision")
            # The public setter normalizes again. The native setter preserves the fixture bytes.
            simulator.backend.sim.set_qs(initial)
            copy_state = case == "qcbm25-prefix"
            state = simulator.copy() if copy_state else simulator
            restored = state.get_qs()
            if not np.array_equal(restored.view(np.uint64), initial.view(np.uint64)):
                raise RuntimeError(f"MindQuantum did not restore {case} exactly")
            del restored
            if copy_state:
                del initial
            if verify_on_first_case and n < 14:
                probe = Simulator("mqvector", 14, dtype=mq.complex128)
                probe.apply_circuit(Circuit([RX(0.3).on(0), X.on(13, 0)]))
                metadata["native_thread_affinity"] = verify_affinity(cpus)
                verify_on_first_case = False
            activity = Counter()
            for trial in range(warmups + samples):
                if copy_state:
                    state = simulator.copy()
                    before = native_threads()
                else:
                    state.backend.sim.set_qs(initial)
                start = time.perf_counter_ns()
                result = state.apply_circuit(circuit)
                elapsed = (time.perf_counter_ns() - start) / 1e9
                after = native_threads() if copy_state else None
                if result is not None:
                    raise RuntimeError(f"unexpected measurements in {case}")
                if verify_on_first_case:
                    metadata["native_thread_affinity"] = verify_affinity(cpus)
                    verify_on_first_case = False
                if trial >= warmups:
                    writer.writerow((case, "default", elapsed))
                    if copy_state:
                        for tid, (mask, ticks) in after.items():
                            delta = ticks - before.get(tid, (mask, 0))[1]
                            if delta > 0:
                                activity[mask] += delta
            if copy_state:
                if set(activity) != set(cpus.split(",")):
                    raise RuntimeError(f"unexpected CPU activity for {case}: {activity}")
                metadata["timed_cpu_ticks"] = dict(activity)
            final = state.get_qs()
            if final.dtype != np.complex128 or final.shape != (1 << n,):
                raise RuntimeError(f"unexpected state-vector shape or precision for {case}")
            final.tofile(root / f"mindquantum-{case}-default.c128")
    (root / "mindquantum-meta.json").write_text(json.dumps(metadata) + "\n")


if __name__ == "__main__":
    main(*sys.argv[1:])
