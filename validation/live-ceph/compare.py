"""Check returned IOR statistics and the independently downloaded RADOS objects."""
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


PROBE, IOR, CONFIG, ROOT = (Path(a).resolve() for a in sys.argv[1:])
RADOS = ["/usr/bin/rados", "--id", "iorprobe", "--conf", str(CONFIG), "-p", "ior-pr562-live"]
PER_RANK = 2 * 16 * 1024
TRAILER = bytes(range(256)) * 16


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def run(args, log, cwd=None, extra_env=None):
    args = [str(a) for a in args]
    with (log.parent / "commands.jsonl").open("a", encoding="utf-8") as f:
        f.write(json.dumps({"args": args, "output": log.name, "cwd": str(cwd or Path.cwd())}) + "\n")
    with log.open("xb") as f:
        result = subprocess.run(args, cwd=cwd, env={**os.environ, **(extra_env or {})},
                                stdout=f, stderr=subprocess.STDOUT, timeout=90)
    require(result.returncode == 0, f"{log}: exit {result.returncode}")
    return log.read_text(encoding="utf-8", errors="replace")


def test_case(ranks, per_process):
    name = f"n{ranks}-{'fpp' if per_process else 'shared'}"
    directory = ROOT / name
    posix = directory / "posix"
    posix.mkdir(parents=True)
    common = ["-r", "-R", "-g", "-k", "-G", "1457", "-l", "t", "-s", "2",
              "-b", "16k", "-t", "4k", "-o", name]
    if per_process:
        common.append("-F")
    mpi = ["mpirun", "--oversubscribe", "--bind-to", "none", "-n", str(ranks)]
    run([*mpi, IOR, "-a", "POSIX", "-w", "-W", *common], posix / "ior.log", cwd=posix)
    target = [*mpi, PROBE, "-a", "RADOS", "--rados.user=iorprobe", f"--rados.conf={CONFIG}",
              "--rados.pool=ior-pr562-live", *common]
    names = [f"{name}.{i:08d}" for i in range(ranks)] if per_process else [name]
    require(all((posix / oid).is_file() for oid in names), f"{name}: POSIX reference files missing")
    aggregate = ranks * PER_RANK
    observations = {}
    for phase in ("write-read", "extended-read"):
        stage = directory / phase
        stage.mkdir()
        extended = phase == "extended-read"
        if extended:
            (stage / "trailer.bin").write_bytes(TRAILER)
            run([*RADOS, "append", names[-1], stage / "trailer.bin"], stage / "append.log")
        args = target if extended else [*target, "-w", "-W"]
        run(args, stage / "ior.log", cwd=stage, extra_env={"IOR_OBSERVATIONS": str(stage)})
        actual_names = run([*RADOS, "ls"], stage / "objects.txt").splitlines()
        require(sorted(n for n in actual_names if n == name or n.startswith(name + ".")) == sorted(names),
                f"{stage}: unexpected object set {actual_names}")
        expected_stat = aggregate + (len(TRAILER) if extended else 0)
        snapshots = {}
        for oid in names:
            output = run([*RADOS, "stat", oid], stage / f"{oid}.stat")
            match = re.search(r"\bsize\s+(\d+)\b", output)
            if match is None:
                raise RuntimeError(f"unrecognized rados stat for {oid}: {output}")
            outfile = stage / f"{oid}.bin"
            run([*RADOS, "get", oid, outfile], stage / f"{oid}.get.log")
            actual = outfile.read_bytes()
            expected = (posix / oid).read_bytes()
            require(len(expected) == (PER_RANK if per_process else aggregate), f"{oid}: POSIX size")
            if extended and oid == names[-1]:
                expected += TRAILER
            require(int(match.group(1)) == len(actual) and actual == expected, f"{stage}: {oid} data mismatch")
            snapshots[oid] = {"bytes": len(actual), "sha256": hashlib.sha256(actual).hexdigest()}
        require(sum(o['bytes'] for o in snapshots.values()) == expected_stat, f"{stage}: object size sum")
        files = list(stage.glob("rank-*.tsv"))
        require(len(files) == ranks, f"{stage}: missing rank files")
        hostnames = set()
        for rank in range(ranks):
            with (stage / f"rank-{rank}.tsv").open() as f:
                rows = list(csv.DictReader(f, delimiter="\t"))
            require(len(rows) == 1 and rows[0]['api'] == 'RADOS', f"{stage}: rank {rank} backend")
            row = rows[0]
            hostnames.add(row['host'])
            expected = dict(rank=rank, tasks=ranks, size=ranks, fpp=int(per_process), errors=0,
                            write=int(not extended), check_write=int(not extended), check_read=1,
                            expected=aggregate, write_stat=-1 if extended else aggregate,
                            write_xfer=-1 if extended else aggregate, read_stat=expected_stat, read_xfer=aggregate)
            for field, value in expected.items():
                require(int(row[field]) == value, f"{stage}: rank {rank}, {field}: {row[field]} != {value}")
        observations[phase] = {"objects": snapshots, "rank_rows": len(files), "hosts": sorted(hostnames),
                               "read_stat": expected_stat, "read_xfer": aggregate}
    return observations


cases = {}
failures = {}
for count in (1, 4):
    for layout in (False, True):
        label = f"{count}-{'fpp' if layout else 'shared'}"
        try:
            cases[label] = test_case(count, layout)
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
            failures[label] = str(exc)
        (ROOT / "matrix.json").write_text(json.dumps({"passed": cases, "failed": failures}, indent=2) + "\n")
if failures:
    sys.exit(json.dumps(failures, indent=2))
print("Verified shared and file-per-process objects, ordinary and extended reads, on every MPI rank.")
