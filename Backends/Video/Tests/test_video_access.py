"""CPU application-bootstrap checks; no model loading or real bookmarks."""
import argparse
from contextlib import contextmanager
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

sys.path.insert(0, os.environ['D_VIDEO_PYTHON'])
import d_video_run as runner


class VideoAccessTests(unittest.TestCase):
    def arguments(self, root):
        return argparse.Namespace(request=root/'run'/'request.json', model=root/'model',
            tokenizer=root/'model'/'tokenizer', output=root/'run'/'frames',
            access_manifest=root/'bootstrap'/'access.json',
            access_run_id='cfe9876a-3e85-4de9-95fa-fa7b8f0e0bc6')

    def test_exact_grants_and_cleanup_precede_success_event(self):
        with tempfile.TemporaryDirectory(dir=os.environ['D_TEST_TEMP_DIR']) as tmp:
            args = self.arguments(Path(tmp)); events = []
            class AccessError(Exception): pass
            @contextmanager
            def grant(path, *, run_id, allowed_paths):
                self.assertEqual(path, args.access_manifest)
                self.assertEqual(run_id, args.access_run_id)
                self.assertEqual(allowed_paths, [args.model, args.request.parent])
                events.append('acquired')
                try: yield
                finally: events.append('released')
            module = types.SimpleNamespace(acquire_file_access=grant, AudioAccessError=AccessError)
            with patch.dict(sys.modules, d_audio_access=module):
                with runner.application_access(args): events.append('executing')
            self.assertEqual(events, ['acquired', 'executing', 'released'])

    def test_denial_and_cleanup_failure_are_explicit(self):
        with tempfile.TemporaryDirectory(dir=os.environ['D_TEST_TEMP_DIR']) as tmp:
            args = self.arguments(Path(tmp))
            class AccessError(Exception): pass
            @contextmanager
            def broken(*a, **kw):
                yield
                raise AccessError('controlled cleanup failure')
            module = types.SimpleNamespace(acquire_file_access=broken, AudioAccessError=AccessError)
            fields = {name: str(val) for name, val in vars(args).items()} | {"requestJSON": "{}"}
            out = io.StringIO()
            with patch.dict(sys.modules, d_audio_access=module), patch.object(sys, 'stdout', out), \
                 patch.object(runner, '_generate', return_value={'type':'result'}) as run:
                with self.assertRaisesRegex(ValueError, 'controlled cleanup failure'):
                    runner.run({}, fields, lambda _: None)
                self.assertEqual(run.call_args.kwargs['access_run_id'], args.access_run_id)
            self.assertEqual(out.getvalue(), '')

    def test_path_and_identity_reject_before_external_read(self):
        args = self.arguments(Path('/controlled'))
        for name, value in [('access_run_id', None), ('access_run_id', '../bad'),
                            ('request', Path('/controlled/other.json')),
                            ('output', Path('/different/frames')), ('model', Path('/'))]:
            altered = argparse.Namespace(**vars(args)); setattr(altered, name, value)
            with self.subTest(name=name, value=value), self.assertRaises(ValueError):
                with runner.application_access(altered): self.fail('invalid capability entered')

    def test_request_identity_checked_before_model_or_tokenizer(self):
        frozen = json.dumps({"runID": "other"})
        packet = {"protocol": "d-engine/1", "action": "run", "payload": {"requestJSON": frozen}}
        with patch.object(runner, 'read_snapshot', return_value=(packet, 'sha', ())), \
             patch.object(runner, 'validate_request', side_effect=lambda x:x), \
             patch.object(runner, 'PreparedModel') as model:
            with self.assertRaisesRegex(ValueError, 'access run identity'):
                runner._generate(Path('/request'), Path('/model'), Path('/tokenizer'), Path('/output'),
                                 access_run_id='expected', frozen=frozen, emit=lambda _: None)
            model.assert_not_called()

    def test_real_host_missing_access_pair_fails_without_model_loading(self):
        with tempfile.TemporaryDirectory(dir=os.environ['D_TEST_TEMP_DIR']) as tmp:
            args = self.arguments(Path(tmp))
            payload = {key: str(val) for key, val in vars(args).items() if key != "access_manifest"}
            payload["requestJSON"] = "{}"
            packet = {"protocol": "d-engine/1", "action": "run", "id": "test", "payload": payload, "declaration": {}}
            host = Path(__file__).resolve().parents[3] / "Engines/_host/host.py"
            result = subprocess.run([sys.executable, "-I", "-B", str(host), runner.__file__],
                                    input=json.dumps(packet), capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(json.loads(result.stdout), {"id":"test", "protocol":"d-engine/1", "sequence":0, "error":"ValueError"})
            self.assertNotIn(tmp, result.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [])


if __name__ == '__main__': unittest.main(verbosity=2)
