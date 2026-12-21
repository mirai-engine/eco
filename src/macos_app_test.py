"""Exercise the macOS installer in a disposable login home, without starting the real tray."""
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import runpy
import subprocess
import sys
import tempfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "bin/Eco.app"
INSTALL = ROOT / "src/install-macos.py"


def run(*args, ok=True):
    result = subprocess.run(args, capture_output=True, text=True, timeout=45)
    assert (result.returncode == 0) == ok, (args, result.stdout, result.stderr)
    return result.stdout + result.stderr


def main(home):
    os.environ["HOME"] = str(home)
    for key in list(os.environ):
        if key.startswith("ECO_"):
            del os.environ[key]
    target = home / "Applications/Eco.app"
    cli = home / ".local/bin/eco"
    login = home / "Library/LaunchAgents/com.eco.tray.plist"
    state = home / ".eco"
    state.mkdir(mode=0o700)
    (state / "sentinel").write_text("keep")

    def install(src, *args, ok=True):
        return run(sys.executable, "-B", INSTALL, "--local", src, *args, ok=ok)

    assert "First installation" in install(APP, "--check")
    assert not target.exists() and not cli.exists()
    run(sys.executable, "-B", INSTALL, APP, ok=False)
    assert not target.exists()
    cli.parent.mkdir(parents=True)
    legacy = home / ".local/opt/eco/old/eco"
    cli.symlink_to(legacy)
    assert "existing CLI" in install(APP, "--check")
    assert "--accept-new-build" in install(APP, ok=False)
    assert cli.readlink() == legacy
    cli.unlink()
    install(APP)
    assert cli.resolve() == target / "Contents/MacOS/eco"
    assert (target / "Contents/Resources/LICENSE").is_file()
    info = plistlib.loads((target / "Contents/Info.plist").read_bytes())
    assert (target / "Contents/Resources" / (info["CFBundleIconFile"] + ".icns")).is_file()
    assert (target / "Contents/Resources/eco-agents/__main__.py").is_file()
    assert "usage:" in run(cli, "--host", "test", "agents", "--help")
    assert run(cli, "autostart", "status") == "disabled\n"
    run(cli, "autostart", "enable")
    previous_login = login.read_bytes()
    assert plistlib.loads(previous_login)["AssociatedBundleIdentifiers"] == ["com.mirai.eco"]
    assert "Same signing identity" in install(APP, "--check")
    install(APP)
    for lock in ("server.lock", "tray.lock"):
        with (state / lock).open("a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            assert "Quit Eco" in install(APP, ok=False)

    with tempfile.TemporaryDirectory(dir=home) as work:
        other = Path(work) / "Eco.app"
        run("ditto", APP, other)
        run("plutil", "-replace", "CFBundleVersion", "-string", "2", other / "Contents/Info.plist")
        install(other, "--accept-new-build", ok=False)
        run("codesign", "--force", "--sign", "-", other)
        assert "Permissions may be requested" in install(other, "--check")
        assert "--accept-new-build" in install(other, ok=False)
        assert "Same signing identity" in install(APP, "--check")
        with patch.object(Path, "replace", side_effect=OSError("simulated link failure")):
            try:
                runpy.run_path(str(INSTALL))["install"](other, local=True, accept=True)
            except OSError as error:
                assert str(error) == "simulated link failure"
            else:
                raise AssertionError("expected link failure")
        assert "Same signing identity" in install(APP, "--check")
        assert login.read_bytes() == previous_login
        install(other, "--accept-new-build")
        assert "Same signing identity" in install(other, "--check")
        backups = list((home / ".local/state/eco").glob("pre-update-*/Eco.app.zip"))
        assert len(backups) == 2
        for backup in backups:
            run("unzip", "-tq", backup)

    assert login.read_bytes() == previous_login
    assert (state / "sentinel").read_text() == "keep"
    assert (target / "Contents/Resources/eco-agents/__main__.py").is_file()
    assert "usage:" in run(cli, "--host", "test", "agents", "--help")
    assert run(cli, "autostart", "status") == "enabled\n"
    run(cli, "help")
    for directory in ("Frameworks", "MacOS"):
        for binary in (target / "Contents" / directory).iterdir():
            lines = run("otool", "-L", binary).splitlines()[1:]
            if binary.suffix == ".dylib":
                assert lines.pop(0).strip().startswith(f"@rpath/{binary.name} ")
            for line in lines:
                assert line.strip().startswith(("/usr/lib/", "/System/Library/", "@loader_path/")), line
    ctypes.CDLL(str(target / "Contents/MacOS/eco-viewer.dylib"))
    print("Mac bundle, local signature changes, locked updates, backup and login checks passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="eco-install-") as tmp:
        main(Path(tmp).resolve())
