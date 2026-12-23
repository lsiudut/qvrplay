"""Write licenses for the crates that Cargo resolved for this Linux build."""
import json
from pathlib import Path
import subprocess
import sys

metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--locked", "--offline", "--format-version=1",
    "--filter-platform", "x86_64-unknown-linux-gnu",
]))
with Path(sys.argv[1]).open("wb") as out:
    for crate in metadata["packages"]:
        if not crate["source"]:
            continue
        label = f"{crate['name']} {crate['version']} ({crate['license']})"
        out.write(f"\n==== {label} ====\n".encode())
        for file in sorted(Path(crate["manifest_path"]).parent.iterdir()):
            if file.is_file() and file.name.upper().startswith(("LICENSE", "COPYING", "NOTICE")):
                out.write(file.read_bytes() + b"\n")
