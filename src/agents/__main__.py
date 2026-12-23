"""Optional Eco Remote Agents runtime. Launched by the native CLI with python -I."""
import sys

from common import Error, send

if __name__ == "__main__":
    try:
        if sys.argv[2] == "worker":
            from worker import serve
            serve(*sys.argv[3:])
        elif sys.argv[2] == "forget":
            from sessions import forget
            forget(sys.argv[3])
        elif sys.argv[2] == "images":
            from image_server import serve
            serve(sys.argv[3])
        else:
            from client import main
            main(*sys.argv[3:])
    except (EOFError, BrokenPipeError):
        pass
    except Error as exc:
        if sys.argv[2] == "worker":
            send({"type": "error", "message": str(exc)})
        else:
            print("eco:", exc, file=sys.stderr)
        sys.exit(125)
