"""Offline preparation of the approved Wan 2.1 originals, without model execution.

One tensor per safetensors file bounds conversion temporaries. Original tensor names
are retained; backend-specific layout conversion is a separate, validated operation.
PyTorch is preparation-only, and restricted weights_only loading is mandatory.
"""
from __future__ import annotations

import argparse
import gc
import hashlib
import json
import os
from pathlib import Path
import resource
import stat
import time
import uuid
import pickle
import re
import signal
import shutil
import sys
from contextlib import contextmanager

REVISION = "37ec512624d61f7aa208f7ea8140a131f93afc9a"
FILES = {
    "text": ("models_t5_umt5-xxl-enc-bf16.pth", "7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d", 11361920418, "BF16"),
    "diffusion": ("diffusion_pytorch_model.safetensors", "96b6b242ca1c2f24e9d02cd6596066fab6d310e2d7538f33ae267cb18d957e8f", 5676070424, "BF16"),
    "vae": ("Wan2.1_VAE.pth", "38071ab59bd94681c686fa51d75a1968f64e470262043be31f7a094e442fd981", 507609880, "F32"),
}
TOKENIZER_FILES = {'special_tokens_map.json': ('7b8a9f5040adb67b5805abdfd42c1f8d0f3d0e711f10726580eb3789cd0ad61d', 6623), 'spiece.model': ('e3909a67b780650b35cf529ac782ad2b6b26e6d1f849d3fbb6a872905f452458', 4548313), 'tokenizer.json': ('6e197b4d3dbd71da14b4eb255f4fa91c9c1f2068b20a2de2472967ca3d22602b', 16837417), 'tokenizer_config.json': ('ed9a3a8b0faa71a70a32847e0435fe036e6e112d4df4edb7bb48a921e344dc05', 61728)}
PRODUCTION_FILES = FILES.copy()
PRODUCTION_COUNTS = {"text": 242, "diffusion": 825, "vae": 194}
_cancelled = False


def check_cancelled() -> None:
    if _cancelled:
        raise InterruptedError("Video preparation cancelled")


def prepared_dtype(role: str, key: str) -> str:
    preserve_fp32 = role == "diffusion" and (
        key.startswith(("time_embedding.", "time_projection.", "head."))
        or key.endswith(".modulation")
        or any(part.startswith("norm") for part in key.split(".")))
    return "F32" if preserve_fp32 or role == "vae" else "BF16"


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(4 * 1024 * 1024), b""):
            check_cancelled()
            h.update(block)
    check_cancelled()
    return h.hexdigest()


def checked_local(path: Path) -> Path:
    if not path.is_absolute() or ".." in path.parts or "\0" in str(path):
        raise ValueError("An unambiguous absolute local path is required")
    for parent in reversed((path, *path.parents)):
        if parent.exists() and parent.is_symlink():
            raise ValueError("Symbolic-link paths are not supported for preparation")
    return path


def identity(path: Path) -> tuple[int, ...]:
    value = path.lstat()
    if not stat.S_ISREG(value.st_mode):
        raise ValueError("Expected an ordinary model resource: " + str(path))
    return value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns, value.st_ctime_ns


def directory_identity(path: Path) -> tuple[int, ...]:
    value = path.lstat()
    if not stat.S_ISDIR(value.st_mode):
        raise ValueError("Expected an ordinary prepared directory: " + str(path))
    return value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns, value.st_ctime_ns


def exclusive_json(path: Path, value: dict) -> None:
    temporary = path.with_name("." + path.name + "." + uuid.uuid4().hex + ".partial")
    published = False
    try:
        with temporary.open("x", encoding="utf-8") as target:
            json.dump(value, target, ensure_ascii=False, indent=2, allow_nan=False)
            target.flush()
            os.fsync(target.fileno())
        if json.loads(temporary.read_text(encoding="utf-8")) != value:
            raise ValueError("Prepared manifest failed readback")
        check_cancelled()
        os.link(temporary, path)  # Atomic, exclusive publication in this private directory.
        published = True
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except OSError as error:
        if published:
            raise OSError(f"Verified manifest published at {path}, but final directory synchronization failed; published file preserved: {error}") from error
        raise
    finally:
        if temporary.exists():
            temporary.unlink()  # Only this invocation's private random temporary file.


class _OwnedPreparationFiles:
    """One invocation's descriptor-anchored outputs; no prefix-based deletion."""
    def __init__(self, root: Path):
        self.root = root
        self.parent = os.open(root.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.directories, self.files, self.handles = {}, {}, {}
        try:
            self.parent_node = self.node(os.fstat(self.parent))
            os.mkdir(root.name, 0o700, dir_fd=self.parent)
            fd = os.open(root.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=self.parent)
            self.handles[""] = fd
            self.directories[""] = self.node(os.fstat(fd))
        except BaseException:
            self.close()
            raise

    @staticmethod
    def node(value):
        return value.st_dev, value.st_ino

    @staticmethod
    def version(value):
        return value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns, value.st_ctime_ns

    def current(self):
        checked_local(self.root)
        return (directory_identity(self.root.parent)[:2] == self.parent_node and
                self.node(os.stat(self.root.name, dir_fd=self.parent, follow_symlinks=False)) == self.directories[""])

    def mkdir(self, relative: str) -> None:
        if relative not in (*FILES, "tokenizer") or not self.current():
            raise ValueError("Preparation destination changed")
        os.mkdir(relative, 0o700, dir_fd=self.handles[""])
        fd = os.open(relative, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=self.handles[""])
        self.handles[relative] = fd
        self.directories[relative] = self.node(os.fstat(fd))

    @contextmanager
    def file(self, relative: str):
        parts = Path(relative).parts
        if (len(parts) != 2 or parts[0] not in self.handles or
                parts[1] in (".", "..") or not self.current()):
            raise ValueError("Unexpected preparation output")
        parent = self.handles[parts[0]]
        fd = os.open(parts[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=parent)
        first = self.node(os.fstat(fd))
        try:
            yield fd
        finally:
            current = os.fstat(fd)
            expected = self.version(current)
            try:
                actual = os.stat(parts[1], dir_fd=parent, follow_symlinks=False)
                if (first == expected[:2] and current.st_nlink == 1 and
                        stat.S_ISREG(actual.st_mode) and self.version(actual) == expected):
                    self.files[relative] = expected
            except OSError:
                pass
            os.close(fd)

    def discard_incomplete(self) -> bool:
        try:
            if not self.current():
                return False
            root = self.handles[""]
            # Completion markers, unknown children and replaced directory nodes are
            # protected. The inventory is exactly what this invocation created.
            if set(os.listdir(root)) != set(self.directories) - {""}:
                return False
            for relative, fd in self.handles.items():
                if not relative:
                    continue
                actual = os.stat(relative, dir_fd=root, follow_symlinks=False)
                if not stat.S_ISDIR(actual.st_mode) or self.node(actual) != self.directories[relative]:
                    return False
                expected = {Path(p).name for p in self.files if Path(p).parent == Path(relative)}
                if set(os.listdir(fd)) != expected:
                    return False
            for relative, before in self.files.items():
                directory, name = Path(relative).parts
                actual = os.stat(name, dir_fd=self.handles[directory], follow_symlinks=False)
                if not stat.S_ISREG(actual.st_mode) or actual.st_nlink != 1 or self.version(actual) != before:
                    return False
            for relative, before in self.files.items():
                directory, name = Path(relative).parts
                actual = os.stat(name, dir_fd=self.handles[directory], follow_symlinks=False)
                if actual.st_nlink != 1 or self.version(actual) != before:
                    return False
                os.unlink(name, dir_fd=self.handles[directory])
            for relative, node in self.directories.items():
                if not relative:
                    continue
                if self.node(os.stat(relative, dir_fd=root, follow_symlinks=False)) != node:
                    return False
                os.rmdir(relative, dir_fd=root)  # Never recursive; unknown new children stop cleanup.
            if not self.current():
                return False
            os.rmdir(self.root.name, dir_fd=self.parent)
            os.fsync(self.parent)
            return True
        except (OSError, ValueError):
            return False

    def close(self):
        for fd in self.handles.values():
            os.close(fd)
        self.handles.clear()
        os.close(self.parent)


@contextmanager
def _owned_preparation(root: Path):
    owned = _OwnedPreparationFiles(root)
    try:
        yield owned
    except BaseException:
        owned.discard_incomplete()
        raise
    finally:
        owned.close()


def prepare(source: Path, destination: Path) -> dict:
    check_cancelled()
    source, destination = checked_local(source), checked_local(destination)
    if not source.is_dir() or not destination.parent.is_dir():
        raise ValueError("Source and destination parent directories must already exist")
    if source == destination or source in destination.parents or destination in source.parents:
        raise ValueError("Prepared output must be separate from originals")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError("Preparation never overwrites an existing destination")
    identities = {}
    for role, (name, expected, size, dtype) in FILES.items():
        check_cancelled()
        path = checked_local(source / name)
        before = identity(path)
        if before[2] != size or digest(path) != expected or identity(path) != before:
            raise ValueError("Original model size, SHA-256 or identity mismatch: " + name)
        identities[role] = before

    tokenizer_identities = {}
    for name, (expected, size) in TOKENIZER_FILES.items():
        path = checked_local(source / "google/umt5-xxl" / name)
        before = identity(path)
        if before[2] != size or digest(path) != expected or identity(path) != before:
            raise ValueError("Original tokenizer changed or differs from the fixed model: " + name)
        tokenizer_identities[name] = before

    # The final manifest is the boundary after which completed output is retained.
    with _owned_preparation(destination) as owned:
        import torch
        from safetensors import safe_open
        from safetensors.torch import save_file

        torch.set_num_threads(2)
        manifest = {"schemaVersion": 1, "repository": "Wan-AI/Wan2.1-T2V-1.3B",
                    "revision": REVISION, "preparation": "original-names-tensor-shards-v1",
                    "precision": {"text": "BF16", "diffusion": "BF16 with original FP32 time/head/modulation/norm tensors", "vae": "F32"},
                    "tensors": [], "originals": [], "complete": False}
        started = time.monotonic()
        for role, (name, expected, size, dtype) in FILES.items():
            check_cancelled()
            path = source / name
            if identity(path) != identities[role]:
                raise ValueError("Original changed during preparation: " + name)
            out_dir = destination / role
            owned.mkdir(role)
            state = None
            handle = None
            if path.suffix == ".pth":
                # Do not fall back to a full T5 copy or unrestricted unpickling.
                state = torch.load(path, map_location="cpu", weights_only=True, mmap=True)
                if not isinstance(state, dict):
                    raise ValueError("Checkpoint must contain a plain tensor state mapping")
                keys = sorted(state)
                get = state.__getitem__
            else:
                handle = safe_open(path, framework="pt", device="cpu")
                keys = sorted(handle.keys())
                get = handle.get_tensor
            for index, key in enumerate(keys):
                check_cancelled()
                value = get(key)
                if not isinstance(key, str) or not key or not isinstance(value, torch.Tensor) or not value.is_floating_point():
                    raise ValueError("Unexpected non-floating checkpoint tensor")
                if not bool(torch.isfinite(value).all()):
                    raise ValueError("Nonfinite original tensor: " + key)
                # Match the reference's full-precision time/head/modulation and
                # normalization paths without first rounding their original weights.
                tensor_dtype = prepared_dtype(role, key)
                target_dtype = torch.float32 if tensor_dtype == "F32" else torch.bfloat16
                converted = value.detach().to(dtype=target_dtype, device="cpu").contiguous()
                if not bool(torch.isfinite(converted).all()):
                    raise ValueError("Nonfinite prepared tensor after precision conversion: " + key)
                relative = f"{role}/{index:04d}.safetensors"
                output = destination / relative
                # Exclusive private destination and generated filenames; no caller path
                # or original model tensor name is used as a filesystem component.
                if output.exists() or output.is_symlink():
                    raise FileExistsError(str(output))
                with owned.file(relative) as descriptor:
                    save_file({key: converted}, "/dev/fd/" + str(descriptor))
                    os.fsync(descriptor)
                with safe_open(output, framework="pt", device="cpu") as saved:
                    restored = saved.get_tensor(key)
                    if restored.dtype != target_dtype or not torch.equal(restored, converted):
                        raise ValueError("Prepared tensor did not round-trip exactly: " + key)
                manifest["tensors"].append({"role": role, "name": key, "path": relative,
                                             "shape": list(converted.shape), "dtype": tensor_dtype,
                                             "size": output.stat().st_size, "sha256": digest(output)})
                del restored, converted, value
                gc.collect()
                check_cancelled()
            del get, state, handle
            gc.collect()
            if identity(path) != identities[role]:
                raise ValueError("Original changed while converting: " + name)
            manifest["originals"].append({"path": name, "size": size, "sha256": expected})
            print(json.dumps({"stage": "prepared", "component": role, "tensorCount": len(keys),
                              "peakRSSBytes": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss}), flush=True)

        owned.mkdir("tokenizer")
        for name, (expected, size) in TOKENIZER_FILES.items():
            check_cancelled()
            original = source / "google/umt5-xxl" / name
            target = destination / "tokenizer" / name
            if identity(original) != tokenizer_identities[name]: raise ValueError("Original tokenizer changed")
            with owned.file("tokenizer/" + name) as descriptor:
                with original.open("rb") as incoming, os.fdopen(os.dup(descriptor), "wb") as outgoing:
                    shutil.copyfileobj(incoming, outgoing, 1024 * 1024)
                    outgoing.flush(); os.fsync(outgoing.fileno())
            if digest(target) != expected or identity(original) != tokenizer_identities[name]:
                raise ValueError("Tokenizer changed while preparing")
            manifest["originals"].append({"path": "google/umt5-xxl/" + name, "size": size, "sha256": expected})

        # Validation binds verified bytes to file identities. Recheck those identities
        # and the complete inventory after the last output has been validated.
        output_identities, directory_identities = validate_output(
            destination, manifest, production=FILES == PRODUCTION_FILES)
        for role, (name, expected, size, _) in FILES.items():
            path = source / name
            if identity(path) != identities[role] or digest(path) != expected or identity(path) != identities[role]:
                raise ValueError("Original changed before publication: " + name)
        for relative, verified in output_identities.items():
            if identity(destination / relative) != verified:
                raise ValueError("Prepared tensor changed before publication: " + relative)
        verify_inventory(destination, output_identities, directory_identities)
        check_cancelled()
        manifest["complete"] = True
        manifest["seconds"] = time.monotonic() - started
        manifest["peakRSSBytes"] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        for role, (name, _, _, _) in FILES.items():
            if identity(source / name) != identities[role]:
                raise ValueError("Original changed before publication: " + name)
        for name, before in tokenizer_identities.items():
            if identity(source / "google/umt5-xxl" / name) != before: raise ValueError("Original tokenizer changed before publication")
        exclusive_json(destination / "D-VIDEO-PREPARED.json", manifest)
        return manifest


def verify_inventory(destination: Path, outputs: dict, directories: dict) -> None:
    for role in (*FILES, "tokenizer"):
        directory = destination / role
        if directory_identity(directory) != directories[role]:
            raise ValueError("Prepared directory changed before publication: " + role)
        actual = {f"{role}/{entry.name}" for entry in directory.iterdir()}
        if actual != {path for path in outputs if path.startswith(role + "/")}:
            raise ValueError("Prepared resource inventory contains missing or extra files")
    if directory_identity(destination) != directories["root"]:
        raise ValueError("Prepared destination changed before publication")
    if {entry.name for entry in destination.iterdir()} != set(FILES) | {"tokenizer"}:
        raise ValueError("Prepared destination contains unexpected resources")


def validate_output(destination: Path, manifest: dict, *, production: bool) -> tuple[dict, dict]:
    """Check every generated resource and the exact directory inventory before success."""
    from safetensors import safe_open
    import torch

    rows = manifest["tensors"]
    counts = {role: 0 for role in FILES}
    seen_names, expected_paths = set(), set()
    verified_outputs = {}
    for row in rows:
        check_cancelled()
        role, name, relative = row["role"], row["name"], row["path"]
        if (role not in counts or not isinstance(name, str)
                or not re.fullmatch(r"[A-Za-z0-9_.]+", name) or (role, name) in seen_names):
            raise ValueError("Invalid or duplicate prepared tensor")
        shape = row["shape"]
        if (not isinstance(shape, list) or not shape or len(shape) > 5
                or any(type(dimension) is not int or dimension <= 0 for dimension in shape)
                or type(row["size"]) is not int or row["size"] <= 0
                or not isinstance(row["sha256"], str)
                or not re.fullmatch(r"[0-9a-f]{64}", row["sha256"])):
            raise ValueError("Prepared tensor metadata differs from the runtime contract")
        if row["dtype"] != prepared_dtype(role, name):
            raise ValueError("Prepared tensor precision differs from the runtime contract")
        counts[role] += 1
        seen_names.add((role, name))
        expected_relative = f"{role}/{counts[role] - 1:04d}.safetensors"
        if not isinstance(relative, str) or relative != expected_relative or relative in expected_paths:
            raise ValueError("Prepared tensor resource inventory differs")
        expected_paths.add(relative)
        path = checked_local(destination / relative)
        before = identity(path)
        if before[2] != row["size"] or digest(path) != row["sha256"] or identity(path) != before:
            raise ValueError("Prepared tensor resource changed: " + relative)
        with safe_open(path, framework="pt", device="cpu") as saved:
            if list(saved.keys()) != [name]:
                raise ValueError("Prepared tensor keys differ: " + relative)
            tensor = saved.get_tensor(name)
            dtype = torch.float32 if row["dtype"] == "F32" else torch.bfloat16
            if list(tensor.shape) != shape or tensor.dtype != dtype or not bool(torch.isfinite(tensor).all()):
                raise ValueError("Prepared tensor shape, precision or values differ: " + relative)
        if identity(path) != before:
            raise ValueError("Prepared tensor changed while checking: " + relative)
        verified_outputs[relative] = before
    if any(count == 0 for count in counts.values()):
        raise ValueError("Prepared component has no tensors")
    if production and counts != PRODUCTION_COUNTS:
        raise ValueError("Production checkpoint tensor counts differ")
    for name, (expected, size) in TOKENIZER_FILES.items():
        relative = "tokenizer/" + name
        path = checked_local(destination / relative)
        before = identity(path)
        if before[2] != size or digest(path) != expected or identity(path) != before:
            raise ValueError("Prepared tokenizer differs from fixed model")
        verified_outputs[relative] = before
    directories = {"root": directory_identity(destination), "tokenizer": directory_identity(destination / "tokenizer")}
    directories.update({role: directory_identity(destination / role) for role in counts})
    verify_inventory(destination, verified_outputs, directories)
    return verified_outputs, directories


@contextmanager
def application_access(source: Path, destination: Path, manifest: Path | None, run_id: str | None):
    if (manifest is None) != (run_id is None):
        raise ValueError("Access manifest and run ID must be supplied together")
    if manifest is None:
        yield
        return
    import uuid as uuid_module
    if str(uuid_module.UUID(run_id)) != run_id:
        raise ValueError("Access run ID must be a canonical UUID")
    if not (Path(__file__).parent / "d_audio_access.py").is_file():
        sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Audio" / "Python"))
    from d_audio_access import acquire_file_access, AudioAccessError
    try:
        with acquire_file_access(manifest, run_id=run_id, allowed_paths=[source, destination.parent]):
            yield
    except AudioAccessError as error:
        raise ValueError("Video preparation file access failed: " + str(error)) from error


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--destination", type=Path, required=True)
    parser.add_argument("--access-manifest", type=Path)
    parser.add_argument("--access-run-id")
    args = parser.parse_args()
    def cancel(signum, frame):
        global _cancelled
        _cancelled = True
    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    try:
        with application_access(args.source, args.destination, args.access_manifest, args.access_run_id):
            result = prepare(args.source, args.destination)
        print(json.dumps({"complete": True, "tensorCount": len(result["tensors"]),
                          "peakRSSBytes": result["peakRSSBytes"]}), flush=True)
        return 0
    except (OSError, ValueError, RuntimeError, pickle.UnpicklingError) as error:
        print("Video model preparation failed: " + str(error), file=sys.stderr, flush=True)
        return 130 if isinstance(error, InterruptedError) else 1


if __name__ == "__main__":
    raise SystemExit(main())
