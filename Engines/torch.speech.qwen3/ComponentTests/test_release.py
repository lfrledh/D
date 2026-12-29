import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


class ReleaseBoundary(unittest.TestCase):
    def test_host_returns_result_after_release(self):
        # Isolate the child lifetime from heavyweight generation. Execute the
        # provider's real cleanup through the same host used by a signed app.
        host = ROOT / "Engines/_host/host.py"
        provider = ROOT / "Engines/torch.speech.qwen3/Python/speech.py"
        packet = dict(protocol="d-engine/1",action="run",id="contract",payload={},declaration={})
        with tempfile.TemporaryDirectory() as directory:
            wrapper = Path(directory) / "probe.py"
            wrapper.write_text(
                f"import sys\nsys.path[:0] = {[str(ROOT/'Backends/Audio/Python'),str(provider.parent)]!r}\n"
                "import speech\n"
                "if hasattr(speech, 'release'):\n    release = speech.release\n"
                "def run(declaration,payload,emit):\n    return {'complete': True}\n")
            child = subprocess.run([sys.executable,"-IB",str(host),str(wrapper)],input=json.dumps(packet),
                                   cwd=directory,capture_output=True,text=True,timeout=20)
            self.assertEqual(child.returncode,0,child.stderr)
            self.assertEqual(json.loads(child.stdout)["result"],{"complete":True})


if __name__ == "__main__":
    unittest.main()
