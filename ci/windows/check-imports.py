"""Check named imports against the DLLs staged for the portable Windows ZIP."""
from pathlib import Path
import sys

import pefile


def check(directory):
    libraries = {p.name.lower(): p for p in directory.glob("*.dll")}
    exports = {}
    missing = []
    for path in [directory / "qvrplay.exe", *directory.rglob("*.dll")]:
        with pefile.PE(str(path), fast_load=True) as image:
            image.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_IMPORT"]])
            for entry in getattr(image, "DIRECTORY_ENTRY_IMPORT", []):
                library = libraries.get(entry.dll.decode("ascii").lower())
                if library is None:  # System DLLs are checked on the Windows runner.
                    continue
                if library not in exports:
                    # Qt6Gui and Qt6Quick exceed pefile's default 8192 exports.
                    with pefile.PE(str(library), fast_load=True, max_symbol_exports=100000) as dll:
                        dll.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_EXPORT"]])
                        exports[library] = {s.name for s in dll.DIRECTORY_ENTRY_EXPORT.symbols}
                for symbol in entry.imports:
                    if symbol.name and symbol.name not in exports[library]:
                        missing.append(f"{path.name} requires {symbol.name.decode()} from {library.name}")
    if missing:
        sys.exit("Missing Windows DLL exports\n" + "\n".join(missing))


if __name__ == "__main__":
    check(Path(sys.argv[1]))
