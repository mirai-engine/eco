"""Pack the Windows build products into the release ZIP, where Eco.exe is the only program in sight.

    python3 src/windows_app.py PRODUCTS VERSION [OUTPUT_DIRECTORY]

PRODUCTS is the windows-amd64 artifact of native.yml, as a ZIP or extracted, or bin of a Windows build.
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

SRC = Path(__file__).resolve().parent
FFMPEG = ("avcodec-62.dll", "avutil-60.dll", "swresample-6.dll", "swscale-9.dll")
PRODUCTS = ("eco.exe", "eco-tray.exe", "eco-desktop.exe", "eco-viewer.dll", "SDL3.dll", "SDL3_ttf.dll",
            *FFMPEG, "FFmpeg-LICENSE.txt", "eco-agents/__main__.py")
START = """Eco v{version} · {commit}
Windows x64

Open Eco.exe. Keep the app folder next to it.

- To give a friend access: Devices > Invite friend. On the other computer: Devices > Pair computer >
  Enter code > Paste. Without a coordinator (app\\docs\\relay.md) an invite works on the same network only.
- Scripts need Git for Windows. Remote agents need Python 3.9+ (app\\docs\\agents.md, or agentes.md in Spanish).
- The command line is app\\eco.exe.

Upgrading: quit the old Eco, extract this ZIP into a new folder and turn Start on login on again. Programs
that call eco.exe need its new path. Update both computers. Your keys and devices are kept; coming from 0.13
or older, Eco asks to start the permissions over, so choose again what each device may do.
"""


def contents(products, version, commit):
    """Path in the ZIP, below its folder, to bytes."""
    missing = [name for name in (*PRODUCTS, "eco-launcher.exe") if not (products / name).is_file()]
    if missing:
        raise SystemExit(f"{products} lacks {', '.join(missing)}")
    files = {"Eco.exe": (products / "eco-launcher.exe").read_bytes(),
             "Start.txt": START.format(version=version, commit=commit).replace("\n", "\r\n").encode("utf-8-sig")}
    for name in PRODUCTS[:-2]:
        files["app/" + name] = (products / name).read_bytes()
    for file in sorted((products / "eco-agents").glob("*.py")):
        files["app/eco-agents/" + file.name] = file.read_bytes()
    for name in ("README.md", "agents.md", "agentes.md", "relay.md", "tools.md"):
        files["app/docs/" + name] = (SRC / name).read_bytes()
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        files["app/licenses/" + name] = (SRC.parent / name).read_bytes()
    for file in (*sorted((SRC / "licenses").glob("*.txt")), *sorted(products.glob("*-LICENSE.txt"))):
        files["app/licenses/" + file.name] = file.read_bytes()
    return files


def pack(products, version, output):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise SystemExit("VERSION is x.y.z")
    commit = subprocess.check_output(["git", "-C", SRC, "rev-parse", "HEAD"], text=True).strip()
    with tempfile.TemporaryDirectory() as work:
        if products.is_file():
            with zipfile.ZipFile(products) as archive:
                archive.extractall(work)
            products = Path(work)
        files = contents(products, version, commit)
    folder = f"eco-v{version}-windows-amd64"
    target = output / (folder + ".zip")
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, data in files.items():
            archive.writestr(f"{folder}/{name}", data)
    return target


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4):
        raise SystemExit(__doc__)
    print(pack(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3] if len(sys.argv) == 4 else ".")))
