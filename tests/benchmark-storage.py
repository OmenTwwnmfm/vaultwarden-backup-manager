#!/usr/bin/env python3
import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]


def git(directory, *arguments):
    return subprocess.check_output(["git", "-C", str(directory), *arguments], stderr=subprocess.PIPE)


def snapshot_source(destination, revision):
    directory = destination / "scripts"
    directory.mkdir(parents=True)
    paths = git(ROOT, "ls-tree", "--name-only", revision, "scripts/").decode().splitlines()
    for name in paths:
        if name.startswith("scripts/vw") and name.endswith(".py") and len(Path(name).parts) == 2:
            (directory / Path(name).name).write_bytes(git(ROOT, "show", revision + ":" + name))
    return directory / "vw-storage.py"


def make_fixture(directory, groups, payload_bytes):
    directory.mkdir()
    start = datetime(2020, 1, 1, tzinfo=timezone.utc)
    for index in range(groups):
        stem = "vw-" + (start + timedelta(seconds=index)).strftime("%Y%m%d-%H%M%S")
        parent = directory / stem if index % 2 else directory
        parent.mkdir(exist_ok=True)
        for suffix in (".tar.gz.age", ".manifest.json.age"):
            name = stem + suffix
            payload = b"age-encryption.org/v1\n" + index.to_bytes(8, "big") + b"x" * payload_bytes
            path = parent / name
            path.write_bytes(payload)
            os.utime(path, (1, 1))
            checksum = hashlib.sha256(payload).hexdigest() + "  " + name + "\n"
            (parent / (name + ".sha256")).write_bytes(checksum.encode("ascii"))
            (parent / (name + ".sha256.sig")).write_bytes(b"identical replica sidecar\n")


def measure(tool, fixture, repo, commit, destination):
    shutil.copytree(fixture, destination)
    started = time.perf_counter()
    result = subprocess.run(
        [sys.executable, "-B", str(tool), "prune-local", str(destination), "30",
         "--replica-git", str(repo), commit], capture_output=True, check=True,
    )
    elapsed = time.perf_counter() - started
    remaining = sorted(str(path.relative_to(destination)) for path in destination.rglob("*") if path.is_file())
    return elapsed, result.stdout, result.stderr, remaining


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline-ref", default="HEAD")
    parser.add_argument("--groups", type=int, default=20)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--payload-bytes", type=int, default=4096)
    arguments = parser.parse_args()
    if arguments.groups < 1 or arguments.repeats < 1 or arguments.payload_bytes < 0:
        parser.error("groups and repeats must be positive, payload bytes must be nonnegative")
    baseline_commit = git(ROOT, "rev-parse", "--verify", arguments.baseline_ref + "^{commit}").decode().strip()
    with tempfile.TemporaryDirectory(prefix="vbm-benchmark-") as temporary:
        directory = Path(temporary)
        baseline = snapshot_source(directory / "baseline", baseline_commit)
        fixture = directory / "fixture"
        make_fixture(fixture, arguments.groups, arguments.payload_bytes)
        repo = directory / "replica"
        shutil.copytree(fixture, repo)
        git(repo, "init", "-q")
        git(repo, "config", "core.autocrlf", "false")
        git(repo, "add", ".")
        git(repo, "-c", "user.name=Benchmark", "-c", "user.email=benchmark@example.invalid",
            "-c", "commit.gpgsign=false", "commit", "-qm", "isolated benchmark fixture")
        commit = git(repo, "rev-parse", "HEAD").decode().strip()
        timings = {"baseline": [], "working_tree": []}
        expected = None
        for trial in range(arguments.repeats):
            for label, tool in (("baseline", baseline), ("working_tree", ROOT / "scripts/vw-storage.py")):
                elapsed, stdout, stderr, remaining = measure(tool, fixture, repo, commit, directory / f"{label}-{trial}")
                outcome = (stdout, stderr, remaining)
                if expected is None:
                    expected = outcome
                if outcome != expected or remaining:
                    raise RuntimeError("baseline and working tree must delete identical eligible groups and produce identical output")
                timings[label].append(elapsed)
                print(f"{label} trial {trial + 1}: {elapsed:.6f}s", flush=True)
        before = statistics.median(timings["baseline"])
        after = statistics.median(timings["working_tree"])
        print(json.dumps({
            "baseline_commit": baseline_commit, "groups": arguments.groups,
            "layout": "alternating flat and grouped", "members_per_group": 6,
            "payload_bytes_per_encrypted_member": arguments.payload_bytes + len(b"age-encryption.org/v1\n") + 8,
            "repeats": arguments.repeats, "python": sys.version.split()[0], "platform": sys.platform,
            "seconds": timings, "median_before_seconds": before, "median_after_seconds": after,
            "speedup": before / after, "identical_output_and_deletions": True,
        }, indent=2))


if __name__ == "__main__":
    main()
