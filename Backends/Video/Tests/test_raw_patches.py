"""Offline patch and staging checks. Never execute vendor code or invoke make."""
import ast
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock

VIDEO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("raw_patches", VIDEO / "Packaging/raw_patches.py")
raw = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(raw)


def archive_of(name, data=b"old\n", kind=tarfile.REGTYPE):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as bundle:
        member = tarfile.TarInfo(name)
        member.type = kind
        member.size = len(data)
        bundle.addfile(member, io.BytesIO(data))
    return buf.getvalue()


def digest(data):
    return hashlib.sha256(data).hexdigest()


class RawPatchTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"])
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def test_pinned_patch_identity_and_order(self):
        for name in ("h3", "ltx"):
            record, diff = raw._load(VIDEO, name)
            self.assertEqual(record["license"], "MIT")
            self.assertEqual([line[6:].decode() for line in diff.splitlines() if line.startswith(b"--- a/")],
                             [entry["path"] for entry in record["files"]])
        self.assertEqual(record["apply_after"], [
            "ltx-reject-token-truncation.json", "ltx25-gemma4-streaming.json",
            "ltx23-gemma3-streaming.json",
        ])

    def test_exact_hunks_reject_offsets_context_and_truncation(self):
        hunk = b"@@ -2,2 +2,2 @@\n b\n-c\n+d\n".splitlines(True)
        self.assertEqual(raw._patched(b"a\nb\nc\n", hunk), b"a\nb\nd\n")
        for source, patch in [(b"a\nx\nb\nc\n", hunk), (b"a\nb\nC\n", hunk),
                              (b"a\nb\nc\n", hunk[:-1])]:
            with self.assertRaises(ValueError):
                raw._patched(source, patch)

    def test_verify_all_files_before_staging_edits(self):
        files = []
        patch = b""
        for name in ("one", "two"):
            (self.root / name).write_bytes(b"old\n")
            files.append(dict(path=name, before_sha256=digest(b"old\n"), after_sha256=digest(b"new\n")))
            patch += f"--- a/{name}\n+++ b/{name}\n@@ -1 +1 @@\n-old\n+new\n".encode()
        for key in ("before_sha256", "after_sha256"):
            bad = [files[0], {**files[1], key: "0" * 64}]
            with self.assertRaises(ValueError):
                raw._apply(self.root, {"files": bad}, patch)
            self.assertEqual((self.root / "one").read_bytes(), b"old\n")
        raw._apply(self.root, {"files": files}, patch)
        self.assertEqual((self.root / "two").read_bytes(), b"new\n")

    def test_reject_linked_and_escaping_sources(self):
        private = self.root / "staging"
        private.mkdir()
        original = self.root / "original"
        original.write_bytes(b"source")
        (private / "dir").symlink_to(self.root)
        (private / "link").symlink_to(original)
        os.link(original, private / "hardlink")
        for path in ("../original", str(original), "dir/original", "link", "hardlink"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                raw._target(private, path)

    def test_reject_untrusted_tar_and_output_collision_before_make(self):
        archive = self.root / "source.tar.gz"
        archive.write_bytes(archive_of(raw._H3_ROOT + "/main.c"))
        output = self.root / "h3"
        with mock.patch.object(raw.subprocess, "run") as make:
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                raw.build_h3(archive, VIDEO, output)
            output.write_bytes(b"owned")
            with self.assertRaisesRegex(ValueError, "new H3 output"):
                raw.build_h3(archive, VIDEO, output)
            make.assert_not_called()
        self.assertEqual(output.read_bytes(), b"owned")

    def test_reject_non_vendor_root_traversal_and_links(self):
        for path, kind in (("other/file", tarfile.REGTYPE), ("/abs", tarfile.REGTYPE),
                           (raw._H3_ROOT + "/../escape", tarfile.REGTYPE),
                           (raw._H3_ROOT + "/link", tarfile.SYMTYPE),
                           (raw._H3_ROOT + "/hard", tarfile.LNKTYPE)):
            with self.subTest(path=path), self.assertRaises(ValueError):
                raw._extract_h3(archive_of(path, b"", kind), self.root)

    @unittest.skipUnless(os.environ.get("D_MEDIA01_UPSTREAM"), "requires pinned source archives")
    def test_vendor_h3_source_and_failed_build_cleanup(self):
        archive = Path(os.environ["D_MEDIA01_UPSTREAM"]) / "h3.c.tar.gz"
        output = self.root / "h3"

        def fail_make(argv, *, cwd, env, stdin, check):
            self.assertEqual(argv, ["/usr/bin/make", "h3"])
            self.assertTrue(check)
            self.assertEqual(cwd.parent, self.root)
            self.assertEqual(Path(env["TMPDIR"]), cwd)
            self.assertEqual(cwd.stat().st_mode & 0o077, 0)
            self.check_h3_test_targets(cwd)
            self.check_h3_progress(cwd)
            for src in cwd.glob("*.c"):
                self.assertNotRegex(src.read_text(), r"posix_spawn|h3_ffmpeg_|h3_ffprobe_|\bpopen\(")
            vae = (cwd / "h3_video_vae.c").read_text()
            self.assertNotIn("final_rgb", vae)
            self.assertEqual(vae.count("sink.emit(sink.opaque, decoded.rgb, 17,"), 2)
            self.assertEqual(vae.count("sink.emit(sink.opaque, temporal_overlap, 5,"), 2)
            self.assertIn("sink.emit(sink.opaque, output->rgb, output->frames,", vae)
            raise subprocess.CalledProcessError(1, argv)

        with mock.patch.object(raw.subprocess, "run", side_effect=fail_make):
            with self.assertRaises(subprocess.CalledProcessError):
                raw.build_h3(archive, VIDEO, output)
        self.assertEqual(list(self.root.iterdir()), [])

    def check_h3_progress(self, cwd):
        main = (cwd / "main.c").read_text()
        self.assertIn("params.on_progress = cli_progress;", main)
        self.assertIn("d_progress(state, phase, completed, total);", main)
        self.assertIn('fprintf(stderr, "\\r%-25s %4d/%-4d", phase, completed, total);', main)
        self.assertIn('!strcmp(phase, "denoise") && total == state->requested_steps', main)
        self.assertIn("completed == state->reported_steps + 1 && completed <= total", main)
        self.assertIn('!strcmp(phase, "audio VAE") && completed == 0', main)
        self.assertIn("state->reported_steps == state->requested_steps", main)
        self.assertIn('lstat("progress.v1", &named)', main)
        dit = (cwd / "h3_dit.c").read_text().split("int h3_dit_denoise_euler_preview(", 1)[1]
        self.assertLess(dit.index("h3_euler_velocity_step(\n                     audio_latent"),
                        dit.index('if (ok) report(progress, progress_opaque, "denoise", step + 1'))
        self.assertIn('h3_progress_emit(&progress, "audio VAE", 0, 7);\n    if (!h3_audio_vae_decode(',
                      (cwd / "h3.c").read_text())

    def check_h3_test_targets(self, cwd):
        makefile = (cwd / "Makefile").read_text()
        self.assertIn("h3_tests: tests/test_h3.o h3_terminal.o $(LIB_OBJ)\n", makefile)
        self.assertEqual(makefile.count("h3_terminal.o"), 1)
        self.assertNotIn("h3_terminal.c", makefile)
        self.assertNotRegex(makefile, r"\b(?:ffmpeg|ffprobe)\b")
        for name, expected in (("real_video_vae", 1), ("semantic_vae", 5)):
            self.assertIn(f"h3_{name}_test: tests/test_{name}.o $(LIB_OBJ)", makefile)
            source = (cwd / "tests" / f"test_{name}.c").read_text()
            calls = re.findall(r"h3_video_vae_(?:decoder_)?decode\(([^;]+)", source)
            self.assertEqual(len(calls), expected)
            if name == "real_video_vae":
                self.assertIn("h3_rgb_sink sink = {collect_rgb, &capture};", source)
                self.assertIn("sink, &got,", calls[0])
                self.assertIn("capture.rgb[native]", source)
            else:
                for call in calls:
                    self.assertIn("fixture_sink(&capture,", call)
                self.assertEqual(source.count("finish_capture(&capture,"), expected)
                self.assertIn("memcmp(resident.rgb, ordinary.rgb,", source)

    @unittest.skipUnless(os.environ.get("D_MEDIA01_UPSTREAM"), "requires pinned source archives")
    def test_ltx_tar_through_ordered_patches(self):
        manifest, _ = raw._load(VIDEO, "ltx")
        archive = Path(os.environ["D_MEDIA01_UPSTREAM"]) / "ltx-2-mlx.tar.gz"
        data = raw._checked(archive, manifest["archive_sha256"])
        paths = []
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as bundle:
            for member in bundle:
                if not member.isfile() or "/src/ltx_" not in member.name:
                    continue
                relative = member.name.split("/src/", 1)[1]
                if not relative.startswith(("ltx_core_mlx/", "ltx_pipelines_mlx/")):
                    continue
                self.assertNotIn("..", Path(relative).parts)
                target = self.root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(bundle.extractfile(member).read())
                paths.append(target)
        with self.assertRaises(ValueError):
            raw.apply_ltx(self.root, VIDEO)
        for name in manifest["apply_after"]:
            file = VIDEO / "Adapters/Patches" / name
            raw._apply(self.root, json.loads(file.read_bytes()), file.with_suffix(".patch").read_bytes())
        raw.apply_ltx(self.root, VIDEO)
        self.assertEqual(set(paths), {p for p in self.root.rglob("*") if p.is_file()})
        for entry in manifest["files"]:
            source = raw._target(self.root, entry["path"]).read_text()
            ast.parse(source)
            self.assertNotRegex(source, r"subprocess|find_ffmpeg|find_ffprobe|libx264|_ffmpeg_sink")
        self.check_ltx_progress(self.root / "ltx_pipelines_mlx")
        with self.assertRaises(ValueError):
            raw.apply_ltx(self.root, VIDEO)

    def check_ltx_progress(self, pipeline):
        cli = (pipeline / "cli.py").read_text()
        self.assertIn("def main(*, progress=None)", cli)
        self.assertIn("pipe.generate_and_save(progress=progress, **kwargs)", cli)
        one = (pipeline / "ti2vid_one_stage.py").read_text()
        self.assertIn("on_step=self._stepwise_hook(F, H, W)", one)
        self.assertIn("on_step_completed=progress.step if progress is not None else None", one)
        self.assertLess(one.index("self._load_decoders()"), one.index("progress.decoding()"))
        self.assertLess(one.index("progress.decoding()"), one.index("self._decode_and_save_video("))
        loop = (pipeline / "utils/samplers.py").read_text().split("def guided_denoise_loop(", 1)[1]
        self.assertIn("mx.eval(video, audio)\n            on_step_completed(index + 1, len(steps))", loop)
        self.assertEqual(loop.count("_complete_step(step_idx, video_x, audio_x)"), 2)
        # Reusing both predictions still advances Euler, without a new preview.
        reuse = loop.index("video_x = euler_step(video_x, last_video_x0")
        preview = loop.index("on_step(step_idx, len(steps), video_x0, sigma)")
        self.assertIn("audio_x = euler_step(audio_x, last_audio_x0", loop[reuse:preview])
        self.assertIn("_complete_step(step_idx, video_x, audio_x)\n            continue", loop[reuse:preview])
        self.assertLess(preview, loop.index("video_x = euler_step(video_x, video_x0"))
        self.assertLess(loop.index("audio_x = euler_step(audio_x, audio_x0"),
                        loop.rindex("_complete_step(step_idx, video_x, audio_x)"))


if __name__ == "__main__":
    unittest.main()
