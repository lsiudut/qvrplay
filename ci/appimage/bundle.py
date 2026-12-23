"""Resolve dependencies of the executable and all dynamically loaded Qt modules."""
from pathlib import Path
import re
import shutil
import subprocess
import sys

usr = Path(sys.argv[1])
files = [usr / "bin/qvrplay", *sorted(usr.rglob("*.so"))]
linked = subprocess.check_output(["ldd", *files], text=True)
missing = {line.strip() for line in linked.splitlines() if "not found" in line}
if missing:
    sys.exit("\n".join(sorted(missing)))

# Leave the graphics driver stack, glibc and desktop session libraries to the host.
helpers = ("libxcb-", "libxkbcommon", "libva", "libvdpau", "libX11-xcb")
for name, path in sorted(set(re.findall(r"^\s*(\S+) => (/\S+)", linked, re.M))):
    source = Path(path).resolve()
    if source.is_relative_to("/work"):
        shutil.copy2(source, usr / "lib" / name)
    elif name.startswith(helpers):
        shutil.copy2(source, usr / "lib" / name)
        pkg = subprocess.check_output(["dpkg-query", "-S", source], text=True).split(":")[0]
        shutil.copyfile(Path("/usr/share/doc") / pkg / "copyright",
                        usr / "share/doc/qvrplay" / (pkg + ".txt"))
