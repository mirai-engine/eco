"""Run Eco.app as an ordinary Mac app in a disposable home. Shows its window for a few seconds."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "bin/Eco.app"
MACOS = APP / "Contents/MacOS"
KEY = "ab" * 32


def output(*args, env=None):
    return subprocess.run(args, env=env, capture_output=True, text=True, timeout=15, check=True).stdout


def wait(test, seconds=10):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if value := test():
            return value
        time.sleep(.1)
    raise AssertionError("timeout")


def kind(pid):
    """A regular app has a Dock icon. An accessory only has the menu bar icon."""
    script = ('ObjC.import("AppKit"); const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier('
              f'{pid}); app.isNil() ? "" : ["regular", "accessory", "prohibited"][app.activationPolicy]')
    return output("osascript", "-l", "JavaScript", "-e", script).strip()


def children(pid):
    found = subprocess.run(["pgrep", "-lP", str(pid)], capture_output=True, text=True).stdout
    return {line.split()[1].rsplit("/")[-1] for line in found.splitlines()}


def main(home):
    state = home / ".eco"
    state.mkdir(mode=0o700)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as port:
        port.bind(("127.0.0.1", 0))
        address = f"127.0.0.1:{port.getsockname()[1]}"
    (state / "tray.conf").write_text(f"listen_addr={address}\nroot_path={home}\naccess_mode=run\n"
                                     "auto_start_server=true\nterminal_command=Terminal.app\n")
    env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
    # Another HOME keeps the account's login items out of this test.
    env.update(HOME=str(home), ECO_HOME=str(state), ECO_CONTROL_SOCKET=str(state / "control"))
    eco = MACOS / "eco"
    app = subprocess.Popen([MACOS / "eco-tray", "--hidden"], env=env)
    try:
        wait(lambda: (state / "control").exists())
        assert wait(lambda: kind(app.pid)) == "accessory"
        # Nobody may use the screen, so nothing here can read it.
        time.sleep(2)
        assert children(app.pid) == {"eco"}, children(app.pid)

        # Opening the app again shows the window and adds the Dock icon to the same process.
        flags = [f for k in ("HOME", "ECO_HOME", "ECO_CONTROL_SOCKET") for f in ("--env", f"{k}={env[k]}")]
        subprocess.run(["open", *flags, APP], check=True)
        wait(lambda: kind(app.pid) == "regular")
        assert app.poll() is None

        # The socket belongs to the helper. A short permission check runs the same program.
        helper = state / "desktop.sock"
        assert not helper.exists()
        output(eco, "access", "set", KEY, "trusted", env=env)
        wait(helper.exists)
        output(eco, "access", "set", KEY, "guest", env=env)
        wait(lambda: not helper.exists())
        output(eco, "access", "view", KEY, "allow", env=env)
        wait(helper.exists)
    finally:
        app.terminate()
        app.wait(8)
    assert not (state / "control").exists()
    time.sleep(1)
    left = subprocess.run(["pgrep", "-f", str(state)], capture_output=True, text=True).stdout
    assert not left, left
    assert not (home / "Library/LaunchAgents/com.eco.tray.plist").exists()
    print("Dock icon, reopening, on-demand screen helper and a clean quit passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="eco-ui-", dir="/tmp") as tmp:
        main(Path(tmp).resolve())
