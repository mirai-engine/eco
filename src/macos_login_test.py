"""Check Eco.app's login item. It changes the account's real settings, so it only runs in CI."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

APP = Path(__file__).resolve().parent.parent / "bin/Eco.app"


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        raise SystemExit("This test changes the login items of the current account. Run it in CI.")
    home = Path.home()
    target = home / "Applications/Eco.app"
    agent = home / "Library/LaunchAgents/com.eco.tray.plist"
    link = home / ".local/bin/eco"
    assert not target.exists() and not agent.exists() and not link.exists()
    target.parent.mkdir(exist_ok=True)
    shutil.copytree(APP, target, symlinks=True)
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(target / "Contents/MacOS/eco")
    agent.parent.mkdir(parents=True, exist_ok=True)

    def earlier_version():
        agent.write_bytes(plistlib.dumps({"Label": "com.eco.tray", "RunAtLoad": True,
                                          "ProgramArguments": ["/usr/bin/true", "--hidden"]}))

    def login(action):
        run = subprocess.run([link, "autostart", action], capture_output=True, text=True, timeout=20)
        assert run.returncode == 0, (action, run.stdout, run.stderr)
        return run.stdout.strip()

    assert login("status") == "disabled"
    assert login("enable") == "enabled" and login("status") == "enabled"
    assert not agent.exists()
    assert login("disable") == "disabled" and login("status") == "disabled"

    # Opening the app replaces the agent file of an earlier version and keeps the choice.
    earlier_version()
    assert login("status") == "enabled"
    with tempfile.TemporaryDirectory(dir="/tmp") as state:
        os.chmod(state, 0o700)
        app = subprocess.Popen([target / "Contents/MacOS/eco-tray", "--hidden"], env=dict(os.environ, ECO_HOME=state))
        try:
            end = time.monotonic() + 15
            while agent.exists() and time.monotonic() < end:
                time.sleep(.1)
            assert not agent.exists() and app.poll() is None
        finally:
            app.terminate()
            app.wait(8)
    assert login("status") == "enabled"
    assert login("disable") == "disabled"
    print("Login item, choice from an earlier version and removal passed")


if __name__ == "__main__":
    main()
