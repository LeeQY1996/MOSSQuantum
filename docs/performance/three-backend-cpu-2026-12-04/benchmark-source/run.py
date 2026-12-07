#!/usr/bin/env python3
"""Reproduce the unfused MOSSQuantum, Qulacs and MindQuantum CPU comparisons."""

import argparse
import csv
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
BENCHMARK = HERE.parents[3] / "benchmark"
sys.dont_write_bytecode = True
sys.path.insert(0, str(BENCHMARK))
import compare_qulacs_cpu as bench

BACKENDS = ("moss", "mindquantum", "qulacs")
QULACS_WORKER = BENCHMARK / "compare_qulacs_cpu.py"
MOSS_WORKER = BENCHMARK / "qulacs_cpu_worker.jl"
MQ_WORKER = HERE / "mq_worker.py"


def moss_worker(root, supplement):
    source = MOSS_WORKER.read_text()
    if source.count('modes = ("default", "reuse")') != 1:
        raise RuntimeError("the shared MOSS worker changed its mode selection")
    if supplement:
        # The 25-qubit run checked the prepared team without extra full-circuit passes.
        start = source.index('    modes = ("default",)')
        end = source.index("    for trial", start)
        source = source[:start] + """    modes = Threads.nthreads() == 1 ? ("default",) : ("reuse",)
    if Threads.nthreads() > 1
        @assert n >= 17 && length(circuit) >= 16
        @assert all(MOSSQuantum._cpu_gate_job_supported, circuit)
        @assert MOSSQuantum._default_cpu_gate_dispatch(state)
        jobs = MOSSQuantum._prepare_cpu_gate_jobs(circuit, data)
        @assert maximum(job.partitions for job in jobs) == Threads.nthreads()
    end

""" + source[end:]
    else:
        source = source.replace('modes = ("default", "reuse")', 'modes = ("reuse",)')
    worker = root / "moss-worker.jl"
    worker.write_text(source)
    return worker


def samples_from(path, cases, samples, mode_by_case):
    times = {case: [] for case in cases}
    with path.open(newline="") as stream:
        for case, mode, elapsed in csv.reader(stream):
            if case not in cases or mode != mode_by_case[case]:
                raise RuntimeError(f"unexpected sample in {path.name}: {case}/{mode}")
            times[case].append(float(elapsed))
    if any(len(values) != samples or any(not 0 < value < float("inf") for value in values)
           for values in times.values()):
        raise RuntimeError(f"invalid sample duration or count in {path.name}")
    return times


def run_round(root, args, cases, cores, threads, round_number, julia_version, worker):
    cpus = ",".join(map(str, cores))
    env = os.environ.copy()
    for key in ("QULACS_PARALLEL_NQUBIT_THRESHOLD", "GOMP_CPU_AFFINITY", "OMP_THREAD_LIMIT",
                "OMP_SCHEDULE", "OMP_WAIT_POLICY", "GOMP_SPINCOUNT", "KMP_AFFINITY",
                "KMP_BLOCKTIME", "KMP_LIBRARY"):
        env.pop(key, None)
    env.update(OPENBLAS_NUM_THREADS="1", MKL_NUM_THREADS="1", NUMEXPR_NUM_THREADS="1",
               BLIS_NUM_THREADS="1", OMP_NUM_THREADS=str(threads), QULACS_NUM_THREADS=str(threads),
               OMP_DYNAMIC="FALSE", OMP_PROC_BIND="TRUE", CUDA_VISIBLE_DEVICES="",
               OMP_PLACES=",".join(f"{{{cpu}}}" for cpu in cores),
               MPLCONFIGDIR=str(root / "mplconfig"), PYTHONDONTWRITEBYTECODE="1")
    inputs = [str(root), cpus, str(args.warmups), str(args.samples), *cases]
    julia_threads = f"{threads},0" if julia_version >= (1, 12) else str(threads)
    commands = {
        "moss": [args.julia, "--startup-file=no", f"--project={args.julia_project}",
                 f"--threads={julia_threads}", "--gcthreads=1", str(worker), *inputs],
        "qulacs": [args.qulacs_python, str(QULACS_WORKER), "_qulacs_worker", *inputs],
        "mindquantum": [args.mindquantum_python, str(MQ_WORKER), *inputs],
    }
    backends = BACKENDS[::-1] if args.supplement and threads > 1 else BACKENDS
    offset = (round_number - 1) % len(backends)
    order = backends[offset:] + backends[:offset]
    runtime, measurements = {}, []
    for backend in order:
        print(f"{threads} threads, round {round_number}, {backend}", flush=True)
        subprocess.run(["taskset", "--cpu-list", cpus, *commands[backend]], env=env, check=True)
        if backend == "mindquantum":
            meta = json.loads((root / "mindquantum-meta.json").read_text())
        else:
            meta = dict(line.split("\t", 1) for line in
                        (root / f"{backend}-meta.tsv").read_text().splitlines())
        if meta["cpus"] != cpus:
            raise RuntimeError(f"{backend} reported unexpected CPU affinity")
        if backend == "moss":
            if int(meta["threads"]) != threads or meta["blas_threads"] != "1":
                raise RuntimeError("MOSSQuantum reported unexpected thread counts")
            meta["source_sha256"] = bench.moss_source_sha256(meta["source"])
        runtime[backend] = meta
        modes = {case: "reuse" if backend == "moss" and threads > 1 and
                 details["qubits"] >= 17 and details["gates"] >= 16 else "default"
                 for case, details in cases.items()}
        for case, seconds in samples_from(root / f"{backend}.csv", cases, args.samples, modes).items():
            measurements.append(dict(case=case, backend=backend, mode=modes[case], seconds=seconds))
    for row in measurements:
        case, backend, mode = (row[key] for key in ("case", "backend", "mode"))
        if backend != "qulacs":
            row["relative_l2_to_qulacs"] = bench.relative_l2(
                root / f"qulacs-{case}-default.c128", root / f"{backend}-{case}-{mode}.c128",
                cases[case]["qubits"])
    return dict(threads=threads, round=round_number, cpus=cpus, order=order,
                runtime=runtime, measurements=measurements)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new JSON result file")
    parser.add_argument("--qulacs-python", default=sys.executable)
    parser.add_argument("--mindquantum-python", required=True)
    parser.add_argument("--julia", default="julia")
    parser.add_argument("--julia-project", type=Path, default=BENCHMARK)
    parser.add_argument("--cpus", type=lambda text: tuple(map(int, text.split(","))))
    parser.add_argument("--threads", type=int, nargs="+")
    parser.add_argument("--cases", nargs="+", choices=bench.CASES, default=bench.DEFAULT_CASES)
    parser.add_argument("--warmups", type=int)
    parser.add_argument("--samples", type=int)
    parser.add_argument("--rounds", type=int)
    args = parser.parse_args()
    args.supplement = tuple(args.cases) == ("qcbm25-prefix",)
    for name, main_default, supplement_default in (("warmups", 2, 1), ("samples", 5, 3), ("rounds", 3, 1)):
        if getattr(args, name) is None:
            setattr(args, name, supplement_default if args.supplement else main_default)
    if min(args.warmups, args.samples, args.rounds) < 1 or len(set(args.cases)) != len(args.cases):
        parser.error("counts must be positive and cases must be distinct")
    if args.output.exists() or not args.output.parent.is_dir():
        parser.error("output must be a new file in an existing directory")
    args.julia_project = args.julia_project.resolve()
    if not (args.julia_project / "Project.toml").is_file():
        parser.error("Julia project must contain Project.toml")
    try:
        topology = bench.physical_cpus()
        cpus, threads = bench.choose_cpus(args.cpus, args.threads, topology)
    except (AttributeError, OSError, ValueError) as error:
        parser.error(str(error))
    version = subprocess.check_output([args.julia, "--version"], text=True).split()[-1]
    julia_version = tuple(map(int, version.split(".")[:2]))
    manifest = args.julia_project / "Manifest.toml"
    inputs = (Path(__file__).resolve(), MQ_WORKER, QULACS_WORKER, MOSS_WORKER, manifest)
    fingerprints = {path: bench.sha256(path) if path.is_file() else None for path in inputs}
    with tempfile.TemporaryDirectory(prefix="moss-three-cpu-") as directory:
        root = Path(directory)
        (root / "mplconfig").mkdir()
        worker = moss_worker(root, args.supplement)
        worker_hash = bench.sha256(worker)
        cases = bench.prepare_fixtures(root, args.cases)
        runs = [run_round(root, args, cases, cpus[:count], count, number, julia_version, worker)
                for count in threads for number in range(1, args.rounds + 1)]
    if any((bench.sha256(path) if path.is_file() else None) != digest for path, digest in fingerprints.items()):
        raise RuntimeError("a benchmark source file or the manifest changed during the run")
    builds = {(run["runtime"]["moss"]["source_sha256"], run["runtime"]["qulacs"].get("binary_sha256"),
               run["runtime"]["mindquantum"]["binary_sha256"]) for run in runs}
    if len(builds) != 1:
        raise RuntimeError("a benchmark backend changed during the run")
    summary = bench.summarize(runs)
    for row in summary:
        row["gates"] = cases[row["case"]]["gates"]
        row["round_medians_ms"] = [1000 * statistics.median(measurement["seconds"])
                                   for run in runs if run["threads"] == row["threads"]
                                   for measurement in run["measurements"]
                                   if all(measurement[key] == row[key] for key in ("case", "backend", "mode"))]
    report = dict(cases=cases, warmups=args.warmups, samples_per_round=args.samples,
                  cpu_topology={cpu: topology[cpu] for cpu in cpus[:max(threads)]},
                  julia_project=str(args.julia_project), manifest_sha256=fingerprints[manifest],
                  command=[sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]],
                  bench_source_sha256={**{path.name: fingerprints[path] for path in inputs[:-1]},
                                       "moss-worker-generated.jl": worker_hash}, runs=runs, summary=summary)
    with args.output.open("x") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
        stream.write("\n")
    writer = csv.DictWriter(sys.stdout, fieldnames=summary[0])
    writer.writeheader()
    writer.writerows(summary)


if __name__ == "__main__":
    main()
