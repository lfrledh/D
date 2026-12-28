"""Shared d-engine/1 host. The signed launcher supplies the module, never the job."""
import importlib.util
import json
import os
import signal
import sys
from pathlib import Path


class EngineFault(Exception):
    """A reviewed diagnostic, never a raw exception from an imported package."""
    def __init__(self, category, detail):
        if category not in ("inputIntegrityChanged", "execution") or not isinstance(detail, str) or not detail:
            raise ValueError("bad engine diagnostic")
        self.category = category
        self.detail = detail[:4096]


def main():
    sys.modules["d_engine"] = sys.modules[__name__]
    # Keep native library output and plugin prints off the protocol stream.
    sys.stdout.flush()
    stream = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    packet = json.load(sys.stdin.buffer)
    if packet.get("protocol") != "d-engine/1" or packet.get("action") not in (
            "inspect", "estimate", "prepare", "run"):
        raise ValueError("invalid engine request")
    sequence = 0

    def send(kind, data):
        nonlocal sequence
        envelope = {"protocol": "d-engine/1", "id": packet["id"], "sequence": sequence, kind: data}
        payload = json.dumps(envelope, separators=(",", ":"), allow_nan=False).encode() + b"\n"
        view = memoryview(payload)
        while view:
            sent = stream.write(view)
            if not sent:
                raise BrokenPipeError
            view = view[sent:]
        sequence += 1

    def cancel(*_):
        raise InterruptedError("cancelled")

    signal.signal(signal.SIGTERM, cancel)
    # The dispatch worker performing posix_spawn can block TERM. Unblock only
    # this child's cancellation signal after the handler is installed.
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
    try:
        path = Path(sys.argv[1])
        # Only siblings of the signed implementation, never model, project or cwd.
        sys.path.insert(0, str(path.parent))
        spec = importlib.util.spec_from_file_location("d_local_engine", path)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        try:
            spec.loader.exec_module(module)
            action = getattr(module, packet["action"])
            result = action(packet["declaration"], packet["payload"], lambda output: send("event", output))
        finally:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            # Initialization can fail after installing the release hook. Exit status
            # remains observable even if the consumer has already closed its pipe.
            primary = sys.exc_info()[1]
            release = getattr(module, "release", None)
            if release is not None:
                try:
                    release()
                except BaseException:
                    if isinstance(primary, EngineFault) and primary.category == "inputIntegrityChanged":
                        send("error", {"category": primary.category, "detail": primary.detail})
                    raise SystemExit(75)
            elif sys.exc_info()[0] is None:
                raise SystemExit(75)
        send("result", result)
    except EngineFault as error:
        send("error", {"category": error.category, "detail": error.detail})
        return 1
    except Exception as error:
        # Do not place prompts, model paths or tracebacks on the control channel.
        send("error", type(error).__name__)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
