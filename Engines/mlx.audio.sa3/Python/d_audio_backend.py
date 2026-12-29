#!/usr/bin/env python3
"""AUDIO1 JSON-lines CLI for the pinned local SA3 provider."""

from __future__ import annotations

from types import SimpleNamespace
import hashlib
import json
import os
from pathlib import Path
import signal
import sys
import time
from typing import Any, Callable
import uuid

from d_audio_access import AudioAccessError, acquire_file_access

from d_audio_contract import (
    CHANNELS,
    MODEL_REPOSITORY,
    SAMPLE_RATE,
    AudioRequest,
    ContractError,
    WaveData,
    checked_absolute_path,
    encode_float32_wave,
    estimate_peak_bytes,
    json_bytes,
    load_strict_json,
    preserve_inpaint_outside,
    publish_exclusive,
    read_source_wave,
    validate_float32_output,
    validate_launch_paths,
    validate_manifest,
    validate_request,
    validate_source_relationships,
    verify_manifest_weights,
)
from d_audio_sa3 import CancelledError, InferenceResult, run_inference, verify_vendor


class OutputDeliveryError(Exception):
    pass


def _neutralize_descriptor(descriptor: int) -> None:
    """Make interpreter shutdown flushing harmless after a stream write fails."""
    replacement = None
    try:
        replacement = os.open(os.devnull, os.O_WRONLY | getattr(os, "O_CLOEXEC", 0))
        os.dup2(replacement, descriptor)
    except OSError:
        return
    finally:
        if replacement is not None:
            try:
                os.close(replacement)
            except OSError:
                pass


class EventWriter:
    def __init__(self, owner, forward):
        self.owner = owner
        self.forward = forward
        self.terminal = None

    def emit(self, value, *, terminal=False):
        if self.terminal is not None or not terminal or value.get("runID") not in (self.owner, None):
            raise OutputDeliveryError("Unexpected terminal")
        self.terminal = value

    def progress(self, run_id, phase, completed, total):
        if (self.terminal is not None or self.owner != run_id
                or type(completed) is not int or type(total) is not int or not 0 <= completed <= total or total <= 0):
            raise OutputDeliveryError("Invalid progress")
        self.forward({"progress": {"completed": completed, "total": total}})


class _DeferredTerminalWriter:
    """Hold one terminal event until security-scoped access has been released."""

    def __init__(self, writer: EventWriter) -> None:
        self.writer = writer
        self.pending: dict[str, Any] | None = None

    def emit(self, value: dict[str, Any], *, terminal: bool = False) -> None:
        if not terminal:
            self.writer.emit(value)
            return
        if self.pending is not None:
            raise OutputDeliveryError("terminal event already deferred")
        self.pending = value

    def progress(self, run_id: str, phase: str, completed: int, total: int) -> None:
        self.writer.progress(run_id, phase, completed, total)

    def deliver(self) -> None:
        if self.pending is None:
            raise OutputDeliveryError("terminal event was not produced")
        self.writer.emit(self.pending, terminal=True)


def _diagnostic(message: str) -> None:
    try:
        sys.stderr.write(message + "\n")
        sys.stderr.flush()
    except (BrokenPipeError, OSError, UnicodeError):
        _neutralize_descriptor(2)


def _error_event(run_id: str | None, kind: str, message: str) -> dict[str, Any]:
    return {"schemaVersion": 1, "type": "error", "runID": run_id,
            "kind": kind, "message": message or "unknown error"}


def _source_conversion(encoding: str) -> str:
    if encoding == "int32":
        return "signed-int32-to-IEEE-float32-rounded"
    if encoding in ("int16", "int24"):
        return f"signed-{encoding}-to-IEEE-float32-exact"
    return "IEEE-float32-preserved"


def _metadata(
    request: AudioRequest,
    profile: str,
    manifest: Any,
    source: WaveData | None,
    inference: InferenceResult,
) -> dict[str, Any]:
    metadata: dict[str, Any] = {
        "request": request.snapshot,
        "profile": profile,
        "modelRepository": MODEL_REPOSITORY,
        "modelRevision": manifest.revision,
        "weightManifest": manifest.provenance(),
        "vendorRevision": "779434a908193105335fd8d833418603625b2859",
        "precision": {"dit": "float16", "text": "float16", "encoder": "float32",
                      "decoder": "float32", "master": "float32"},
        "timingsSeconds": inference.timings_seconds,
        "mlxAllocations": inference.mlx_allocations,
    }
    if source is not None:
        metadata["sourceSampleEncoding"] = source.source_encoding
        metadata["sourceToMasterConversion"] = _source_conversion(source.source_encoding)
    if request.edit_region is not None and request.effective_latent_region is not None:
        metadata["requestedRegionFrames"] = {
            "startFrame": request.edit_region.start_frame,
            "endFrame": request.edit_region.end_frame,
        }
        metadata["effectiveLatentRegion"] = {
            "start": request.effective_latent_region[0],
            "end": request.effective_latent_region[1],
        }
        metadata["inpaintBoundaryPolicy"] = "no-crossfade; exact float32 source conversion outside requested frames"
    if request.operation == "variation":
        metadata["variationGuarantee"] = "approximate reference; no exact melody guarantee"
    return metadata


def _run(
    arguments: SimpleNamespace,
    request_path: Path,
    job: Path,
    model: Path,
    manifest_path: Path,
    vendor: Path,
    writer: Any,
    engine: Callable[..., InferenceResult],
    cancelled: Callable[[], bool],
    *,
    access_run_id: uuid.UUID | None = None,
    access_source_directory: Path | None = None,
) -> int:
    run_id: str | None = None
    try:
        validate_launch_paths(request_path, job, model, manifest_path, vendor)
        request_value = load_strict_json(request_path, label="request")
        request = validate_request(request_value, profile=arguments.profile)
        run_id = request.run_id
        if access_run_id is not None:
            if uuid.UUID(request.run_id) != access_run_id:
                raise ContractError("access run ID does not match request runID", "configuration")
            if (request.source is None) != (access_source_directory is None):
                raise ContractError(
                    "access source directory must be supplied exactly when request has a source",
                    "configuration",
                )
            if request.source is not None:
                assert access_source_directory is not None
                if request.source.path.parent != access_source_directory:
                    raise ContractError(
                        "request source parent does not match --access-source-directory",
                        "configuration",
                    )
        writer.progress(run_id, "validating", 0, 1)
        manifest_value = load_strict_json(manifest_path, label="manifest")
        try:
            manifest = validate_manifest(manifest_value, profile=arguments.profile)
        except ContractError as exc:
            raise ContractError(str(exc), "configuration") from exc
        source: WaveData | None = None
        if request.source is not None:
            validate_source_relationships(request.source, request_path, job, model, manifest_path, vendor)
            source = read_source_wave(request.source)
        if cancelled():
            raise CancelledError("cancelled during validation")
        verify_manifest_weights(manifest, model)
        verify_vendor(vendor)
        writer.progress(run_id, "validating", 1, 1)
        estimated = estimate_peak_bytes(manifest, request.duration_seconds, request.raw.get("loadingStrategy"))
        if arguments.inspect:
            writer.emit({
                "schemaVersion": 1,
                "type": "inspection",
                "runID": run_id,
                "profile": arguments.profile,
                "modelRevision": manifest.revision,
                "requiredWeightBytes": manifest.required_weight_bytes,
                "estimatedPeakBytes": estimated,
                "estimateKind": "conservative-unmeasured",
                "capabilities": {"generate": True, "variation": "approximate",
                                 "inpaint": "exact-outside-region-after-float32-conversion"},
            }, terminal=True)
            return 0

        if source is not None:
            publish_exclusive(job, "frozen-source.wav", source.raw_bytes)
        inference = engine(
            request, manifest, model, vendor, source,
            lambda phase, complete, total: writer.progress(run_id, phase, complete, total),
            cancelled,
        )
        writer.progress(run_id, "cleanup", 0, 1)
        writer.progress(run_id, "cleanup", 1, 1)
        if cancelled():
            raise CancelledError("cancelled after engine cleanup")
        writer.progress(run_id, "publishing", 0, 2)
        publishing_started = time.monotonic()
        samples = inference.samples
        if request.operation == "inpaint":
            assert source is not None and request.edit_region is not None
            samples = preserve_inpaint_outside(samples, source, request.edit_region)
        wav_bytes = encode_float32_wave(samples, request.requested_frames)
        wav_digest = validate_float32_output(wav_bytes, request.requested_frames)
        output_path = publish_exclusive(
            job, "output.wav", wav_bytes,
            validate=lambda content: validate_float32_output(content, request.requested_frames),
        )
        writer.progress(run_id, "publishing", 1, 2)
        inference.timings_seconds["publishing"] = time.monotonic() - publishing_started
        result = {
            "schemaVersion": 1,
            "type": "result",
            "runID": run_id,
            "artifact": {"path": str(output_path), "sha256": wav_digest,
                         "byteCount": len(wav_bytes), "frameCount": request.requested_frames,
                         "sampleRate": SAMPLE_RATE, "channels": CHANNELS, "encoding": "float32"},
            "metadata": _metadata(request, arguments.profile, manifest, source, inference),
        }
        publish_exclusive(job, "result.json", json_bytes(result))
        writer.progress(run_id, "publishing", 2, 2)
        writer.emit(result, terminal=True)
        return 0
    except OutputDeliveryError as exc:
        _diagnostic(str(exc))
        return 2
    except CancelledError as exc:
        try:
            writer.emit(_error_event(run_id, "cancelled", str(exc)), terminal=True)
        except OutputDeliveryError as output_exc:
            _diagnostic(str(output_exc))
        return 130
    except ContractError as exc:
        try:
            writer.emit(_error_event(run_id, exc.kind, str(exc)), terminal=True)
        except OutputDeliveryError as output_exc:
            _diagnostic(str(output_exc))
        return 2
    except Exception as exc:
        _diagnostic(f"engine diagnostic: {exc}")
        try:
            writer.emit(_error_event(run_id, "engine", str(exc)), terminal=True)
        except OutputDeliveryError as output_exc:
            _diagnostic(str(output_exc))
        return 1


def _paths_overlap(first: Path, second: Path) -> bool:
    return first == second or first in second.parents or second in first.parents


def _access_arguments(
    arguments: SimpleNamespace,
    request_path: Path,
    job: Path,
    model: Path,
) -> tuple[Path, uuid.UUID, Path | None, tuple[Path, ...]] | None:
    manifest_raw = arguments.access_manifest
    run_id_raw = arguments.access_run_id
    source_raw = arguments.access_source_directory
    if manifest_raw is None and run_id_raw is None:
        if source_raw is not None:
            raise ContractError(
                "--access-source-directory requires access mode", "configuration"
            )
        return None
    if manifest_raw is None or run_id_raw is None:
        raise ContractError(
            "--access-manifest and --access-run-id must be supplied together",
            "configuration",
        )
    try:
        parsed_run_id = uuid.UUID(run_id_raw)
    except (ValueError, AttributeError, TypeError) as exc:
        raise ContractError("--access-run-id must be a UUID", "configuration") from exc
    access_manifest = checked_absolute_path(manifest_raw, label="--access-manifest")
    source_directory = (
        checked_absolute_path(source_raw, label="--access-source-directory")
        if source_raw is not None else None
    )
    run_directory = request_path.parent
    if job.name != "job" or job.parent != run_directory:
        raise ContractError(
            "access mode requires request and job to share a parent and job to be named 'job'",
            "configuration",
        )
    allowed = (model, run_directory) + ((source_directory,) if source_directory is not None else ())
    if any(path == Path(path.anchor) for path in allowed):
        raise ContractError("access grants must not name a filesystem root", "configuration")
    for index, first in enumerate(allowed):
        for second in allowed[index + 1:]:
            if _paths_overlap(first, second):
                raise ContractError(
                    "model, run, and source access directories must be separate",
                    "configuration",
                )
    if any(path == access_manifest or path in access_manifest.parents for path in allowed):
        raise ContractError(
            "access manifest must remain outside granted model/run/source directories",
            "configuration",
        )
    return access_manifest, parsed_run_id, source_directory, allowed


def _emit_configuration_error(writer: EventWriter, message: str) -> int:
    try:
        writer.emit(_error_event(None, "configuration", message), terminal=True)
    except OutputDeliveryError as output_exc:
        _diagnostic(str(output_exc))
    return 2


def _execute(
    arguments: SimpleNamespace,
    writer: EventWriter,
    engine: Callable[..., InferenceResult],
    cancelled: Callable[[], bool],
) -> int:
    try:
        request_path = checked_absolute_path(arguments.request, label="--request")
        job = checked_absolute_path(arguments.job_directory, label="--job-directory")
        model = checked_absolute_path(arguments.model_directory, label="--model-directory")
        manifest_path = checked_absolute_path(arguments.manifest, label="--manifest")
        vendor = checked_absolute_path(arguments.vendor_directory, label="--vendor-directory")
        access = _access_arguments(arguments, request_path, job, model)
    except ContractError as exc:
        return _emit_configuration_error(writer, str(exc))

    if access is None:
        return _run(
            arguments, request_path, job, model, manifest_path, vendor,
            writer, engine, cancelled,
        )

    access_manifest, access_run_id, source_directory, allowed = access
    deferred = _DeferredTerminalWriter(writer)
    try:
        with acquire_file_access(
            access_manifest,
            run_id=str(access_run_id),
            allowed_paths=allowed,
        ):
            code = _run(
                arguments, request_path, job, model, manifest_path, vendor,
                deferred, engine, cancelled,
                access_run_id=access_run_id,
                access_source_directory=source_directory,
            )
    except AudioAccessError:
        return _emit_configuration_error(writer, "file access configuration failed")
    try:
        deferred.deliver()
    except OutputDeliveryError as exc:
        _diagnostic(str(exc))
        return 2
    return code


def run(declaration, payload, emit):
    from d_engine import EngineFault
    if (declaration["revision"] != payload["revision"]
            or declaration["repository"] != "stabilityai/stable-audio-3-optimized"
            or declaration["engine"]["config"]["profile"] != payload["profile"]
            or payload["profile"] not in ("sm-music", "sm-sfx", "medium")):
        raise ValueError("Incorrect music binding")
    writer = EventWriter(payload["runID"], emit)
    arguments = SimpleNamespace(
        request=payload["request"], job_directory=payload["job_directory"],
        model_directory=payload["model_directory"], profile=payload["profile"],
        manifest=payload["manifest"], vendor_directory=payload["vendor_directory"],
        access_manifest=payload.get("access_manifest"), access_run_id=payload.get("access_run_id"),
        access_source_directory=payload.get("access_source_directory"), inspect=False)
    cancellation = {"requested": False}

    def handle_signal(_signum: int, _frame: Any) -> None:
        cancellation["requested"] = True

    old_handlers: dict[int, Any] = {}
    for number in (signal.SIGINT, signal.SIGTERM):
        old_handlers[number] = signal.getsignal(number)
        signal.signal(number, handle_signal)
    try:
        def verified(request, manifest, *rest):
            actual = sorted((x.relative_path, x.size, x.sha256) for x in manifest.entries)
            expected = sorted((x["path"], x["size"], x["sha256"]) for x in declaration["files"])
            if actual != expected:
                raise ContractError("Audio manifest differs from declaration", "configuration")
            return run_inference(request, manifest, *rest)

        code = _execute(arguments, writer, verified, lambda: cancellation["requested"])
    finally:
        for number, old in old_handlers.items():
            signal.signal(number, old)
    terminal = writer.terminal or {}
    if code or terminal.get("type") != "result":
        raise EngineFault("execution", "Audio request failed: " + str(terminal.get("kind", "unknown")))
    return json.dumps(terminal, separators=(",", ":"), ensure_ascii=False, allow_nan=False)


def release():
    pass
