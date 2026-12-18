#!/usr/bin/env python3
"""Collect the license files from Cargo's locked macOS dependency graph."""
import json
from pathlib import Path
import subprocess
import sys

host = next(line.split()[1] for line in subprocess.check_output(
    ["rustc", "-vV"], text=True).splitlines() if line.startswith("host:"))
graph = json.loads(subprocess.check_output([
    "cargo", "metadata", "--offline", "--locked", "--format-version=1",
    "--manifest-path", "TerminalHelpers/Cargo.toml", "--filter-platform", host,
]))
with Path(sys.argv[1]).open("w", encoding="utf-8") as out:
    for package in sorted(graph["packages"], key=lambda p: p["name"]):
        if package["id"] == graph["resolve"]["root"]:
            continue
        directory = Path(package["manifest_path"]).parent
        files = sorted(directory.glob("LICENSE*")) + sorted(directory.glob("NOTICE*"))
        if not files:
            raise SystemExit(f"Missing license for {package['name']}")
        print(package["name"], package["version"], package["license"], file=out)
        for path in files:
            print(path.name, path.read_text(encoding="utf-8"), sep="\n", file=out)
        print(file=out)
