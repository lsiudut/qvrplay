"""Measure the viewer process (one logical CPU = 100%) over a steady 8s."""
import os
import pathlib
import subprocess
import sys
import time

def sample(pid):
    fields = pathlib.Path(f"/proc/{pid}/stat").read_text().split()
    return time.monotonic(), (int(fields[13])+int(fields[14])) / os.sysconf("SC_CLK_TCK")

for binary in sys.argv[1:] or ["target/release/qvrplay"]:
    env = dict(os.environ, QVRPLAY_BENCH="1", QT_FORCE_STDERR_LOGGING="1")
    env.pop("QVRPLAY_SMOKE_DIR", None)
    print(binary, flush=True)
    proc = subprocess.Popen([binary, "--demo"], env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    result = None
    try:
        for line in proc.stdout:
            print(line.rstrip(), flush=True)
            if "BENCH START" in line:
                t0, c0 = sample(proc.pid)
            if "BENCH END" in line:
                t1, c1 = sample(proc.pid)
                result = f"CPU {(c1-c0)*100/(t1-t0):.1f}% | {int(line.split()[-1])/(t1-t0):.1f} frames/s total"
        if proc.wait() or not result:
            raise RuntimeError("benchmark incomplete")
        print(result, flush=True)
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait()
