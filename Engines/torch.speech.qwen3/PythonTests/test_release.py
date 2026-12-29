import json
import shutil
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
        engine = Path(__file__).resolve().parents[1]
        recipe = json.loads((engine / "process.json").read_text())
        packet = dict(protocol="d-engine/1",action="run",id="contract",payload={},declaration={})
        with tempfile.TemporaryDirectory() as directory:
            provider = Path(directory) / "provider"
            provider.mkdir()
            for name in [recipe["script"], *recipe["dependencies"]]:
                leaf = Path(name).relative_to("provider")
                paths = [base / leaf for base in (engine / "Python", ROOT / "Backends/Audio/Python")]
                (source,) = [p for p in paths if p.is_file()]
                shutil.copyfile(source, provider / leaf)
            wrapper = provider / "probe.py"
            wrapper.write_text(
                "from speech import release, destination, verify, publish, wav\n"
                "def run(declaration,payload,emit):\n    return {'complete': True}\n")
            child = subprocess.run([sys.executable,"-IB",str(host),str(wrapper)],input=json.dumps(packet),
                                   cwd=directory,capture_output=True,text=True,timeout=20)
            self.assertEqual(child.returncode,0,child.stderr)
            self.assertEqual(json.loads(child.stdout)["result"],{"complete":True})


if __name__ == "__main__":
    unittest.main()
