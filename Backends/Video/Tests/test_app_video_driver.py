"""CPU-only simulated App driver contract checks. No model or GPU imports."""

from __future__ import annotations

from contextlib import contextmanager, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tempfile
import textwrap
import types
import unittest
from unittest import mock
import uuid
import zlib


ADAPTERS = Path(__file__).resolve().parents[1] / "Adapters"
sys.path.insert(0, str(ADAPTERS))
sys.path.insert(0, str(ADAPTERS.parents[2] / "Engines/mlx.video.external/Python"))
import app_video_driver as driver


class AppVideoDriverTests(unittest.TestCase):
    def setUp(self):
        evidence_tmp = Path(os.environ["TMPDIR"])
        self.fixture = tempfile.TemporaryDirectory(prefix="app-driver-", dir=evidence_tmp)
        self.addCleanup(self.fixture.cleanup)
        self.root = Path(self.fixture.name)
        self.pack = self.root / "pack"
        self.pack.mkdir()
        (self.pack / "model").mkdir()
        (self.pack / "text_encoder").mkdir()
        self.task = self.root / "task"
        self.task.mkdir()
        (self.task / "tmp").mkdir()
        (self.task / "cache").mkdir()
        self.tools = self.root / "tools"
        self.tools.mkdir()
        self.engine_dir = self.root / "engine"
        self.engine_dir.mkdir()
        self.previous_tmpdir = os.environ.get("TMPDIR")
        self.previous_tempdir = tempfile.tempdir
        self.previous_offline = {name: os.environ.get(name) for name in
                                 ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "LTX2_GEMMA_MAX_LENGTH")}
        os.environ["TMPDIR"] = str(self.task / "tmp")
        os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", LTX2_GEMMA_MAX_LENGTH="1024")
        self.addCleanup(self._restore_env)
        self.h3_engine = self._program("engine/h3", '''
            #!/usr/bin/env python3
            import json, os, pathlib, sys
            args = dict(item[2:].split('=',1) for item in sys.argv[1:] if item.startswith('--') and '=' in item)
            print('step 99 99\\ndecoding', file=sys.stderr)
            if 'D_VIDEO_PROGRESS_FD' in os.environ:
                fd = int(os.environ['D_VIDEO_PROGRESS_FD'])
                assert os.path.samestat(os.fstat(fd), os.lstat('progress.v1'))
                os.write(fd, b'step 1 2\\n')
                assert pathlib.Path('progress.v1').read_bytes() == b'step 1 2\\n'
                os.write(fd, b'step 2 2\\n')
                os.write(fd, b'decoding\\n')
            pathlib.Path(args['output']).write_bytes(bytes(32 * 32 * 22 * 3))
            pathlib.Path('audio.pcm').write_bytes(bytes(29600 * 8))
            pathlib.Path('engine-observation.json').write_text(json.dumps({
                'pgid':os.getpgid(0),'parent_pgid':os.getpgid(os.getppid()),
                'seed':args['seed'],'tmpdir':os.environ['TMPDIR'], 'argv':sys.argv[1:],
                'h3':{key:value for key,value in os.environ.items() if key.startswith('H3_')}}))
            print('plain H3 diagnostic, not NDJSON')
        ''')
        self.shader = self.engine_dir / "h3.metal"
        self.shader.write_bytes(b"SIMULATED H3 shader")
        self.run_id = str(uuid.uuid4())
        self.profile = driver.H3
        self.request = self._request(self.profile)
        self._write_wire()

    def _restore_env(self):
        if self.previous_tmpdir is None:
            os.environ.pop("TMPDIR", None)
        else:
            os.environ["TMPDIR"] = self.previous_tmpdir
        for name, value in self.previous_offline.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value
        tempfile.tempdir = self.previous_tempdir

    def _program(self, relative, source):
        path = self.root / relative
        path.write_text(textwrap.dedent(source).lstrip(), encoding="utf-8")
        path.chmod(0o700)
        return path

    def _request(self, profile):
        return {"schema_version": 1, "profile": profile, "prompt": "-a prompt without truncation",
                "negative_prompt": "", "width": 32, "height": 32,
                "frames": 22 if profile == driver.H3 else 9, "steps": 2, "fps": 24.0,
                "seed": 2**53 + 17 if profile == driver.H3 else 123,
                "stream_weights": True, "cfg_scale": 1.0, "stg_scale": 0.0}

    def _write_wire(self, *, manifest_profile=None):
        identity = manifest_profile or self.profile
        model_revision, text_revision = driver.REVISIONS[identity]
        manifest = {"schemaVersion": 1, "profile": identity, "modelRevision": model_revision}
        if text_revision is not None:
            manifest["textEncoderRevision"] = text_revision
        raw_manifest = json.dumps(manifest, sort_keys=True).encode()
        (self.pack / driver.MANIFEST_NAME).write_bytes(raw_manifest)
        wire = {"schema_version": 1, "run_id": self.run_id,
                "manifest_sha256": hashlib.sha256(raw_manifest).hexdigest(), "request": self.request}
        raw = json.dumps(wire, sort_keys=True).encode()
        (self.task / "request.json").write_bytes(raw)
        self.digest = hashlib.sha256(raw).hexdigest()

    def _args(self, *, h3=True):
        return types.SimpleNamespace(request=str(self.task / "request.json"), pack=str(self.pack),
            h3_engine=str(self.h3_engine) if h3 else None,
            h3_shader=str(self.shader) if h3 else None,
            access_manifest=None, access_run_id=None, engine_timeout_seconds=7200,
            request_digest=self.digest, expected_profile=self.profile)

    def test_explicit_h3_budget_reaches_child_without_two_hour_clamp(self):
        args = self._args()
        args.engine_timeout_seconds = 43_200
        admission, shader = self._h3_patches()
        with admission, shader, mock.patch.object(driver, "_run_child", wraps=driver._run_child) as child:
            self.assertEqual(driver._execute_packet(args), 0)
        engine_calls = [call for call in child.call_args_list if call.args[1] == "engine"]
        self.assertEqual(len(engine_calls), 1)
        self.assertEqual(engine_calls[0].args[2], 43_200)

    def test_invalid_budget_is_rejected_before_execution(self):
        for value in (0, -1, float("nan"), float("inf"), True, "43200"):
            with self.subTest(value=value), mock.patch.object(driver, "_execute") as execute:
                args = self._args()
                args.engine_timeout_seconds = value
                self.assertEqual(driver._execute_packet(args), 2)
                execute.assert_not_called()

    def _h3_patches(self):
        import h3_admission, h3_job
        return (mock.patch.object(h3_admission, "admit_h3_fl2va", return_value={"simulated": True}),
                mock.patch.object(h3_job, "SHADER_SHA256", hashlib.sha256(self.shader.read_bytes()).hexdigest()))

    def _ltx_raw(self):
        (self.task / "frames.rgb").write_bytes(bytes(32 * 32 * 9 * 3))
        (self.task / "audio.pcm").write_bytes(bytes(18000 * 4))

    def _result(self):
        return json.loads((self.task / "result.json").read_text())

    def _frame(self, role, *, name=None):
        def chunk(kind, value):
            return struct.pack(">I", len(value)) + kind + value + struct.pack(">I", zlib.crc32(kind + value))
        png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
               + chunk(b"IDAT", zlib.compress(b"\0\xff\0\0\xff")) + chunk(b"IEND", b""))
        path = self.task / (name or role + "-frame.png")
        path.write_bytes(png)
        h3 = self.profile == driver.H3
        prepared = bytes(32 * 32 * 3) if h3 else png
        (self.task / (role + "-prepared." + ("rgb" if h3 else "png"))).write_bytes(prepared)
        value = {"file": role + "-frame.png", "width": 1, "height": 1,
                 "prepared_sha256": hashlib.sha256(prepared).hexdigest(),
                 "byte_count": len(png), "content_sha256": hashlib.sha256(png).hexdigest()}
        self.request[role + "_frame"] = value
        self._write_wire()
        return path, value

    def test_h3_both_private_frames_reach_actual_child_and_record(self):
        first, first_value = self._frame("first")
        last, last_value = self._frame("last")
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 0)
        observed = json.loads((self.task / "engine-observation.json").read_text())
        self.assertIn(f"--first-frame={self.task / 'first-prepared.rgb'}", observed["argv"])
        self.assertIn(f"--last-frame={self.task / 'last-prepared.rgb'}", observed["argv"])
        self.assertIn("--ssd-streaming", observed["argv"])
        self.assertEqual(self._result()["frame_conditions"], {
            "first_frame_sha256": first_value["content_sha256"],
            "first_prepared_frame_sha256": first_value["prepared_sha256"],
            "last_prepared_frame_sha256": last_value["prepared_sha256"],
            "last_frame_sha256": last_value["content_sha256"]})

    def test_ltx_first_private_frame_reaches_actual_cli_and_last_is_rejected(self):
        import ltx_admission, ltx_job
        self.profile = driver.LTX_FULL
        self.request = self._request(self.profile)
        first, value = self._frame("first")
        called = []
        module = types.ModuleType("ltx_pipelines_mlx")
        cli = types.ModuleType("ltx_pipelines_mlx.cli")
        def main(*, progress):
            called.extend(sys.argv)
            progress.step(1, 2)
            self.assertEqual((self.task / "progress.v1").read_bytes(), b"step 1 2\n")
            print("D_LTX_GEMMA4_", end="")
            print("FIRST_BLOCK_EVALUATED", flush=True)
            self.assertIn("D_LTX_GEMMA4_FIRST_BLOCK_EVALUATED\n",
                          (self.task / "engine.stdout").read_text())
            self._ltx_raw()
            return 0
        cli.main = main
        with mock.patch.dict(sys.modules, {"ltx_pipelines_mlx": module, "ltx_pipelines_mlx.cli": cli}), \
             mock.patch.object(ltx_admission, "admit_ltx23", return_value={"simulated": True}), \
             mock.patch.object(ltx_job, "_confirm_tokenizer_patch", return_value="simulated patch"):
            self.assertEqual(driver._execute_packet(self._args(h3=False)), 0)
        index = called.index("--image")
        self.assertEqual(called[index:index + 5], ["--image", str(self.task / "first-prepared.png"), "0", "1.0", "0"])
        self.assertEqual(self._result()["frame_conditions"], {"first_prepared_frame_sha256": value["prepared_sha256"], "first_frame_sha256": value["content_sha256"]})
        # Even successful raw output cannot synthesize missing events.
        self.assertEqual((self.task / "progress.v1").read_bytes(), b"step 1 2\n")

    def test_progress_rejects_repeats_gaps_wrong_total_and_early_decode(self):
        path = self.task / "progress.v1"
        with driver._progress_file(self.task, 2) as fd:
            progress = driver._LTXProgress(fd, 2)
            for pair in ((0, 2), (True, 2), (2, 2), (1, 3), (1, 2.0)):
                progress.step(*pair)
            progress.decoding()
            self.assertEqual(path.read_bytes(), b"")
            progress.step(1, 2)
            progress.step(1, 2)
            progress.decoding()
            progress.step(2, 2)
            progress.step(3, 2)
            progress.decoding()
            progress.decoding()
        self.assertEqual(path.read_bytes(), b"step 1 2\nstep 2 2\ndecoding\n")

    def test_ltx_progress_not_limited_to_h3_step_range(self):
        with driver._progress_file(self.task, 5000) as fd:
            self.assertIsNotNone(fd)
            progress = driver._LTXProgress(fd, 5000)
            for step in range(1, 5001):
                progress.step(step, 5000)
            progress.decoding()
        records = (self.task / "progress.v1").read_text().splitlines()
        self.assertEqual(len(records), 5001)
        self.assertEqual(records[-2:], ["step 5000 5000", "decoding"])

    def test_progress_bounded_and_write_failure_disables_further_writes(self):
        with driver._progress_file(self.task, driver.MAX_PROGRESS_STEPS + 1) as fd:
            self.assertIsNone(fd)
        path = self.task / "progress.v1"
        self.assertFalse(path.exists())
        with driver._progress_file(self.task, 2) as fd:
            for fault in (3, OSError("full")):
                with mock.patch.object(os, "write", side_effect=[fault]) as write:
                    progress = driver._LTXProgress(fd, 2)
                    progress.step(1, 2)
                    progress.step(2, 2)
                    progress.decoding()
                    write.assert_called_once_with(fd, b"step 1 2\n")
        self.assertEqual(path.read_bytes(), b"")

    def test_existing_progress_file_or_fifo_never_opened_for_output(self):
        path = self.task / "progress.v1"
        path.write_bytes(b"owned")
        with driver._progress_file(self.task, 2) as fd:
            self.assertIsNone(fd)
        self.assertEqual(path.read_bytes(), b"owned")
        path.unlink()
        os.mkfifo(path)
        with driver._progress_file(self.task, 2) as fd:
            self.assertIsNone(fd)
        self.assertTrue(stat.S_ISFIFO(path.lstat().st_mode))

    def test_h3_progress_collision_drops_ambient_fd_and_preserves_candidate(self):
        path = self.task / "progress.v1"
        target = self.root / "owned"
        target.write_bytes(b"original")
        path.symlink_to(target)
        admission, shader = self._h3_patches()
        with admission, shader, mock.patch.dict(os.environ, {"D_VIDEO_PROGRESS_FD": "1"}):
            self.assertEqual(driver._execute_packet(self._args()), 0)
        self.assertIn("video_sha256", self._result())
        self.assertTrue(path.is_symlink())
        self.assertEqual(target.read_bytes(), b"original")

    def test_ltx_log_is_bounded_but_does_not_truncate_forwarded_output(self):
        output, log = io.StringIO(), io.BytesIO()
        with mock.patch.object(driver, "MAX_LOG", 17):
            tee = driver._LTXLog(output, log)
            self.assertEqual(tee.write("音符" * 20), 40)
            self.assertEqual(tee.write("end\n"), 4)
            tee.flush()
        self.assertEqual(output.getvalue(), "音符" * 20 + "end\n")
        self.assertEqual(len(log.getvalue()), 17)

    def test_bad_or_symlinked_private_frame_is_rejected_before_engine(self):
        first, value = self._frame("first")
        correct_digest = value["content_sha256"]
        self.request["first_frame"]["content_sha256"] = "0" * 64
        self._write_wire()
        with mock.patch.object(driver, "_execute") as execute:
            self.assertEqual(driver._execute_packet(self._args()), 2)
            execute.assert_not_called()
        (self.task / "result.json").unlink()
        self.request["first_frame"]["content_sha256"] = correct_digest
        self._write_wire()
        original = self.task / "held.png"
        first.rename(original)
        first.symlink_to(original)
        with mock.patch.object(driver, "_execute") as execute:
            self.assertEqual(driver._execute_packet(self._args()), 2)
            execute.assert_not_called()

    def test_private_frame_replacement_after_child_fails_terminal(self):
        first, _ = self._frame("first")
        admission, shader = self._h3_patches()
        real_child = driver._run_child
        def replaced(*args, **kwargs):
            result = real_child(*args, **kwargs)
            first.unlink()
            first.write_bytes(b"replacement")
            return result
        with admission, shader, mock.patch.object(driver, "_run_child", side_effect=replaced):
            self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertNotIn("video_sha256", self._result())
        self.assertIn("changed", self._result()["error"]["message"])

    def test_declared_job_preserves_max_seed_through_the_native_boundary(self):
        self.request["seed"] = 2**64 - 1
        self._write_wire()
        args = self._args()
        payload = dict(request=args.request, requestDigest=self.digest, pack=args.pack,
                       engineTimeout=10, h3Engine=args.h3_engine, h3Shader=args.h3_shader)
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver.run({"executionNamespace": self.profile}, payload, None), self.digest)
        observed = json.loads((self.task / "engine-observation.json").read_text())
        self.assertEqual(observed["seed"], "18446744073709551615")

    def test_changed_request_digest_rejected_before_compute(self):
        args = self._args()
        args.request_digest = "0" * 64
        with mock.patch.object(driver, "_execute") as compute:
            self.assertEqual(driver._execute_packet(args), 2)
            compute.assert_not_called()

    def test_h3_success_frozen_seed_inherited_group_and_plain_diagnostic(self):
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 0)
        record = self._result()
        observed = json.loads((self.task / "engine-observation.json").read_text())
        self.assertEqual(observed["seed"], str(2**53 + 17))
        self.assertEqual(observed["pgid"], observed["parent_pgid"])
        self.assertEqual(observed["tmpdir"], str(self.task / "tmp"))
        self.assertEqual(observed["h3"], {"H3_DIT_F32_FINAL": "1", "H3_PROFILE": "1", "H3_NAX": "0", "H3_CPU_SAMPLER": "1"})
        self.assertEqual(record["source_request"]["seed"], 2**53 + 17)
        self.assertNotIn("media_verified", record)
        self.assertEqual(record["audio_samples"], 29600)
        self.assertFalse(record["published"])
        self.assertEqual(record["audio_sample_rate"], 32000)
        progress = self.task / "progress.v1"
        self.assertEqual(progress.read_bytes(), b"step 1 2\nstep 2 2\ndecoding\n")
        self.assertEqual(stat.S_IMODE(progress.stat().st_mode), 0o600)
        self.assertIn("plain H3 diagnostic", (self.task / "engine.stdout").read_text())
        self.assertNotIn("mlx", sys.modules)

    def test_h3_invalid_wire_and_guidance_precede_admission(self):
        import h3_admission
        for field, value in (("cfg_scale", 1.5), ("stg_scale", 1), ("fps", 23.5),
                             ("seed", True), ("stream_weights", 1), ("width", True)):
            with self.subTest(field=field):
                self.request[field] = value
                self._write_wire()
                (self.task / "result.json").unlink(missing_ok=True)
                with mock.patch.object(h3_admission, "admit_h3_fl2va") as admit:
                    self.assertEqual(driver._execute_packet(self._args()), 2)
                    admit.assert_not_called()
                self.assertFalse((self.task / "frames.rgb").exists())
                self.assertFalse((self.task / "progress.v1").exists())
                self.request[field] = self._request(driver.H3)[field]

    def test_ltx_inprocess_full_and_q8_keep_separate_identity(self):
        import ltx_admission, ltx_job
        for profile in (driver.LTX_FULL, driver.LTX_TEST):
            with self.subTest(profile=profile):
                self.profile = profile
                self.request = self._request(profile)
                self._write_wire()
                called = []
                module = types.ModuleType("ltx_pipelines_mlx")
                cli = types.ModuleType("ltx_pipelines_mlx.cli")
                def main(*, progress):
                    called.append(tuple(sys.argv))
                    self.assertEqual(sys.argv[1], "generate")
                    print("step 7 7\ndecoding", flush=True)
                    progress.step(1, 2)
                    progress.step(2, 2)
                    progress.decoding()
                    self._ltx_raw()
                    print("plain in-process LTX diagnostic")
                    raise SystemExit(0)
                cli.main = main
                with mock.patch.dict(sys.modules, {"ltx_pipelines_mlx": module,
                                                   "ltx_pipelines_mlx.cli": cli}), \
                     mock.patch.object(ltx_admission, "admit_ltx23", return_value={"profile": profile}) as admit, \
                     mock.patch.object(ltx_job, "_confirm_tokenizer_patch", return_value="simulated patch"), \
                     mock.patch("socket.socket.connect", side_effect=AssertionError("network forbidden")) as connect:
                    output = io.StringIO()
                    with redirect_stdout(output), mock.patch.object(driver, "MAX_LOG", 3):
                        self.assertEqual(driver._execute_packet(self._args(h3=False)), 0)
                    connect.assert_not_called()
                self.assertEqual(len(called), 1)
                self.assertIn("plain in-process LTX diagnostic", output.getvalue())
                self.assertEqual(admit.call_args.args[0], profile)
                self.assertEqual(self._result()["profile"], profile)
                self.assertEqual(self._result()["audio_sample_rate"], 48000)
                self.assertEqual((self.task / "engine.stdout").stat().st_size, 3)
                self.assertEqual((self.task / "progress.v1").read_bytes(), b"step 1 2\nstep 2 2\ndecoding\n")
                (self.task / "progress.v1").unlink()
                self.assertNotIn("mlx", sys.modules)
                (self.task / "frames.rgb").unlink()
                (self.task / "audio.pcm").unlink()
                (self.task / "result.json").unlink()
                (self.task / "engine.stdout").unlink()

    def test_ltx25_routes_pack_local_gemma4_after_admission(self):
        import ltx_admission, ltx_job
        self.profile = driver.LTX_25
        self.request = self._request(driver.LTX_25)
        self.request['negative_prompt'] = 'avoid blur'
        self._write_wire()
        first, first_value = self._frame('first')
        for name in ('text_encoder.safetensors', 'text_encoder_config.json'):
            (self.pack / 'model' / name).write_bytes(b'synthetic plan fixture')
        calls = []
        module = types.ModuleType('ltx_pipelines_mlx')
        cli = types.ModuleType('ltx_pipelines_mlx.cli')
        def main(*, progress):
            calls.append(tuple(sys.argv))
            progress.step(1, 2)
            progress.step(2, 2)
            progress.decoding()
            self.assertEqual((self.task / "progress.v1").read_bytes(), b"step 1 2\nstep 2 2\ndecoding\n")
            self._ltx_raw()
            return 0
        cli.main = main
        with mock.patch.dict(sys.modules, {'ltx_pipelines_mlx': module, 'ltx_pipelines_mlx.cli': cli}), \
             mock.patch.object(ltx_admission, 'admit_ltx25', return_value={'synthetic': True}) as admit, \
             mock.patch.object(ltx_job, '_confirm_tokenizer_patch', return_value='simulated patch'):
            self.assertEqual(driver._execute_packet(self._args(h3=False)), 0)
        admit.assert_called_once()
        self.assertEqual(admit.call_args.kwargs['model'], self.pack / 'model')
        self.assertEqual(len(calls), 1)
        self.assertIn('--video-decoder=diffusion', calls[0])
        self.assertIn('--gemma=' + str(self.pack / 'model'), calls[0])
        self.assertIn('--negative-prompt=avoid blur', calls[0])
        image = calls[0].index('--image')
        self.assertEqual(calls[0][image:image + 5], ('--image', str(self.task / 'first-prepared.png'), '0', '1.0', '0'))
        self.assertIn('--low-ram', calls[0])
        self.assertEqual(self._result()['frame_conditions'],
                         {'first_prepared_frame_sha256': first_value['prepared_sha256'], 'first_frame_sha256': first_value['content_sha256']})
        self.assertEqual(self._result()['audio_samples'], 18000)

    def test_mismatch_unknown_profile_and_duplicate_keys(self):
        self.profile = driver.LTX_TEST
        self.request = self._request(driver.LTX_TEST)
        self._write_wire(manifest_profile=driver.LTX_FULL)
        with mock.patch.object(driver, "_execute") as execute:
            self.assertEqual(driver._execute_packet(self._args(h3=False)), 2)
            execute.assert_not_called()
        (self.task / "result.json").unlink()
        self.profile = driver.LTX_25
        self.request = self._request(driver.LTX_25)
        self._write_wire()
        self.assertEqual(driver._execute_packet(self._args(h3=False)), 2)
        self.assertIn("Required pack files are missing", self._result()["error"]["message"])
        (self.task / "result.json").unlink()
        raw = (self.task / "request.json").read_bytes()
        (self.task / "request.json").write_bytes(raw.replace(b'"schema_version": 1,', b'"schema_version": 1, "schema_version": 1,', 1))
        self.assertEqual(driver._execute_packet(self._args(h3=False)), 2)
        self.assertIn("duplicate JSON key", self._result()["error"]["message"])

    def test_existing_outputs_and_symlink_are_preserved(self):
        candidate = self.task / "frames.rgb"
        candidate.write_bytes(b"ORIGINAL")
        self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertEqual(candidate.read_bytes(), b"ORIGINAL")
        (self.task / "result.json").unlink()
        candidate.unlink()
        report = self.task / "result.json"
        report.write_bytes(b"ORIGINAL REPORT")
        self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertEqual(report.read_bytes(), b"ORIGINAL REPORT")
        report.unlink()
        actual = self.task / "other.json"
        actual.write_bytes((self.task / "request.json").read_bytes())
        (self.task / "request.json").unlink()
        (self.task / "request.json").symlink_to(actual)
        self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertFalse(report.exists())

    def test_invalid_pcm_and_input_mutation_do_not_verify(self):
        admission, shader = self._h3_patches()
        self.h3_engine.write_text(self.h3_engine.read_text().replace("29600", "0"))
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertNotIn("video_sha256", self._result())
        self.assertTrue((self.task / "frames.rgb").exists())
        for name in ("frames.rgb", "audio.pcm", "result.json", "h3_shaders.metal", "engine.stdout", "engine.stderr",
                     "engine-observation.json"):
            (self.task / name).unlink(missing_ok=True)
        # A simulated engine mutates the parent-issued request after creation.
        self.h3_engine = self._program("engine/h3", '''
            #!/usr/bin/env python3
            import pathlib, sys
            args = dict(item[2:].split('=',1) for item in sys.argv[1:] if item.startswith('--') and '=' in item)
            pathlib.Path(args['output']).write_bytes(bytes(32 * 32 * 22 * 3))
            pathlib.Path('audio.pcm').write_bytes(bytes(29600 * 8))
            p = pathlib.Path('request.json')
            p.write_bytes(p.read_bytes() + b' ')
        ''')
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertIn("changed during execution", self._result()["error"]["message"])
        self.assertNotIn("video_sha256", self._result())

    def test_engine_failure_records_unverified_without_candidate(self):
        self.h3_engine = self._program("engine/h3", '''
            #!/usr/bin/env python3
            import sys
            print('simulated engine failure', file=sys.stderr)
            sys.exit(7)
        ''')
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertNotIn("video_sha256", self._result())
        self.assertFalse((self.task / "frames.rgb").exists())
        self.assertIn("simulated engine failure", (self.task / "engine.stderr").read_text())

    def test_access_scope_is_exact_and_precedes_read(self):
        access = self.root / "access.json"
        access.write_bytes(b"simulated bootstrap")
        args = self._args()
        args.access_manifest = str(access)
        args.access_run_id = self.run_id
        state = {"active": False, "read": False}
        @contextmanager
        def acquire(path, *, run_id, allowed_paths):
            self.assertEqual(path, access)
            self.assertEqual(run_id, self.run_id)
            self.assertEqual(allowed_paths, [self.pack, self.task])
            state["active"] = True
            try:
                yield
            finally:
                state["active"] = False
        original_read = driver._read_snapshot
        def read(path, limit):
            self.assertTrue(state["active"])
            state["read"] = True
            return original_read(path, limit)
        module = types.ModuleType("d_audio_access")
        module.acquire_file_access = acquire
        module.AudioAccessError = RuntimeError
        original_child = driver._run_child
        def child(*child_args, **kwargs):
            self.assertTrue(state["active"])
            return original_child(*child_args, **kwargs)
        def guarded(path, original, *call_args, **kwargs):
            if isinstance(path, (str, os.PathLike)):
                value = str(path)
                if any(value == str(root) or value.startswith(str(root) + os.sep)
                       for root in (self.pack, self.task)):
                    self.assertTrue(state["active"], "protected stat/read occurred before bookmark acquisition")
            return original(path, *call_args, **kwargs)
        original_lstat, original_stat = Path.lstat, Path.stat
        original_open, original_os_open = Path.open, os.open
        original_os_stat, original_os_lstat = os.stat, os.lstat
        def path_lstat(path, *a, **k): return guarded(path, original_lstat, *a, **k)
        def path_stat(path, *a, **k): return guarded(path, original_stat, *a, **k)
        def path_open(path, *a, **k): return guarded(path, original_open, *a, **k)
        def os_open(path, *a, **k): return guarded(path, original_os_open, *a, **k)
        def os_stat(path, *a, **k): return guarded(path, original_os_stat, *a, **k)
        def os_lstat(path, *a, **k): return guarded(path, original_os_lstat, *a, **k)
        admission, shader = self._h3_patches()
        with mock.patch.dict(sys.modules, {"d_audio_access": module}), \
             mock.patch.object(driver, "_read_snapshot", side_effect=read), \
             mock.patch.object(driver, "_run_child", side_effect=child), \
             mock.patch.object(Path, "lstat", path_lstat), mock.patch.object(Path, "stat", path_stat), \
             mock.patch.object(Path, "open", path_open), mock.patch("os.open", os_open), \
             mock.patch("os.stat", os_stat), mock.patch("os.lstat", os_lstat), admission, shader:
            self.assertEqual(driver._execute_packet(args), 0)
        self.assertTrue(state["read"])
        self.assertFalse(state["active"])

    def test_helper_logs_are_bounded_and_direct_timeout_is_reaped(self):
        noisy = self._program("tools/noisy", '''
            #!/usr/bin/env python3
            import sys
            sys.stdout.buffer.write(b'o' * (4 * 1024 * 1024 + 7))
            sys.stderr.buffer.write(b'e' * (4 * 1024 * 1024 + 7))
        ''')
        result = driver._run_child([str(noisy)], "bounded", 10, self.task)
        self.assertEqual(result["status"], "success")
        self.assertTrue(result["stdout_truncated"])
        self.assertTrue(result["stderr_truncated"])
        self.assertEqual((self.task / "bounded.stdout").stat().st_size, driver.MAX_LOG)
        self.assertEqual((self.task / "bounded.stderr").stat().st_size, driver.MAX_LOG)
        sleeper = self._program("tools/sleeper", '''
            #!/usr/bin/env python3
            import time
            time.sleep(10)
        ''')
        timed = driver._run_child([str(sleeper)], "timed", 0.1, self.task)
        self.assertEqual(timed["status"], "timeout")

    def test_manifest_mutation_and_overlap_fail_closed(self):
        self.h3_engine = self._program("engine/h3", '''
            #!/usr/bin/env python3
            import pathlib, sys
            args = dict(item[2:].split('=',1) for item in sys.argv[1:] if item.startswith('--') and '=' in item)
            pathlib.Path(args['output']).write_bytes(bytes(32 * 32 * 22 * 3))
            pathlib.Path('audio.pcm').write_bytes(bytes(29600 * 8))
            pack = pathlib.Path(args['model-dir']).parent
            manifest = pack / 'D-VIDEO-PACK.json'
            manifest.write_bytes(manifest.read_bytes() + b' ')
        ''')
        admission, shader = self._h3_patches()
        with admission, shader:
            self.assertEqual(driver._execute_packet(self._args()), 2)
        self.assertIn("changed during execution", self._result()["error"]["message"])
        self.assertNotIn("video_sha256", self._result())
        self.assertEqual(self._result()["source_request"]["seed"], 2**53 + 17)
        # A task nested below the pack is never a private output location.
        nested = self.pack / "task"
        nested.mkdir()
        (nested / "request.json").write_bytes((self.task / "request.json").read_bytes())
        args = self._args()
        args.request = str(nested / "request.json")
        self.assertEqual(driver._execute_packet(args), 2)
        self.assertFalse((nested / "result.json").exists())

    def test_missing_pcm_fails_inside_access_scope(self):
        self.h3_engine.write_text(self.h3_engine.read_text().replace("'audio.pcm'", "'absent.pcm'"))
        access = self.root / "access.json"
        access.write_bytes(b"simulated bootstrap")
        args = self._args()
        args.access_manifest, args.access_run_id = str(access), self.run_id
        state = {"active": False, "report_at_release": False}
        @contextmanager
        def acquire(path, *, run_id, allowed_paths):
            self.assertEqual(allowed_paths, [self.pack, self.task])
            state["active"] = True
            try:
                yield
            finally:
                report = self.task / "result.json"
                state["report_at_release"] = report.exists() and "error" in json.loads(report.read_text())
                state["active"] = False
        module = types.ModuleType("d_audio_access")
        module.acquire_file_access = acquire
        module.AudioAccessError = RuntimeError
        original_write = driver._write_result
        def write(path, value):
            self.assertTrue(state["active"], "failure result write must hold file access")
            return original_write(path, value)
        admission, shader = self._h3_patches()
        with mock.patch.dict(sys.modules, {"d_audio_access": module}), \
             mock.patch.object(driver, "_write_result", side_effect=write), admission, shader:
            self.assertEqual(driver._execute_packet(args), 2)
        self.assertTrue(state["report_at_release"], "failure report must be written before access release")
        self.assertEqual(self._result()["schema"], driver.RESULT_SCHEMA)
        self.assertLess((self.task / "result.json").stat().st_size, 2 * 1024 * 1024)

    def test_access_acquisition_failure_writes_no_report(self):
        access = self.root / "access.json"
        access.write_bytes(b"simulated bootstrap")
        args = self._args()
        args.access_manifest, args.access_run_id = str(access), self.run_id
        module = types.ModuleType("d_audio_access")
        module.AudioAccessError = RuntimeError
        @contextmanager
        def acquire(path, *, run_id, allowed_paths):
            raise RuntimeError("simulated access refusal")
            yield
        module.acquire_file_access = acquire
        request = (self.task / "request.json").read_bytes()
        manifest = (self.pack / driver.MANIFEST_NAME).read_bytes()
        with mock.patch.dict(sys.modules, {"d_audio_access": module}):
            self.assertEqual(driver._execute_packet(args), 2)
        self.assertFalse((self.task / "result.json").exists())
        self.assertEqual((self.task / "request.json").read_bytes(), request)
        self.assertEqual((self.pack / driver.MANIFEST_NAME).read_bytes(), manifest)

    def test_venv_symlink_runtime_overlap_rejected_before_input_inspection(self):
        venv = self.root / "venv"
        (venv / "bin").mkdir(parents=True)
        (venv / "lib" / "task").mkdir(parents=True)
        (venv / "bin" / "python").symlink_to(Path(sys.executable).resolve())
        nested = venv / "lib" / "task"
        (nested / "tmp").mkdir()
        (nested / "cache").mkdir()
        source = (self.task / "request.json").read_bytes()
        (nested / "request.json").write_bytes(source)
        args = self._args()
        args.request = str(nested / "request.json")
        manifest = (self.pack / driver.MANIFEST_NAME).read_bytes()
        with mock.patch.object(driver.sys, "executable", str(venv / "bin" / "python")), \
             mock.patch.object(driver.sys, "prefix", str(venv)), \
             mock.patch.dict(os.environ, {"TMPDIR": str(nested / "tmp")}), \
             mock.patch.object(driver, "_file_access", side_effect=AssertionError("unsafe runtime overlap reached access")) as access:
            self.assertEqual(driver._execute_packet(args), 2)
            access.assert_not_called()
        self.assertEqual((nested / "request.json").read_bytes(), source)
        self.assertEqual((self.pack / driver.MANIFEST_NAME).read_bytes(), manifest)
        self.assertFalse((nested / "frames.rgb").exists())
        self.assertFalse((nested / "result.json").exists())


if __name__ == "__main__":
    unittest.main()
