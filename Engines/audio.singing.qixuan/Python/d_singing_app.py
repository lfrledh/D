#!/usr/bin/env python3
"""App access wrapper for the fixed SING-RENDER1 renderer."""

from __future__ import annotations

from pathlib import Path
import sys
from typing import Callable, Sequence
import uuid

# The signed interpreter is started with -I -S -B. Do not process user sites
# or executable .pth files; use only the two sealed application directories.
if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve(strict=True).parent))
    sys.path.append(str(Path(sys.executable).resolve(strict=True).parents[1] /
                        f"lib/python{sys.version_info.major}.{sys.version_info.minor}/site-packages"))

from d_audio_access import AudioAccessError, acquire_file_access
import d_singing_render as renderer


def _paths(argv: Sequence[str]) -> tuple[Path, str, dict[str, str], tuple[Path, ...]]:
    if len(argv) != 17 or tuple(argv[index] for index in (0, 2, 4)) != (
        "--access-manifest", "--access-run-id", "--",
    ):
        raise renderer.RenderInputError(
            "expected access manifest/run ID, '--', and six renderer option/path pairs"
        )
    manifest = renderer.checked_absolute_path(argv[1], label="--access-manifest")
    try:
        run_id = str(uuid.UUID(argv[3]))
    except (ValueError, AttributeError, TypeError) as exc:
        raise renderer.RenderInputError("--access-run-id must be a UUID") from exc
    arguments = renderer._parse_arguments(argv[5:])
    request = renderer.checked_absolute_path(arguments["--request"], label="--request")
    bank = renderer.checked_absolute_path(
        arguments["--bank-directory"], label="--bank-directory"
    )
    vocoder = renderer.checked_absolute_path(
        arguments["--vocoder-directory"], label="--vocoder-directory"
    )
    output = renderer.checked_absolute_path(
        arguments["--output-directory"], label="--output-directory"
    )
    run = request.parent
    if output.name != "job" or output.parent != run:
        raise renderer.RenderInputError(
            "access mode requires request and output to share one run directory"
        )
    allowed: list[Path] = []
    for path in (bank, vocoder, run):
        if path == Path(path.anchor):
            raise renderer.RenderInputError("access grants must not name a filesystem root")
        if path not in allowed:
            allowed.append(path)
    if any(manifest == path or path in manifest.parents for path in allowed):
        raise renderer.RenderInputError(
            "access manifest must remain outside the granted material and run directories"
        )
    return manifest, run_id, arguments, tuple(allowed)


def _progress_writer(run_id: str) -> tuple[Callable[[dict[str, str]], None], list[str]]:
    stages: list[str] = []

    def progress(event: dict[str, str]) -> None:
        expected = renderer.STAGE_NAMES[len(stages)] if len(stages) < len(renderer.STAGE_NAMES) else None
        if (
            type(event) is not dict
            or set(event) != {"type", "runID", "stage"}
            or event.get("type") != "progress"
            or event.get("runID") != run_id
            or event.get("stage") != expected
        ):
            raise renderer.RenderRuntimeError("renderer progress stream is invalid")
        stages.append(event["stage"])
        renderer._write_descriptor(1, renderer.json_bytes(event))

    return progress, stages


def _execute(argv: Sequence[str]) -> int:
    try:
        manifest, run_id, arguments, allowed = _paths(argv)
    except renderer.ContractError as exc:
        renderer._write_error(exc)
        return 2

    entered_access = False
    with renderer._signal_cancellation() as checkpoint:
        render_error: BaseException | None = None
        result: dict[str, object] | None = None
        try:
            with acquire_file_access(
                manifest, run_id=run_id, allowed_paths=allowed
            ):
                entered_access = True
                progress, stages = _progress_writer(run_id)
                try:
                    rendered = renderer.render(
                        arguments["--request"], arguments["--bank-directory"],
                        arguments["--vocoder-directory"], arguments["--vendor-directory"],
                        arguments["--profile"], arguments["--output-directory"],
                        progress=progress, checkpoint=checkpoint,
                    )
                    if tuple(stages) != renderer.STAGE_NAMES:
                        raise renderer.RenderRuntimeError(
                            "renderer did not emit exactly seven ordered progress events"
                        )
                    if type(rendered) is not dict or rendered.get("runID") != run_id:
                        raise renderer.RenderRuntimeError("renderer result runID is invalid")
                    result = rendered
                except BaseException as exc:
                    # Leave the access scope normally so its cleanup failure cannot
                    # be suppressed by the renderer's primary failure.
                    render_error = exc
        except AudioAccessError:
            if not entered_access:
                renderer._write_error("singing file access configuration failed")
                return 2
            detail = "singing file access release failed"
            if render_error is not None:
                detail += f"; original render stop/error: {render_error}"
            renderer._write_error(detail)
            return 1

        if render_error is not None:
            if isinstance(render_error, renderer.RenderCancelled):
                renderer._write_error(render_error)
                return 130
            if isinstance(render_error, renderer.RenderInputError):
                renderer._write_error(render_error)
                return 2
            renderer._write_error(render_error)
            return 1

        if result is None:
            renderer._write_error("renderer completed without a validated result")
            return 1
        try:
            # Access release is complete. There is deliberately no cancellation
            # checkpoint after the renderer's publication commit point.
            renderer._write_descriptor(1, renderer.json_bytes({
                "type": "result", "runID": run_id, "resultPath": "result.json",
            }))
        except BaseException as exc:
            renderer._write_error(exc)
            return 1
        return 0


def main(argv: Sequence[str] | None = None) -> int:
    return _execute(sys.argv[1:] if argv is None else argv)


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    raise SystemExit(main())
