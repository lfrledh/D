"""Exercise legacy CLI abuse cases through the same provider core. Tests only."""
import argparse
import json
import sys
from pathlib import Path
from typing import Any, Callable, Sequence

here = Path(__file__).resolve()
sys.path[:0] = [str(here.parents[1] / "Python"), str(here.parents[3] / "Engines/mlx.audio.sa3/Python")]
import d_audio_backend as provider
from d_audio_backend import (OutputDeliveryError, InferenceResult, run_inference,
                             _neutralize_descriptor, _emit_configuration_error)


class EventWriter:
    def __init__(self) -> None:
        self.broken = False
        self.terminal = False

    def emit(self, value: dict[str, Any], *, terminal: bool = False) -> None:
        if self.broken:
            raise OutputDeliveryError("stdout is unavailable")
        if terminal and self.terminal:
            raise OutputDeliveryError("terminal event already emitted")
        try:
            text = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
            sys.stdout.write(text + "\n")
            sys.stdout.flush()
        except (BrokenPipeError, OSError, UnicodeError, ValueError) as exc:
            self.broken = True
            _neutralize_descriptor(1)
            raise OutputDeliveryError(f"stdout delivery failed: {exc}") from exc
        if terminal:
            self.terminal = True

    def progress(self, run_id: str, phase: str, completed: int, total: int) -> None:
        self.emit({"schemaVersion": 1, "type": "progress", "runID": run_id,
                   "phase": phase, "completed": completed, "total": total})


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="d_audio_backend.py", exit_on_error=False)
    parser.add_argument("--request", required=True)
    parser.add_argument("--job-directory", required=True)
    parser.add_argument("--model-directory", required=True)
    parser.add_argument("--profile", required=True, choices=("sm-music", "sm-sfx", "medium"))
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--vendor-directory", required=True)
    parser.add_argument("--inspect", action="store_true")
    parser.add_argument("--access-manifest")
    parser.add_argument("--access-run-id")
    parser.add_argument("--access-source-directory")
    return parser


def execute(argv, writer, engine, cancelled):
    try:
        arguments = _parser().parse_args(argv)
    except (argparse.ArgumentError, SystemExit) as exc:
        return _emit_configuration_error(writer, f"invalid CLI arguments: {exc}")
    return provider._execute(arguments, writer, engine, cancelled)


def main(argv: Sequence[str] | None = None, *, engine: Callable[..., InferenceResult] = run_inference) -> int:
    return execute(argv, EventWriter(), engine, lambda: False)


if __name__ == "__main__":
    raise SystemExit(main())
