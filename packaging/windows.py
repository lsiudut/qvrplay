"""Stage a portable Windows x64 build on Linux, using only target libraries."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import zipfile


def crate_notices(root, dest):
    metadata = subprocess.check_output([
        "cargo", "metadata", "--locked", "--format-version", "1",
        "--filter-platform", "x86_64-pc-windows-gnu",
    ], cwd=root)
    with dest.open("wb") as stream:
        for crate in json.loads(metadata)["packages"]:
            if not crate["source"]:
                continue
            directory = Path(crate["manifest_path"]).parent
            label = f"{crate['name']} {crate['version']} ({crate['license']})"
            stream.write(f"\n\n==== {label} ====\n".encode())
            for path in sorted(directory.iterdir()):
                if path.is_file() and path.name.upper().startswith(("LICENSE", "COPYING", "NOTICE")):
                    stream.write(path.read_bytes() + b"\n")


def bundle_onnx(out, archive):
    notices = out / "licenses" / "onnxruntime"
    notices.mkdir()
    with zipfile.ZipFile(archive) as source:
        for name in ("onnxruntime.dll", "onnxruntime_providers_shared.dll"):
            (out / name).write_bytes(source.read(f"{archive.stem}/lib/{name}"))
        for name in ("LICENSE", "ThirdPartyNotices.txt", "VERSION_NUMBER"):
            (notices / name).write_bytes(source.read(f"{archive.stem}/{name}"))


def imports(binary):
    dump = subprocess.check_output(["x86_64-w64-mingw32-objdump", "-p", binary])
    return re.findall(r"DLL Name: (\S+)", dump.decode(errors="replace"))


def deploy(exe, out, qt, ffmpeg, runtime, smoke):
    out.mkdir(parents=True)
    shutil.copyfile(exe, out / "qvrplay.exe")
    subprocess.run(["x86_64-w64-mingw32-strip", out / "qvrplay.exe"], check=True)
    (out / "qt.conf").write_text("[Paths]\nPrefix=.\nPlugins=plugins\nQmlImports=qml\n")

    plugins = ["platforms/qwindows", "imageformats/qjpeg", "multimedia/ffmpegmediaplugin"]
    if smoke:
        plugins.append("platforms/qoffscreen")
    for plugin in plugins:
        rel = Path("plugins") / (plugin + ".dll")
        (out / rel.parent).mkdir(parents=True, exist_ok=True)
        shutil.copyfile(qt / rel, out / rel)

    modules = [
        "QML", "QtQml", "QtQml/Models", "QtQml/WorkerScript", "QtCore",
        "QtMultimedia", "QtQuick", "QtQuick/Window", "QtQuick/Layouts",
        "QtQuick/Templates", "QtQuick/Controls", "QtQuick/Controls/impl",
        "QtQuick/Controls/Basic", "QtQuick/Controls/Basic/impl",
    ]
    if smoke:
        modules.append("QtTest")
    for module in modules:
        directory = Path("qml") / module
        (out / directory).mkdir(parents=True, exist_ok=True)
        for file in (qt / directory).iterdir():
            if file.is_file() and (file.name == "qmldir" or file.suffix == ".dll"):
                shutil.copyfile(file, out / directory / file.name)

    # Qt ships another FFmpeg build. Use only the DLLs matching our import libraries.
    libraries = {p.name.lower(): p for p in (qt / "bin").glob("Qt6*.dll")}
    libraries.update({p.name.lower(): p for p in (ffmpeg / "bin").glob("*.dll")})
    # Use Qt's matching GCC/C++ runtime. The newer MinGW pthreads runtime
    # supplies clock_gettime64 for our FFmpeg build as well as Qt's imports.
    for lib in ["libstdc++-6.dll", "libgcc_s_seh-1.dll"]:
        libraries[lib] = qt / "bin" / lib
    libraries["libwinpthread-1.dll"] = runtime / "libwinpthread-1.dll"
    pending = list(out.rglob("*.dll")) + list(out.glob("*.exe"))
    while pending:
        for name in imports(pending.pop()):
            source = libraries.get(name.lower())
            if source and not (out / source.name).exists():
                pending.append(Path(shutil.copyfile(source, out / source.name)))
            elif not source and name.lower().startswith(("qt6", "lib", "avcodec", "avformat",
                                                         "avutil", "swscale", "swresample",
                                                         "avfilter", "avdevice")):
                raise RuntimeError(f"Missing dependency {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("directory", type=Path, help="New staging directory")
    parser.add_argument("--smoke", action="store_true", help="Include QtTest and offscreen plugin")
    args = parser.parse_args()
    out = args.directory
    compiler = Path(shutil.which("x86_64-w64-mingw32-g++")).resolve()
    runtime = compiler.parents[1] / "x86_64-w64-mingw32/bin"
    deploy(args.exe, out, Path(os.environ["QVRPLAY_QT_DIR"]), Path(os.environ["QVRPLAY_FFMPEG_DIR"]),
           Path(os.getenv("QVRPLAY_MINGW_BIN", runtime)), args.smoke)
    root = Path(__file__).resolve().parents[1]
    shutil.copyfile(root / "LICENSE", out / "LICENSE.txt")
    if args.smoke:
        shutil.copyfile(root / "tests/screen.json", out / "screen.json")
        return
    for name, options in [
        ("Demo", ["qvrplay.exe --demo"]),
        ("Debug", ["qvrplay.exe --debug"]),
        ("OpenGL", ["set QVRPLAY_SOFTWARE=1", "set QSG_RHI_BACKEND=opengl",
                    "qvrplay.exe --debug %*"]),
        ("Software", ["set QVRPLAY_SOFTWARE=1", "set QT_QUICK_BACKEND=software",
                      "qvrplay.exe --debug"]),
    ]:
        lines = ["@echo off", "setlocal", 'cd /d "%~dp0"', *options]
        (out / (name + ".cmd")).write_text("\n".join(lines) + "\n", newline="\r\n")
    shutil.copyfile(root / "docs/windows.md", out / "README.md")
    shutil.copyfile(root / "packaging/windows-ffmpeg.sh", out / "windows-ffmpeg.sh")
    shutil.copytree(os.environ["QVRPLAY_NOTICES"], out / "licenses")
    bundle_onnx(out, Path(os.environ["QVRPLAY_ORT_ZIP"]))
    crate_notices(root, out / "licenses" / "Rust-dependencies.txt")
    with zipfile.ZipFile(out.with_name(out.name + ".zip"), "x", zipfile.ZIP_DEFLATED) as archive:
        for file in sorted(out.rglob("*")):
            if file.is_file():
                archive.write(file, file.relative_to(out.parent))


if __name__ == "__main__":
    main()
