#!/usr/bin/env python3
"""Explicit, offline preparation. The model library owns destination publication."""
from __future__ import annotations
import argparse
import hashlib
import json
from contextlib import nullcontext
import os
from pathlib import Path
import shutil
import signal
import tempfile
from uuid import UUID
from d_audio_access import acquire_file_access
from d_audio_contract import checked_absolute_path
from d_audio_ace_contract import (MAX_MANIFEST_BYTES, load_json, validate_manifest,
    capture_verified_record, verify_manifest_files, verify_source_files, ACEContractError)
from d_ace_ssd import prepare_decoder, PreparedDecoder, CONVERTER, identity, check_cancel


def prepare(source: Path, destination: Path, manifest_path: Path, vendor: Path, cancelled, reuse_root: Path | None = None) -> None:
    if destination.exists() or destination.is_symlink():
        raise ACEContractError("Preparation never replaces existing files", "configuration")
    if source == destination or source in destination.parents or destination in source.parents:
        raise ACEContractError("Preparation staging must be separate from model files", "configuration")
    manifest = validate_manifest(load_json(manifest_path, MAX_MANIFEST_BYTES))
    record = capture_verified_record(manifest, manifest_path, source, vendor)
    verify_manifest_files(manifest, source)
    verify_source_files(manifest, vendor)
    record.check(manifest, manifest_path=manifest_path, model=source, vendor=vendor)
    private = Path(tempfile.mkdtemp(prefix=".ace-convert-", dir=destination.parent))
    try:
        files = [item for item in manifest["files"] if item["path"].startswith("checkpoints/acestep-v15-xl-sft/")]
        source_record = {"converter": CONVERTER, "files": files}
        fingerprint = hashlib.sha256(json.dumps(source_record, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        reuse = reuse_root / fingerprint if reuse_root else None
        if reuse is not None and reuse.exists():
            verified = PreparedDecoder(reuse, source_record, cancelled)
            prepared = private / "reused"
            prepared.mkdir()
            names = sorted(verified.identities) + ["manifest.json"]
            for name in names:
                check_cancel(cancelled)
                original = reuse / name
                before = identity(original)
                fd = os.open(original, os.O_RDONLY | os.O_NOFOLLOW)
                with os.fdopen(fd, "rb") as incoming, (prepared / name).open("xb") as output:
                    if identity(original) != before:
                        raise ACEContractError("Reusable preparation changed", "configuration")
                    while chunk := incoming.read(8 * 1024 * 1024):
                        check_cancel(cancelled)
                        output.write(chunk)
                    output.flush()
                    os.fsync(output.fileno())
                if identity(original) != before:
                    raise ACEContractError("Reusable preparation changed", "configuration")
            PreparedDecoder(prepared, source_record, cancelled)
            record.check(manifest, manifest_path=manifest_path, model=source, vendor=vendor)
        else:
            prepared = prepare_decoder(source / "checkpoints/acestep-v15-xl-sft", private, files, cancelled,
                lambda done, total: None,
                verify_sources=lambda: record.check(manifest, manifest_path=manifest_path, model=source, vendor=vendor))
        if cancelled():
            raise InterruptedError("Cancelled before prepared files were returned")
        # Same parent volume and absent destination; library journal publishes later.
        if destination.exists() or destination.is_symlink():
            raise ACEContractError("Preparation destination appeared", "configuration")
        os.rename(prepared, destination)
        fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        shutil.rmtree(private)  # Exclusively created by this invocation, child fully synchronous.


def main() -> None:
    parser = argparse.ArgumentParser()
    for name in ("source", "destination", "manifest", "vendor"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--reuse-root")
    parser.add_argument("--access-manifest")
    parser.add_argument("--access-run-id")
    args = parser.parse_args()
    source, destination, manifest, vendor = [checked_absolute_path(getattr(args, name), label=name)
        for name in ("source", "destination", "manifest", "vendor")]
    reuse = checked_absolute_path(args.reuse_root, label="reusable preparation") if args.reuse_root else None
    stopped = False
    def stop(*_):
        nonlocal stopped
        stopped = True
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, stop)
    if bool(args.access_manifest) != bool(args.access_run_id):
        raise ACEContractError("Access manifest and request identity must be paired", "configuration")
    access = acquire_file_access(Path(args.access_manifest), run_id=str(UUID(args.access_run_id)),
        allowed_paths=(source, destination.parent, vendor) + ((reuse,) if reuse else ())) if args.access_manifest else nullcontext()
    with access:
        prepare(source, destination, manifest, vendor, lambda: stopped, reuse)


if __name__ == "__main__":
    main()
