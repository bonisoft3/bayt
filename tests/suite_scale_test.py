"""Measure generation and warm Taskfile dispatch for independent test targets."""

import json
import os
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

root = Path(__file__).resolve().parents[1]


def measure(directory, count):
    os.environ["BAYT_CACHE_DIR"] = str(directory.parent / f"cache-{count}")
    target = """"test-%d": bayt.cache.test & {
        taskfile: {}
        deps: []
        srcs: globs: ["input"]
        cmd: builtin: do: "echo ran >> runs"
    }"""
    (directory / "bayt.cue").write_text(
        """package bench
import bayt "github.com/bonisoft3/bayt/core:bayt"
project: bayt.#project & {
    name: "bench"
    dir: "bench"
    activate: ""
    targets: {
"""
        + "\n".join(target % i for i in range(count))
        + "\n}\n}\n"
    )
    (directory / "input").write_text("input")

    def timed(*cmd):
        start = time.monotonic()
        subprocess.run(cmd, cwd=directory, stdout=subprocess.DEVNULL, check=True)
        return time.monotonic() - start

    generation = timed(root / "bayt", "generate", "--runtime", "runtime-tool")
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    files = list((directory / ".bayt").glob("*"))
    assert len(list((directory / ".bayt").glob("bayt.test-*.json"))) == count
    assert not list((directory / ".bayt").glob("Dockerfile.test-*"))
    assert not any(
        "service:" in f.read_text() for f in files if f.name.startswith("compose.")
    )
    task = ["task", "-s", "-t", ".bayt/Taskfile.yml", "bayt:test-0"]
    runs = directory / "runs"
    timed(*task)
    warm = statistics.median(timed(*task) for _ in range(3))
    assert runs.read_text().splitlines() == ["ran"]
    (directory / "input").write_text("changed")
    timed(*task)
    assert runs.read_text().splitlines() == ["ran", "ran"]
    print(
        json.dumps(
            {
                "targets": count,
                "generation": round(generation, 3),
                "peak_mib": round(
                    peak / (1048576 if sys.platform == "darwin" else 1024)
                ),
                "bytes": sum(f.stat().st_size for f in files),
                "warm": round(warm, 3),
            }
        ),
        flush=True,
    )


if __name__ == "__main__":
    if sys.argv[1:2] == ["--child"]:
        measure(Path(sys.argv[2]), int(sys.argv[3]))
        sys.exit()

    with tempfile.TemporaryDirectory() as tmp:
        workspace = Path(tmp)
        shutil.copytree(root / "cue.mod", workspace / "cue.mod")
        shutil.copytree(root / "core", workspace / "core")
        shutil.copytree(root / "distros", workspace / "distros")
        (workspace / "runtime-tool").symlink_to(root, target_is_directory=True)
        for count in map(int, sys.argv[1:] or [10, 50, 100, 500]):
            directory = workspace / "bench"
            if directory.exists():
                shutil.rmtree(directory)
            directory.mkdir()
            subprocess.run(
                [sys.executable, __file__, "--child", str(directory), str(count)],
                check=True,
            )
