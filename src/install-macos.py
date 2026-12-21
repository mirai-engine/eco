#!/usr/bin/env python3
"""Install a verified Eco.app for the current macOS user while the tray is stopped."""
import argparse
from contextlib import ExitStack
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile


def check(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def verify(app, local):
    requirement = 'identifier "com.mirai.eco"'
    if not local:
        requirement += (" and anchor apple generic and "
                        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists")
    check("codesign", "--verify", "--strict", "--deep", "-R=" + requirement, app)
    if not local:
        check("spctl", "--assess", "--type", "execute", app)
    for name in ("eco", "eco-tray", "eco-desktop", "eco-viewer.dylib"):
        binary = app / "Contents/MacOS" / name
        if binary.is_symlink() or not binary.is_file():
            raise ValueError(f"Expected a regular file at {binary}")


def replace_bundle(staged, target):
    if not target.exists():
        staged.rename(target)
        return
    # Atomic exchange keeps the previous bundle available until the rest of the install commits.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(staged), os.fsencode(target), 2) != 0:  # RENAME_SWAP
        raise OSError(ctypes.get_errno(), "Cannot exchange app bundles")


def identity_changes(app, candidate, local):
    verify(app, local)
    changes = []
    for path in (".", "Contents/MacOS/eco", "Contents/MacOS/eco-desktop"):
        requirement = subprocess.check_output(
            ["codesign", "-d", "-r-", app / path], stderr=subprocess.STDOUT, text=True)
        rule = next((line.split(" => ", 1)[1] for line in requirement.splitlines()
                     if line.startswith(("designated => ", "# designated => "))), "")
        if not rule:
            raise ValueError("Cannot determine the installed signing identity")
        result = subprocess.run(["codesign", "--verify", "-R=" + rule, candidate / path],
                                capture_output=True)
        if result.returncode:
            if not local or not rule.startswith("cdhash "):
                raise ValueError(f"Signing identity mismatch for {path}")
            changes.append((app / path).name)
    return changes


def install(source, local=False, preview=False, accept=False):
    home = Path.home()
    eco = Path(os.environ.get("ECO_HOME", home / ".eco"))
    app = home / "Applications/Eco.app"
    cli = home / ".local/bin/eco"
    exe = app / "Contents/MacOS/eco"
    login = home / "Library/LaunchAgents/com.eco.tray.plist"
    if app.is_symlink() or login.is_symlink():
        raise ValueError("Unexpected symlink in the installation")
    migration = False
    if cli.is_symlink():
        dest = cli.resolve()
        migration = dest != exe.resolve()
        if migration and not (dest.name == "eco" and
                (home / ".local/opt/eco").resolve() in dest.parents):
            raise ValueError(f"Unrelated link at {cli}")
    elif cli.exists():
        raise ValueError(f"Refusing to replace a regular file at {cli}")

    if preview:
        verify(source, local)
        changes = identity_changes(app, source, local) if app.exists() else []
        if migration:
            changes.append("existing CLI installation")
        if changes:
            print("Permissions may be requested again for " + ", ".join(changes))
        else:
            print("Same signing identity" if app.exists() else "First installation")
        return
    eco.mkdir(mode=0o700, parents=True, exist_ok=True)
    with ExitStack() as stack:
        for name in ("tray.lock", "server.lock"):
            fd = os.open(eco / name, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
            stack.callback(os.close, fd)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("Quit Eco and stop the listener before updating") from None
        app.parent.mkdir(parents=True, exist_ok=True)
        stage = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=app.parent))) / "Eco.app"
        check("ditto", source, stage)
        verify(stage, local)
        previous = app.exists()
        changes = identity_changes(app, stage, local) if previous else []
        if (changes or migration) and not accept:
            raise ValueError("macOS may request permissions again. Review with --check, "
                             "then use --accept-new-build to proceed.")
        login_data = login.read_bytes() if login.exists() else None
        if login_data is not None:
            saved = plistlib.loads(login_data)
            if saved.get("Label") != "com.eco.tray":
                raise ValueError("Unexpected login agent")
        if changes or migration:
            state = home / ".local/state/eco"
            state.mkdir(mode=0o700, parents=True, exist_ok=True)
            backup = Path(tempfile.mkdtemp(prefix="pre-update-", dir=state))
            if previous:
                check("ditto", "-c", "-k", "--keepParent", app, backup / "Eco.app.zip")
            if cli.is_symlink():
                (backup / "cli-target").write_text(os.readlink(cli))
            if login_data is not None:
                (backup / login.name).write_bytes(login_data)
            print(f"Previous installation saved in {backup}")
        cli.parent.mkdir(parents=True, exist_ok=True)
        link = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=cli.parent))) / "eco"
        link.symlink_to(exe)
        replace_bundle(stage, app)
        try:
            check(exe, "help", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if login_data is not None:
                check(exe, "autostart", "enable")
            link.replace(cli)
        except BaseException:
            if login_data is not None:
                # The new version may have replaced the agent file with a login item.
                subprocess.run([exe, "autostart", "disable"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if previous:
                replace_bundle(stage, app)
            else:
                app.rename(stage)
            if login_data is not None:
                login.write_bytes(login_data)
            raise
    print(f"Installed {app}. Open Eco to start it.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--local", action="store_true", help="Allow your own ad hoc development build")
    parser.add_argument("--check", action="store_true", help="Inspect without installing")
    parser.add_argument("--accept-new-build", action="store_true",
                        help="Accept possible permission prompts on local updates or migration")
    args = parser.parse_args()
    try:
        install(args.bundle, args.local, args.check, args.accept_new_build)
    except (ValueError, OSError, subprocess.CalledProcessError) as err:
        raise SystemExit(f"Eco install failed: {err}")
