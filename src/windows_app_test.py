"""Pack build products as the Windows release does. On Windows, also open Eco.exe of the result.

    python src/windows_app_test.py [PRODUCTS]    PRODUCTS defaults to bin, and to stand-ins elsewhere
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import zipfile

import windows_app

WINDOWS = os.name == "nt"


def processes(folder):
    """Process id to program, of what runs from folder."""
    script = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; " \
             "Get-CimInstance Win32_Process | % { \"$($_.ProcessId)|$($_.CommandLine)|$($_.ExecutablePath)\" }"
    out = subprocess.check_output(["powershell", "-NoProfile", "-Command", script], encoding="utf-8", errors="replace")
    rows = [row.split("|") for row in out.splitlines()]
    return {int(row[0]): row for row in rows if row[-1].lower().startswith(str(folder).lower())}


def main(work):
    if len(sys.argv) > 1 or WINDOWS:
        products = Path(sys.argv[1] if len(sys.argv) > 1 else windows_app.SRC.parent / "bin")
    else:
        products = work / "products"
        for name in (*windows_app.PRODUCTS, "eco-launcher.exe", "eco-tests.exe", "SDL3-LICENSE.txt"):
            (products / name).parent.mkdir(parents=True, exist_ok=True)
            (products / name).write_text(name)
    archive = windows_app.pack(products, "1.2.3", work)
    with zipfile.ZipFile(archive) as z:
        z.extractall(work / "out dir ñ")
    root = work / "out dir ñ/eco-v1.2.3-windows-amd64"
    assert sorted(p.name for p in root.iterdir()) == ["Eco.exe", "Start.txt", "app"]
    assert (root / "Eco.exe").read_bytes() == (products / "eco-launcher.exe").read_bytes()
    assert sorted(p.name for p in (root / "app").glob("*.exe")) == ["eco-desktop.exe", "eco-tray.exe", "eco.exe"]
    for name in (*windows_app.PRODUCTS[:-2], "eco-agents/__main__.py", "docs/README.md", "licenses/LICENSE", "licenses/stb.txt",
                 *("licenses/" + p.name for p in products.glob("*-LICENSE.txt"))):
        assert (root / "app" / name).is_file(), name
    if WINDOWS:
        root = root.resolve()
        env = dict(os.environ, ECO_HOME=str(work / "home"))
        assert subprocess.run([root / "app/eco.exe", "help"], env=env, capture_output=True).returncode == 0
        assert subprocess.run([root / "Eco.exe", "--hidden"], env=env, timeout=20).returncode == 0
        time.sleep(4)
        running = processes(root)
        for pid in running:
            subprocess.run(["taskkill", "/F", "/PID", str(pid)], capture_output=True)
        tray = [row for row in running.values() if row[-1].lower().endswith("\\app\\eco-tray.exe")]
        assert len(tray) == 1 and tray[0][1].endswith(" --hidden"), running
        time.sleep(1)
    print("Windows release layout passed" + (", and Eco.exe opened the tray" if WINDOWS else ""))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="eco-windows-", ignore_cleanup_errors=True) if sys.version_info >= (3, 10) \
            else tempfile.TemporaryDirectory(prefix="eco-windows-") as tmp:
        main(Path(tmp))
