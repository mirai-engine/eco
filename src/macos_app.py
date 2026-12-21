"""Build a self-contained Eco.app on macOS from the four native build products."""
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

BIN = Path(__file__).resolve().parent.parent / "bin"
PRODUCTS = ("eco", "eco-tray", "eco-desktop", "eco-viewer.dylib")


def output(*args):
    return subprocess.check_output(args, text=True)


def embed(app):
    macos = app / "Contents/MacOS"
    libs = app / "Contents/Frameworks"
    libs.mkdir()
    sources = {}

    def copy_binary(source, dest):
        source = source.resolve(strict=True)
        if dest in sources:
            if sources[dest] != source:
                raise ValueError(f"Conflicting library paths for {dest.name}")
            return
        sources[dest] = source
        shutil.copyfile(source, dest)
        dest.chmod(0o755)
        flags = []
        deps = output("otool", "-L", source).splitlines()[1:]
        if dest.suffix == ".dylib":
            deps = deps[1:]  # LC_ID_DYLIB
            flags += ["-id", "@rpath/" + dest.name]
        for row in deps:
            name = row.strip().split(" (compatibility version")[0]
            if name.startswith(("/System/Library/", "/usr/lib/")):
                continue
            path = Path(name)
            if name.startswith(("@loader_path/", "@rpath/")):
                path = source.parent / name.split("/", 1)[1]
            if not path.is_absolute() or not path.is_file():
                raise ValueError(f"Cannot locate {name} for {source}")
            copy_binary(path, libs / path.name)
            prefix = "@loader_path/" if dest.parent == libs else "@loader_path/../Frameworks/"
            flags += ["-change", name, prefix + path.name]
        if flags:
            if subprocess.run(["codesign", "-d", dest], stderr=subprocess.DEVNULL).returncode == 0:
                subprocess.run(["codesign", "--remove-signature", dest], check=True)
            subprocess.run(["install_name_tool", *flags, dest], check=True)
        if dest.parent == libs:
            formula = source.parent.parent
            target = app / "Contents/Resources/licenses" / formula.parent.name / formula.name
            for pattern in ("LICENSE*", "COPYING*", "LICENCE*", "NOTICE*"):
                for notice in formula.glob(pattern):
                    if notice.is_file():
                        target.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(notice, target / notice.name)

    for name in PRODUCTS:
        copy_binary(BIN / name, macos / name)


def build(app):
    macos = app / "Contents/MacOS"
    macos.mkdir(parents=True)
    with Path(__file__).with_name("Eco-Info.plist").open("rb") as f:
        info = plistlib.load(f)
    identity = os.getenv("ECO_CODESIGN_IDENTITY", "-")
    version, number = os.getenv("ECO_VERSION", ""), os.getenv("ECO_BUILD", "")
    if identity != "-" or version or number:
        if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not re.fullmatch(r"[1-9]\d*", number):
            raise ValueError("Set ECO_VERSION=x.y.z and ECO_BUILD to a positive build number")
        info.update(CFBundleShortVersionString=version, CFBundleVersion=number)
    with (app / "Contents/Info.plist").open("wb") as f:
        plistlib.dump(info, f)
    resources = app / "Contents/Resources"
    resources.mkdir()
    shutil.copyfile(BIN.parent / "LICENSE", resources / "LICENSE")
    shutil.copyfile(Path(__file__).with_name("Eco.icns"), resources / "Eco.icns")
    shutil.copytree(BIN / "eco-agents", resources / "eco-agents", ignore=shutil.ignore_patterns("__pycache__"))
    embed(app)
    sign = ["codesign", "--force", "--sign", identity]
    if identity != "-":
        sign += ["--options", "runtime", "--timestamp"]
    for file in sorted((app / "Contents/Frameworks").iterdir()):
        subprocess.run([*sign, file], check=True)
    for name, suffix in (("eco", "cli"), ("eco-desktop", "desktop"), ("eco-viewer.dylib", "viewer")):
        ident = info["CFBundleIdentifier"] + "." + suffix
        subprocess.run([*sign, "--identifier", ident, macos / name], check=True)
    subprocess.run([*sign, app], check=True)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    if identity != "-":
        subprocess.run(["codesign", "--verify", "-R=anchor apple generic and "
                        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists", app], check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=BIN) as work:
        staged = Path(work) / "Eco.app"
        build(staged)
        target = BIN / "Eco.app"
        previous = Path(work) / "previous.app"
        if target.exists():
            target.rename(previous)
        try:
            staged.rename(target)
        except OSError:
            if previous.exists():
                previous.rename(target)
            raise
