"""Preparation tests use synthetic CPU tensors, never downloaded model weights."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import torch
from safetensors.torch import load_file, save_file

SCRIPT = Path(__file__).resolve().parents[1] / "Python/d_video_prepare.py"
spec = importlib.util.spec_from_file_location("d_video_prepare", SCRIPT)
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class _UnsafePayload:
    def __init__(self, path):
        self.path = str(path)

    def __reduce__(self):
        return os.mkdir, (self.path,)


class PreparationTests(unittest.TestCase):
    def setUp(self):
        root = Path(os.environ["D_TEST_TEMP_DIR"])
        self.temporary = tempfile.TemporaryDirectory(prefix="video-prepare-", dir=root)
        self.root = Path(self.temporary.name)
        self.source = self.root / "原始 权重 🎞️"
        self.source.mkdir()
        torch.set_num_threads(2)
        self.values = {"text": {"token_embedding.weight": torch.tensor([[1.125]], dtype=torch.bfloat16)},
                       "diffusion": {"blocks.0.self_attn.q.weight": torch.tensor([[1.234567]], dtype=torch.float32),
                                     "time_embedding.0.weight": torch.tensor([[1.234567]], dtype=torch.float32),
                                     "head.head.weight": torch.tensor([[1.234567]], dtype=torch.float32),
                                     "blocks.0.modulation": torch.tensor([[1.234567]], dtype=torch.float32),
                                     "blocks.0.self_attn.norm_q.weight": torch.tensor([[1.234567]], dtype=torch.float32)},
                       "vae": {"decoder.conv1.weight": torch.tensor([[[[[0.1234567]]]]], dtype=torch.float32)}}
        self.old_files = prepare.FILES
        files = {}
        for role, values in self.values.items():
            name, _, _, dtype = self.old_files[role]
            path = self.source / name
            if role == "diffusion":
                save_file(values, path)
            else:
                torch.save(values, path)
            files[role] = name, prepare.digest(path), path.stat().st_size, dtype
        prepare.FILES = files  # Explicit test fixture: production registry is unchanged on disk.
        self.old_tokenizers = prepare.TOKENIZER_FILES
        tokenizer = self.source / "google/umt5-xxl"
        tokenizer.mkdir(parents=True)
        tokenizers = {}
        for name in self.old_tokenizers:
            path = tokenizer / name
            path.write_bytes(("controlled tokenizer fixture: " + name).encode())
            tokenizers[name] = prepare.digest(path), path.stat().st_size
        prepare.TOKENIZER_FILES = tokenizers
        self.originals = {str(p.relative_to(self.source)): prepare.digest(p) for p in self.source.rglob("*") if p.is_file()}

    def tearDown(self):
        prepare.FILES = self.old_files
        prepare.TOKENIZER_FILES = self.old_tokenizers
        self.temporary.cleanup()

    def assertOriginalsUnchanged(self):
        self.assertEqual({str(p.relative_to(self.source)): prepare.digest(p) for p in self.source.rglob("*") if p.is_file()}, self.originals)

    def testOwnedPartialOutputsAreRemovedOnCancellation(self):
        destination = self.root / "cancelled-owned"
        with self.assertRaises(InterruptedError):
            with prepare._owned_preparation(destination) as owned:
                owned.mkdir("text")
                with owned.file("text/0000.safetensors") as fd:
                    os.write(fd, b"incomplete-owned-output")
                raise InterruptedError("fixture cancellation")
        self.assertFalse(destination.exists())
        self.assertOriginalsUnchanged()

    def testUnknownAndChangedOutputAreNeverDeleted(self):
        for kind in ("neighbor", "replacement", "changed", "complete"):
            destination = self.root / ("retain-" + kind)
            with self.assertRaises(InterruptedError):
                with prepare._owned_preparation(destination) as owned:
                    owned.mkdir("text")
                    target = destination / "text/0000.safetensors"
                    with owned.file("text/0000.safetensors") as fd:
                        os.write(fd, b"owned")
                    if kind == "neighbor":
                        (destination / "personal.txt").write_text("keep")
                    elif kind == "replacement":
                        target.unlink(); target.write_text("replacement")
                    elif kind == "changed":
                        target.write_text("changed")
                    else:
                        (destination / "D-VIDEO-PREPARED.json").write_text('{"complete":true}')
                    raise InterruptedError("fixture cancellation")
            self.assertTrue(destination.exists())
            self.assertTrue(target.exists())
        self.assertOriginalsUnchanged()

    def testRealConversionFailureCleansOnlyItsIncompleteStage(self):
        destination = self.root / "failed-real-conversion"
        original = prepare.validate_output
        with mock.patch.object(prepare, "validate_output", side_effect=ValueError("fixture failure before complete marker")):
            with self.assertRaisesRegex(ValueError, "fixture failure"):
                prepare.prepare(self.source, destination)
        self.assertFalse(destination.exists())
        self.assertOriginalsUnchanged()

    def testExactShardsAndMixedPrecisionWithoutOriginalModification(self):
        destination = self.root / "转换结果 🎬"
        record = prepare.prepare(self.source, destination)
        self.assertTrue(record["complete"])
        self.assertEqual(len(record["tensors"]), 7)
        self.assertEqual(json.loads((destination / "D-VIDEO-PREPARED.json").read_text()), record)
        for item in record["tensors"]:
            value = load_file(destination / item["path"])[item["name"]]
            original = self.values[item["role"]][item["name"]]
            expected_dtype = torch.bfloat16 if item["role"] == "text" or item["name"] == "blocks.0.self_attn.q.weight" else torch.float32
            self.assertEqual(value.dtype, expected_dtype)
            self.assertTrue(torch.equal(value, original.to(expected_dtype)))
            self.assertEqual(prepare.digest(destination / item["path"]), item["sha256"])
        self.assertOriginalsUnchanged()

    def testExistingDestinationAndSymlinksDoNotOverwrite(self):
        destination = self.root / "existing"
        destination.mkdir()
        sentinel = destination / "work.txt"
        sentinel.write_text("keep")
        with self.assertRaises(FileExistsError):
            prepare.prepare(self.source, destination)
        link = self.root / "source-link"
        link.symlink_to(self.source, target_is_directory=True)
        with self.assertRaises(ValueError):
            prepare.prepare(link, self.root / "unused")
        self.assertFalse((self.root / "unused").exists())
        self.assertEqual(sentinel.read_text(), "keep")
        self.assertOriginalsUnchanged()

    def testCorruptSourceIsRejectedBeforeCreatingDestination(self):
        name, expected, size, dtype = prepare.FILES["vae"]
        prepare.FILES["vae"] = name, "0" * 64, size, dtype
        with self.assertRaisesRegex(ValueError, "mismatch"):
            prepare.prepare(self.source, self.root / "not-created")
        self.assertFalse((self.root / "not-created").exists())
        self.assertOriginalsUnchanged()

    def testNonfiniteWeightsNeverCreateCompleteManifest(self):
        name, _, _, dtype = prepare.FILES["text"]
        path = self.source / name
        torch.save({"token_embedding.weight": torch.tensor([[float("nan")]])}, path)
        prepare.FILES["text"] = name, prepare.digest(path), path.stat().st_size, dtype
        with self.assertRaisesRegex(ValueError, "Nonfinite"):
            prepare.prepare(self.source, self.root / "incomplete")
        self.assertFalse((self.root / "incomplete/D-VIDEO-PREPARED.json").exists())

    def testFiniteFloat32OverflowToBFloat16IsRejected(self):
        name, _, _, dtype = prepare.FILES["diffusion"]
        path = self.source / name
        save_file({"blocks.0.self_attn.q.weight": torch.tensor([[torch.finfo(torch.float32).max]])}, path)
        prepare.FILES["diffusion"] = name, prepare.digest(path), path.stat().st_size, dtype
        with self.assertRaisesRegex(ValueError, "[Nn]onfinite"):
            prepare.prepare(self.source, self.root / "overflow")
        self.assertFalse((self.root / "overflow/D-VIDEO-PREPARED.json").exists())

    def testManifestSyncFailureDoesNotLeaveSuccessMarker(self):
        destination = self.root / "D-VIDEO-PREPARED.json"
        with mock.patch.object(prepare.os, "fsync", side_effect=OSError("controlled fsync failure")):
            with self.assertRaises(OSError):
                prepare.exclusive_json(destination, {"complete": True})
        self.assertFalse(destination.exists())

    def testRestrictedCheckpointLoadingDoesNotExecutePayload(self):
        name, _, _, dtype = prepare.FILES["text"]
        path = self.source / name
        sentinel = self.root / "must-not-be-created"
        torch.save({"payload": _UnsafePayload(sentinel)}, path)
        prepare.FILES["text"] = name, prepare.digest(path), path.stat().st_size, dtype
        with self.assertRaises(prepare.pickle.UnpicklingError):
            prepare.prepare(self.source, self.root / "rejected-checkpoint")
        self.assertFalse(sentinel.exists())
        self.assertFalse((self.root / "rejected-checkpoint/D-VIDEO-PREPARED.json").exists())

    def testDestinationInsideOriginalsAndRelativePathsAreRejected(self):
        for src, dest in [(self.source, self.source / "nested"),
                          (self.source, self.root.parent), (Path("relative"), self.root / "new")]:
            with self.assertRaises((ValueError, FileExistsError)):
                prepare.prepare(src, dest)
        self.assertOriginalsUnchanged()

    def testPrecancelDoesNotCreateDestination(self):
        prepare._cancelled = True
        try:
            with self.assertRaises(InterruptedError):
                prepare.prepare(self.source, self.root / "cancelled")
        finally:
            prepare._cancelled = False
        self.assertFalse((self.root / "cancelled").exists())
        self.assertOriginalsUnchanged()

    def testEarlierOriginalMutationPreventsCompletion(self):
        destination = self.root / "changed-original"
        original_print = print

        def mutate_after_text(*args, **kwargs):
            if args and '"component": "text"' in args[0]:
                name = prepare.FILES["text"][0]
                torch.save({"token_embedding.weight": torch.tensor([[2.0]])}, self.source / name)
            return original_print(*args, **kwargs)

        with mock.patch.object(prepare, "print", mutate_after_text, create=True):
            with self.assertRaisesRegex(ValueError, "Original changed"):
                prepare.prepare(self.source, destination)
        self.assertFalse((destination / "D-VIDEO-PREPARED.json").exists())

    def testTamperedEarlierShardPreventsCompletion(self):
        destination = self.root / "tampered-output"
        original_print = print

        def tamper_after_text(*args, **kwargs):
            if args and '"component": "text"' in args[0]:
                shard = destination / "text/0000.safetensors"
                with shard.open("ab") as output:
                    output.write(b"tampered")
            return original_print(*args, **kwargs)

        with mock.patch.object(prepare, "print", tamper_after_text, create=True):
            with self.assertRaisesRegex(ValueError, "resource changed"):
                prepare.prepare(self.source, destination)
        self.assertFalse((destination / "D-VIDEO-PREPARED.json").exists())
        self.assertOriginalsUnchanged()

    def testEarlierOriginalMutatedDuringLaterOutputValidation(self):
        destination = self.root / "late-source"
        later = destination / "vae/0000.safetensors"
        original_digest = prepare.digest
        original_validate = prepare.validate_output
        validating = False
        changed = False

        def validate(*args, **kwargs):
            nonlocal validating
            validating = True
            return original_validate(*args, **kwargs)

        def mutate_while_validating(path):
            nonlocal changed
            if validating and path == later and not changed:
                changed = True
                name = prepare.FILES["text"][0]
                torch.save({"token_embedding.weight": torch.tensor([[3.0]])}, self.source / name)
            return original_digest(path)

        with mock.patch.object(prepare, "digest", mutate_while_validating), \
                mock.patch.object(prepare, "validate_output", validate):
            with self.assertRaisesRegex(ValueError, "Original changed before publication"):
                prepare.prepare(self.source, destination)
        self.assertTrue(changed)
        self.assertFalse((destination / "D-VIDEO-PREPARED.json").exists())

    def testEarlierOutputMutatedDuringLaterOutputValidation(self):
        destination = self.root / "late-output"
        earlier = destination / "text/0000.safetensors"
        later = destination / "vae/0000.safetensors"
        original_digest = prepare.digest
        original_validate = prepare.validate_output
        validating = False
        changed = False

        def validate(*args, **kwargs):
            nonlocal validating
            validating = True
            return original_validate(*args, **kwargs)

        def mutate_while_validating(path):
            nonlocal changed
            if validating and path == later and not changed:
                changed = True
                with earlier.open("ab") as output:
                    output.write(b"late mutation")
            return original_digest(path)

        with mock.patch.object(prepare, "digest", mutate_while_validating), \
                mock.patch.object(prepare, "validate_output", validate):
            with self.assertRaisesRegex(ValueError, "Prepared tensor changed before publication"):
                prepare.prepare(self.source, destination)
        self.assertTrue(changed)
        self.assertFalse((destination / "D-VIDEO-PREPARED.json").exists())
        self.assertOriginalsUnchanged()

    def testEarlierOriginalMutatedDuringFinalLaterOriginalHash(self):
        destination = self.root / "late-final-original"
        earlier = self.source / prepare.FILES["text"][0]
        later = self.source / prepare.FILES["vae"][0]
        original_digest = prepare.digest
        original_validate = prepare.validate_output
        validated = False
        changed = False

        def validate(*args, **kwargs):
            nonlocal validated
            result = original_validate(*args, **kwargs)
            validated = True
            return result

        def mutate_during_final_hash(path):
            nonlocal changed
            if validated and path == later and not changed:
                changed = True
                with earlier.open("ab") as source:
                    source.write(b"late mutation")
            return original_digest(path)

        with mock.patch.object(prepare, "digest", mutate_during_final_hash), \
                mock.patch.object(prepare, "validate_output", validate):
            with self.assertRaisesRegex(ValueError, "Original changed before publication"):
                prepare.prepare(self.source, destination)
        self.assertTrue(changed)
        self.assertFalse((destination / "D-VIDEO-PREPARED.json").exists())

    def testProductionCountGateIsSeparateFromSyntheticFixture(self):
        destination = self.root / "synthetic-counts"
        record = prepare.prepare(self.source, destination)
        self.assertEqual(len(record["tensors"]), 7)
        with self.assertRaisesRegex(ValueError, "Production checkpoint tensor counts differ"):
            prepare.validate_output(destination, record, production=True)


if __name__ == "__main__":
    unittest.main()
