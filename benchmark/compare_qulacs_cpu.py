#!/usr/bin/env python3
"""Compare unfused CPU state-vector circuit execution on matched physical cores."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
DEFAULT_CASES = ("qcbm17", "qcbm20", "chain20")
CASES = (*DEFAULT_CASES, "rx20", "ry20", "rz20", "cnot20", "qcbm25-prefix", "smoke")


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def moss_source_sha256(source):
    source = Path(source).resolve().parent
    files = [(str(path.relative_to(source)), sha256(path)) for path in sorted(source.rglob("*.jl"))]
    return hashlib.sha256(json.dumps(files).encode()).hexdigest()


def qcbm(n, depth, *, prefix_only=False):
    import numpy as np

    rng = np.random.RandomState(20261202 + n)
    ring = [("CNOT", q, (q + 1) % n) for q in range(n)]
    gates = []
    for layer in range(depth + 1):
        pattern = ("RX", "RZ") if layer == 0 else (
            ("RZ", "RX") if layer == depth else ("RZ", "RX", "RZ")
        )
        gates.extend((gate, q, -rng.random_sample()) for q in range(n) for gate in pattern)
        if layer < depth:
            gates.extend(ring)
        if prefix_only:
            break
    return gates


def chain(n, depth):
    import numpy as np

    rng = np.random.default_rng(20261204 + n)
    rotations = ("RX", "RY", "RZ")
    gates = []
    for layer in range(depth):
        angles = rng.uniform(-np.pi, np.pi, n)
        gates.extend((rotations[(layer + q + 1) % 3], q, angles[q]) for q in range(n))
        gates.extend(("CNOT", q, q + 1) for q in range(n - 1))
    return gates


def fixture(name):
    if name == "smoke":
        return 4, chain(4, 2) + [("CNOT", 3, 0)]
    if name == "qcbm25-prefix":
        return 25, qcbm(25, 10, prefix_only=True)
    if name == "qcbm17":
        return 17, qcbm(17, 10)
    gates = chain(20, 10) if name in ("chain20", "ry20") else qcbm(20, 10)
    if name in ("rx20", "ry20", "rz20", "cnot20"):
        gates = [gate for gate in gates if gate[0] == name[:-2].upper()]
    return 20, gates


def physical_cpus():
    topology = {}
    for cpu in sorted(os.sched_getaffinity(0)):
        path = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
        topology[cpu] = tuple(int((path / name).read_text()) for name in ("physical_package_id", "core_id"))
    return topology


def choose_cpus(cpus, threads, topology):
    if cpus is None:
        sockets = {}
        for cpu, (socket, core) in topology.items():
            sockets.setdefault(socket, {}).setdefault(core, cpu)
        cpus = tuple(max(sockets.values(), key=len).values())
    if any(cpu not in topology for cpu in cpus):
        raise ValueError("requested CPUs must be in the process affinity mask")
    physical = [topology[cpu] for cpu in cpus]
    if len(set(physical)) != len(cpus) or len({socket for socket, _ in physical}) != 1:
        raise ValueError("choose distinct physical cores on one CPU socket")
    if threads is None:
        threads = sorted({1, min(8, len(cpus))})
    if any(n < 1 or n > len(cpus) for n in threads) or len(set(threads)) != len(threads):
        raise ValueError("thread counts must be distinct and between 1 and the number of chosen cores")
    return cpus, sorted(threads)


def squared_norm(state):
    import numpy as np

    components = state.view(np.float64)
    return np.einsum("i,i->", components, components, optimize=False)


def prepare_fixtures(root, names):
    import numpy as np

    cases = {}
    for name in names:
        n, gates = fixture(name)
        path = root / f"{name}.tsv"
        path.write_text(f"{n}\n" + "".join(f"{gate}\t{q}\t{value}\n" for gate, q, value in gates))
        cases[name] = dict(qubits=n, gates=len(gates), gate_sha256=sha256(path))
    for n in sorted({case["qubits"] for case in cases.values()}):
        rng = np.random.default_rng(9142 + n)
        initial = rng.standard_normal((1 << n, 2)).view(np.complex128).ravel()
        initial /= np.sqrt(squared_norm(initial))
        initial.tofile(root / f"input{n}.c128")
        initial_sha256 = hashlib.sha256(initial.view(np.uint8)).hexdigest()
        for case in cases.values():
            if case["qubits"] == n:
                case["initial_sha256"] = initial_sha256
    return cases


def verify_openmp_cores(qulacs, cpus):
    probe = qulacs.QuantumCircuit(13)
    probe.add_CNOT_gate(0, 12)
    probe.update_quantum_state(qulacs.QuantumState(13))
    masks = []
    for task in Path("/proc/self/task").iterdir():
        try:
            status = (task / "status").read_text()
        except FileNotFoundError:
            continue
        masks.append(next(line.split(":", 1)[1].strip() for line in status.splitlines()
                          if line.startswith("Cpus_allowed_list:")))
    if sorted(masks) != sorted(cpus.split(",")):
        raise RuntimeError(f"Qulacs threads did not bind to {cpus}: {masks}")


def qulacs_worker(directory, cpus, warmups, samples, *names):
    import numpy as np
    import qulacs

    root = Path(directory)
    verify_openmp_cores(qulacs, cpus)
    core = getattr(sys.modules.get("qulacs_core"), "__file__", None)
    metadata = dict(version=qulacs.__version__, numpy=np.__version__, cpus=cpus)
    if core is not None:
        metadata["binary_sha256"] = sha256(Path(core))
    (root / "qulacs-meta.tsv").write_text("".join(f"{key}\t{value}\n" for key, value in metadata.items()))
    with (root / "qulacs.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        for name in names:
            lines = (root / f"{name}.tsv").read_text().splitlines()
            n = int(lines[0])
            circuit = qulacs.QuantumCircuit(n)
            for line in lines[1:]:
                gate, q, value = line.split("\t")
                # The fixture uses exp(-iθP/2) and Qulacs uses exp(+iθP/2).
                getattr(circuit, f"add_{gate}_gate")(int(q), int(value) if gate == "CNOT" else -float(value))
            if circuit.get_gate_count() != len(lines) - 1:
                raise RuntimeError(f"unexpected Qulacs gate count for {name}")
            initial = np.fromfile(root / f"input{n}.c128", dtype=np.complex128)
            state = qulacs.QuantumState(n)
            for trial in range(int(warmups) + int(samples)):
                state.load(initial)
                start = time.perf_counter_ns()
                circuit.update_quantum_state(state)
                elapsed = (time.perf_counter_ns() - start) / 1e9
                if trial >= int(warmups):
                    writer.writerow((name, "default", elapsed))
            state.get_vector().tofile(root / f"qulacs-{name}-default.c128")


def read_samples(root, backend, cases, samples, threads):
    rows = {(case, "default"): [] for case in cases}
    allowed_modes = ("default", "reuse") if backend == "moss" and threads > 1 else ("default",)
    with (root / f"{backend}.csv").open() as stream:
        for case, mode, value in csv.reader(stream):
            if case not in cases or mode not in allowed_modes:
                raise RuntimeError(f"unexpected sample from {backend}: {case}/{mode}")
            rows.setdefault((case, mode), []).append(float(value))
    if any(len(values) != samples or any(not 0 < value < float("inf") for value in values)
           for values in rows.values()):
        raise RuntimeError(f"invalid sample count or duration from {backend}")
    return rows


def relative_l2(reference_path, actual_path, n):
    import numpy as np

    dim = 1 << n
    if any(path.stat().st_size != 16 * dim for path in (reference_path, actual_path)):
        raise RuntimeError(f"incorrect state-vector size for {actual_path.name}")
    reference, actual = [np.memmap(path, dtype=np.complex128, mode="r") for path in (reference_path, actual_path)]
    norm_squared = 0.0
    difference_squared = 0.0
    for first in range(0, dim, 1 << 20):
        expected = reference[first:first + (1 << 20)]
        delta = actual[first:first + (1 << 20)] - expected
        norm_squared += squared_norm(expected)
        difference_squared += squared_norm(delta)
    if not abs(norm_squared - 1) < 1e-10:
        raise RuntimeError(f"non-normalized reference state in {reference_path.name}")
    error = float(np.sqrt(difference_squared / norm_squared))
    if not error < 1e-10:
        raise RuntimeError(f"full-state mismatch for {actual_path.name}: relative L2 {error}")
    return error


def measure_round(root, cpus, count, round_number, cases, args, julia_version):
    cpus = ",".join(map(str, cpus[:count]))
    env = os.environ.copy()
    for key in ("QULACS_PARALLEL_NQUBIT_THRESHOLD", "GOMP_CPU_AFFINITY", "OMP_THREAD_LIMIT",
                "OMP_SCHEDULE", "OMP_WAIT_POLICY", "GOMP_SPINCOUNT", "KMP_AFFINITY", "KMP_BLOCKTIME",
                "KMP_LIBRARY"):
        env.pop(key, None)
    env.update(OPENBLAS_NUM_THREADS="1", MKL_NUM_THREADS="1", QULACS_NUM_THREADS=str(count),
               OMP_NUM_THREADS=str(count), OMP_DYNAMIC="FALSE", OMP_PROC_BIND="TRUE",
               OMP_PLACES=",".join(f"{{{cpu}}}" for cpu in cpus.split(",")))
    common = [str(root), cpus, str(args.warmups), str(args.samples), *cases]
    julia_threads = f"{count},0" if julia_version >= (1, 12) else str(count)
    commands = {
        "moss": ["julia", "--startup-file=no", f"--project={args.julia_project.resolve()}",
                 f"--threads={julia_threads}", "--gcthreads=1", str(HERE / "qulacs_cpu_worker.jl"), *common],
        "qulacs": [sys.executable, str(Path(__file__).resolve()), "_qulacs_worker", *common],
    }
    order = ("moss", "qulacs") if round_number % 2 else ("qulacs", "moss")
    print(f"{count} threads, round {round_number}: {' then '.join(order)}", flush=True)
    runtime, measurements = {}, []
    for backend in order:
        subprocess.run(["taskset", "--cpu-list", cpus, *commands[backend]], env=env, check=True)
        runtime[backend] = dict(line.split("\t", 1) for line in (root / f"{backend}-meta.tsv").read_text().splitlines())
        if runtime[backend]["cpus"] != cpus:
            raise RuntimeError(f"unexpected affinity metadata from {backend}")
        if backend == "moss":
            runtime[backend]["source_sha256"] = moss_source_sha256(runtime[backend]["source"])
        for (name, mode), seconds in read_samples(root, backend, cases, args.samples, count).items():
            measurements.append(dict(case=name, backend=backend, mode=mode, seconds=seconds))
    for row in measurements:
        case, backend, mode = row["case"], row["backend"], row["mode"]
        if backend == "moss":
            row["relative_l2_to_qulacs"] = relative_l2(root / f"qulacs-{case}-default.c128",
                                                       root / f"moss-{case}-{mode}.c128", cases[case]["qubits"])
    return dict(threads=count, round=round_number, order=order, runtime=runtime, measurements=measurements)


def summarize(runs):
    groups = {}
    modes_by_threads = {}
    builds = set()
    for run in runs:
        moss, qulacs = (run["runtime"][backend] for backend in ("moss", "qulacs"))
        builds.add((moss["version"], moss["source_sha256"], qulacs["version"], qulacs.get("binary_sha256")))
        threads = run["threads"]
        modes = {(row["case"], row["backend"], row["mode"]) for row in run["measurements"]}
        if modes_by_threads.setdefault(threads, modes) != modes:
            raise RuntimeError(f"available modes changed between rounds at {threads} threads")
        for row in run["measurements"]:
            key = threads, row["case"], row["backend"], row["mode"]
            groups.setdefault(key, []).extend(row["seconds"])
    if len(builds) != 1:
        raise RuntimeError("runtime versions or the benchmarked source changed during the run")
    return [dict(threads=threads, case=case, backend=backend, mode=mode, samples=len(values),
                 median_ms=1000 * statistics.median(values), min_ms=1000 * min(values), max_ms=1000 * max(values))
            for (threads, case, backend, mode), values in sorted(groups.items())]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path, help="new JSON result file")
    parser.add_argument("--julia-project", type=Path, default=HERE, help="project containing MOSSQuantum")
    parser.add_argument("--cases", nargs="+", choices=CASES, default=DEFAULT_CASES)
    parser.add_argument("--cpus", type=lambda text: tuple(map(int, text.split(","))), help="ordered Linux CPU IDs")
    parser.add_argument("--threads", type=int, nargs="+", help="thread counts, default 1 and up to 8")
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--samples", type=int, default=5, help="timed samples per backend, mode and round")
    parser.add_argument("--rounds", type=int, default=2, help="alternate backend order between rounds")
    args = parser.parse_args()
    if min(args.warmups, args.samples, args.rounds) < 1:
        parser.error("warmups, samples and rounds must be positive")
    if len(args.cases) != len(set(args.cases)):
        parser.error("cases must be distinct")
    if args.output.exists() or not args.output.parent.is_dir():
        parser.error("output must be a new file in an existing directory")
    if not (args.julia_project / "Project.toml").is_file():
        parser.error("Julia project must contain Project.toml")
    try:
        topology = physical_cpus()
        cpus, threads = choose_cpus(args.cpus, args.threads, topology)
    except (AttributeError, OSError, ValueError) as error:
        parser.error(str(error))

    version = subprocess.check_output(["julia", "--version"], text=True).split()[-1]
    julia_version = tuple(map(int, version.split(".")[:2]))
    manifest = args.julia_project / "Manifest.toml"
    files = (Path(__file__), HERE / "qulacs_cpu_worker.jl", manifest)
    fingerprints = {path: sha256(path) if path.is_file() else None for path in files}
    runs = []
    with tempfile.TemporaryDirectory(prefix="moss-qulacs-cpu-") as directory:
        root = Path(directory)
        cases = prepare_fixtures(root, args.cases)
        for count in threads:
            for round_number in range(1, args.rounds + 1):
                runs.append(measure_round(root, cpus, count, round_number, cases, args, julia_version))
    summary = summarize(runs)
    if any((sha256(path) if path.is_file() else None) != fingerprint for path, fingerprint in fingerprints.items()):
        raise RuntimeError("the harness or Julia manifest changed during the run")
    report = dict(platform=platform.platform(), julia_project=str(args.julia_project.resolve()),
                  manifest_sha256=fingerprints[manifest],
                  harness_sha256={path.name: fingerprints[path] for path in files[:2]},
                  cpu_topology={cpu: topology[cpu] for cpu in cpus[:max(threads)]},
                  command=[sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]],
                  seed_rule="NumPy default_rng(9142 + qubits), normalized complex128",
                  warmups=args.warmups, samples_per_round=args.samples, cases=cases, runs=runs, summary=summary)
    with args.output.open("x") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    print("threads\tcase\tbackend\tmode\tmedian_ms\tmin_ms\tmax_ms")
    for row in summary:
        print(*(row[key] for key in ("threads", "case", "backend", "mode")),
              *(f"{row[key]:.4f}" for key in ("median_ms", "min_ms", "max_ms")), sep="\t")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "_qulacs_worker":
        qulacs_worker(*sys.argv[2:])
    else:
        main()
