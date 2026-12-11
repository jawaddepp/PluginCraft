"""Offline tests using our own Git repositories, metadata and byte fixtures only."""

import hashlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import urllib.parse
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import photocraft_compatibility as compatibility


class LocalGitGates(compatibility.Gates):
    """Keep real Git merge/parity behavior; replace only the remote transport for this test."""
    def __init__(self, logs, origin):
        super().__init__(logs)
        self.origin = origin

    def run(self, name, args, **kwargs):
        if name == "git-origin":
            args = [*args[:-1], self.origin.as_uri()]
        return super().run(name, args, **kwargs)


class OwnReleaseService:
    """Original in-memory service fixture; no requests or credentials leave this process."""
    def __init__(self, corrupt_upload=False, ref_conflict=False):
        self.release = None
        self.public_snapshots = []
        self.upload_count = 0
        self.corrupt_upload = corrupt_upload
        self.ref_conflict = ref_conflict
        self.refs = {}
        self.reference_creations = 0
        self.draft_saw_reference = False
        self.calls = []

    def api(self, path, *, method="GET", body=None, missing=False, **_):
        self.calls.append((method, path))
        if "/git/ref/tags/" in path:
            tag = urllib.parse.unquote(path.split("/git/ref/tags/", 1)[1])
            if tag not in self.refs:
                if missing:
                    return None
                raise compatibility.QualificationError("Own fixture Git reference does not exist.")
            return {"ref": "refs/tags/" + tag, "object": {"type": "commit", "sha": self.refs[tag]}}
        if path.endswith("/git/refs") and method == "POST":
            tag = body["ref"].removeprefix("refs/tags/")
            if self.ref_conflict or tag in self.refs:
                raise compatibility.QualificationError("Own fixture reference creation conflict.")
            self.refs[tag] = body["sha"]
            self.reference_creations += 1
            return {"ref": body["ref"], "object": {"type": "commit", "sha": body["sha"]}}
        if path.endswith("/releases/latest"):
            return {"id": 99, "tag_name": "own-normal-release"}
        if "/releases/tags/" in path:
            tag = urllib.parse.unquote(path.split("/releases/tags/", 1)[1])
            return self.release if self.release and self.release["tag_name"] == tag else None
        if path.endswith("/releases") and method == "POST":
            # Model GitHub's draft state without pretending draft creation creates a tag.
            self.draft_saw_reference = body["tag_name"] in self.refs
            self.release = {**body, "id": 1, "assets": [], "html_url": "https://github.com/own/fixture"}
        elif path.endswith("/releases/1") and method == "PATCH":
            if body.get("draft") is False:
                self.public_snapshots.append({row["name"]: row["digest"] for row in self.release["assets"]})
            self.release.update(body)
        elif not (path.endswith("/releases/1") and method == "GET"):
            raise AssertionError((method, path))
        return self.release

    def open(self, request, **_):
        self.upload_count += 1
        name = urllib.parse.parse_qs(urllib.parse.urlsplit(request.full_url).query)["name"][0]
        digest = "0" * 64 if self.corrupt_upload else hashlib.sha256(request.data).hexdigest()
        asset = {"name": name, "size": len(request.data), "digest": "sha256:" + digest}
        self.release["assets"].append(asset)
        return io.BytesIO(json.dumps(asset).encode())


class CompatibilityTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        # Deliberately failed fixture gates must never mark the real CI job's
        # summary as failed. Each test owns its own diagnostics destination.
        summary = patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(self.root / "fixture-summary.md")})
        summary.start()
        self.addCleanup(summary.stop)
        self.env = {**os.environ, "GIT_AUTHOR_NAME": "Own fixture", "GIT_COMMITTER_NAME": "Own fixture",
                    "GIT_AUTHOR_EMAIL": "fixture@example.invalid", "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
                    "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"}

    def git(self, directory, *args):
        return subprocess.check_output(["git", *args], cwd=directory, env=self.env, stderr=subprocess.PIPE, text=True).strip()

    def baseline(self, version, contents):
        folder = self.root / "NativeHost"
        folder.mkdir(exist_ok=True)
        path = folder / f"PhotoCraft-v{version}.patch"
        path.write_bytes(contents)
        return compatibility.Baseline(version, hashlib.sha1(contents).hexdigest(), path.name, compatibility.sha256(path))

    def test_registry_routes_to_the_latest_reviewed_ancestor_and_rejects_changed_patch(self):
        older = self.baseline("0.23.1", b"own older patch")
        newer = self.baseline("0.24.2", b"own newer patch")
        registry = self.root / "NativeHost/SupportedVersions.tsv"
        registry.write_text("\n".join("\t".join((row.version, row.commit, row.patch, row.sha256)) for row in [newer, older]) + "\n")
        rows = compatibility.registry(registry)
        self.assertEqual(compatibility.choose_baseline(rows, "0.24.1"), older)
        self.assertEqual(compatibility.choose_baseline(rows, "0.24.3"), newer)
        with self.assertRaisesRegex(compatibility.QualificationError, "predates every"):
            compatibility.choose_baseline(rows, "0.22.9")
        (registry.parent / newer.patch).write_bytes(b"unreviewed replacement")
        with self.assertRaisesRegex(compatibility.QualificationError, "fingerprint differs"):
            compatibility.registry(registry)

    def source_fixture(self, *, conflict=False, upstreamed=False):
        origin = self.root / "official-source"
        origin.mkdir()
        self.git(origin, "init", "--quiet")
        text = [f"Own source line {number}\n" for number in range(24)]
        (origin / "engine.txt").write_text("".join(text))
        self.git(origin, "add", ".")
        self.git(origin, "commit", "--quiet", "-m", "Own official base")
        base = self.git(origin, "rev-parse", "HEAD")
        text[5] = "Own PluginCraft feature\n"
        if upstreamed:
            text[12] = "Own remaining PluginCraft feature\n"
        (origin / "engine.txt").write_text("".join(text))
        delta = subprocess.check_output(["git", "diff", "--no-ext-diff", "-U0"], cwd=origin)
        native = self.root / "project/NativeHost"
        native.mkdir(parents=True)
        patch_file = native / "PhotoCraft-v0.24.1.patch"
        patch_file.write_bytes(delta)
        self.git(origin, "restore", "engine.txt")
        upstream = (origin / "engine.txt").read_text().splitlines(keepends=True)
        upstream[5 if conflict else 18] = "Own new official behavior\n"
        if upstreamed:
            upstream[5] = "Own PluginCraft feature\n"
        (origin / "engine.txt").write_text("".join(upstream))
        self.git(origin, "add", ".")
        self.git(origin, "commit", "--quiet", "-m", "Own official update")
        target = self.git(origin, "rev-parse", "HEAD")
        row = compatibility.Baseline("0.24.1", base, patch_file.name, compatibility.sha256(patch_file))
        candidate = {"baseline": compatibility.asdict(row), "upstreamCommit": target, "version": "0.24.2", "pluginCommit": "f" * 40}
        work = self.root / "work"
        work.mkdir()
        gates = LocalGitGates(work / "logs", origin)
        return native.parent, work, gates, candidate

    def test_forward_port_preserves_disjoint_official_changes_and_exact_tree_parity(self):
        project, work, gates, candidate = self.source_fixture()
        with patch.object(compatibility, "api", return_value={"merge_base_commit": {"sha": candidate["baseline"]["commit"]}}):
            generated, tree = compatibility.source_patch(project, work / "engine", candidate, gates, self.env)
        result = (work / "engine/engine.txt").read_text()
        self.assertIn("Own PluginCraft feature", result)
        self.assertIn("Own new official behavior", result)
        self.assertEqual(tree, self.git(work / "engine", "rev-parse", "HEAD^{tree}"))
        self.assertTrue(generated.is_file())
        self.assertIn("parity-forward", gates.passed)
        self.assertIn("parity-reverse", gates.passed)

    def test_conflicting_official_update_stops_before_generating_a_qualified_patch(self):
        project, work, gates, candidate = self.source_fixture(conflict=True)
        with patch.object(compatibility, "api", return_value={"merge_base_commit": {"sha": candidate["baseline"]["commit"]}}):
            with self.assertRaisesRegex(compatibility.QualificationError, 'source conflicts:.*engine.txt'):
                compatibility.source_patch(project, work / "engine", candidate, gates, self.env)
        self.assertNotIn("forward-port-three-way", gates.passed)
        self.assertFalse((work / "PhotoCraft-v0.24.2.patch").exists())
        failure = json.loads((gates.logs / "qualification-failure.json").read_text())
        self.assertEqual(failure["gate"], "forward-port-three-way")
        self.assertEqual(failure["returncode"], 1)
        conflict_diff = (gates.logs / "forward-port-conflicts.diff").read_text()
        self.assertIn("Own new official behavior", conflict_diff)
        self.assertIn("Own PluginCraft feature", conflict_diff)
        self.assertIn("engine.txt", (self.root / "fixture-summary.md").read_text())

    def test_forward_port_keeps_an_upstreamed_fix_without_losing_remaining_features(self):
        project, work, gates, candidate = self.source_fixture(upstreamed=True)
        with patch.object(compatibility, "api", return_value={"merge_base_commit": {"sha": candidate["baseline"]["commit"]}}):
            generated, _ = compatibility.source_patch(project, work / "engine", candidate, gates, self.env)
        result = (work / "engine/engine.txt").read_text()
        self.assertEqual(result.count("Own PluginCraft feature"), 1)
        self.assertIn("Own remaining PluginCraft feature", result)
        self.assertIn("Own new official behavior", result)
        self.assertNotIn("+Own PluginCraft feature", generated.read_text())
        self.assertIn("parity-reverse", gates.passed)

    def test_gate_failure_keeps_captured_output_and_reports_the_exact_gate_without_command_data(self):
        logs = self.root / "logs"
        summary = self.root / "summary.md"
        gates = compatibility.Gates(logs)
        with patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(summary)}):
            with self.assertRaises(subprocess.CalledProcessError):
                gates.run("own-failing-gate", [sys.executable, "-c", "print('private fixture output'); raise SystemExit(7)"], capture=True)
        self.assertIn("private fixture output", (logs / "own-failing-gate.log").read_text())
        failure = (logs / "qualification-failure.json").read_text()
        self.assertEqual(json.loads(failure)["returncode"], 7)
        self.assertNotIn("private fixture output", failure + summary.read_text())
        self.assertIn("`own-failing-gate`", summary.read_text())
        self.assertEqual(gates.passed, [])

    def test_timed_out_gate_is_reported_and_never_passes(self):
        gates = compatibility.Gates(self.root / "logs")
        with patch.object(compatibility.subprocess, "run", side_effect=subprocess.TimeoutExpired(["fixture"], 1, output=b"own partial output\n")):
            with self.assertRaises(subprocess.TimeoutExpired):
                gates.run("own-timeout", ["fixture"], capture=True)
        self.assertTrue(json.loads((gates.logs / "qualification-failure.json").read_text())["timedOut"])
        self.assertEqual((gates.logs / "own-timeout.log").read_bytes(), b"own partial output\n")
        self.assertEqual(gates.passed, [])

    def test_worker_gate_refuses_empty_or_ignored_test_runs(self):
        log = self.root / "worker.log"
        names = ("editing_a_nested_smart_object_after_a_psd_restore_keeps_only_the_files_in_use",
                 "rewrapping_unpacked_contents_after_a_psd_restore_keeps_only_the_files_in_use",
                 "wrapping_an_unedited_restored_smart_object_keeps_the_file_it_uses")
        lines = "".join(f"test actionjson::layered_transfer_tests::{name} ... ok\n" for name in names)
        for module, names in (
            ("adjust::group_offset_tests", (
                "offset_on_an_unpacked_group_shifts_its_layer_and_keeps_the_group_mask_in_place",
                "group_offset_reaches_every_nested_pixel_layer_and_smart_object_in_one_undoable_edit",
                "group_offset_on_an_empty_or_uniform_group_succeeds_without_an_edit",
                "group_offset_refuses_without_a_partial_edit_when_any_layer_cannot_be_offset",
                "worker_offsets_the_group_an_unpacked_masked_source_leaves_active")),
            ("mapper::tests", (
                "unsupported_action_diagnostics_stay_bounded_and_never_echo_unrecognized_text",
                "unsupported_actions_name_the_refused_action_field_or_mode_without_descriptor_values")),
        ):
            lines += "".join(f"test actionjson::{module}::{name} ... ok\n" for name in names)
        passing = lines + "test result: ok. 57 passed; 0 failed; 0 ignored; 0 measured; 1 filtered out;\n"
        for invalid in (passing.replace("57 passed", "0 passed"),
                        passing.replace("57 passed", "47 passed"),
                        passing.replace("57 passed", "56 passed"),
                        passing.replace("0 ignored", "1 ignored"),
                        *(passing.replace(line + "\n", "") for line in lines.splitlines())):
            log.write_text(invalid)
            with self.assertRaises(compatibility.QualificationError):
                compatibility.worker_test_count(log)
        log.write_text(passing)
        self.assertEqual(compatibility.worker_test_count(log), 57)
        log.write_text(passing.replace("57 passed", "58 passed"))
        self.assertGreater(compatibility.worker_test_count(log), 57)

        checkpoint_names = ("nested_rollback_restores_each_scope_and_the_workspace_keeps_editing",
                            "rollback_undoes_pixel_writes_and_contents_open_and_close",
                            "checkpoint_ids_are_validated_and_the_live_count_is_bounded",
                            "checkpoint_retained_tiles_count_against_the_worker_budget_until_released")
        checkpoint_lines = "".join(f"test actionjson::checkpoint_tests::{name} ... ok\n" for name in checkpoint_names)
        checkpoint_passing = checkpoint_lines + passing.replace("57 passed", "61 passed")
        for invalid in (passing, passing.replace("57 passed", "61 passed"),
                        checkpoint_passing.replace("61 passed", "60 passed"),
                        checkpoint_passing.replace("0 ignored", "1 ignored"),
                        *(checkpoint_passing.replace(line + "\n", "") for line in checkpoint_lines.splitlines())):
            log.write_text(invalid)
            with self.assertRaises(compatibility.QualificationError):
                compatibility.worker_test_count(log, requires_checkpoints=True)
        log.write_text(checkpoint_passing)
        self.assertEqual(compatibility.worker_test_count(log, requires_checkpoints=True), 61)

    def test_history_gate_requires_both_stamp_regressions_and_no_ignored_tests(self):
        log = self.root / "history.log"
        names = ("plugincraft_content_stamps_follow_history_versions_and_nothing_else",
                 "plugincraft_content_stamps_are_not_reissued_after_a_context_reset")
        lines = "".join(f"test control::tests::{name} ... ok\n" for name in names)
        passing = lines + "test result: ok. 14 passed; 0 failed; 0 ignored; 0 measured; 1 filtered out;\n"
        for invalid in (passing.replace("14 passed", "0 passed"),
                        passing.replace("0 ignored", "1 ignored"),
                        passing.replace(lines.splitlines()[0] + "\n", ""),
                        passing.replace(lines.splitlines()[1] + "\n", "")):
            log.write_text(invalid)
            with self.assertRaises(compatibility.QualificationError):
                compatibility.history_version_test_count(log)
        log.write_text(passing)
        self.assertEqual(compatibility.history_version_test_count(log), 14)

    def publication_fixture(self, version="0.24.2", plugin_version="0.4.18"):
        output = self.root / "qualified"
        output.mkdir()
        commit = "a" * 40
        candidate = {"schema": 1, "shouldRun": True, "version": version, "upstreamTag": f"v{version}",
                     "pluginVersion": plugin_version, "pluginCommit": commit, "upstreamCommit": "b" * 40,
                     "publishedAt": "2026-01-01T00:00:00Z",
                     "assetName": f"PluginCraft-v{plugin_version}-PhotoCraft-{version}-Patch-arm64.zip",
                     "stock": {"name": f"photocraft-{version}-macos-universal.dmg", "size": 99, "sha256": "c" * 64,
                         "url": f"https://github.com/storytold/photocraft/releases/download/v{version}/photocraft-{version}-macos-universal.dmg"}}
        candidate["releaseTag"] = compatibility.compatibility_tag(candidate)
        names = [candidate["assetName"], f"PhotoCraft-v{version}.patch", "VERIFICATION.md", f"PluginCraft-v{plugin_version}-PhotoCraft-{version}-source.zip"]
        for name in names:
            (output / name).write_bytes(b"Own publication inventory fixture: " + name.encode())
        report = {"schema": 1, "status": "qualified", "candidate": candidate, "passedGates": sorted(compatibility.REQUIRED_GATES),
                  "nativeCliPresent": True, "workerTestCount": 61 if compatibility.version_key(version) >= (0, 24, 3) else 57,
                  "historyVersionTestCount": 14,
                  "artifacts": [{"name": name, "size": (output / name).stat().st_size, "sha256": compatibility.sha256(output / name)} for name in names]}
        self.write_report(output, report)
        return output, report, commit

    def write_report(self, output, report):
        (output / "qualification.json").write_text(json.dumps(report))
        (output / "SHA256SUMS.txt").write_text("".join(f"{compatibility.sha256(path)}  {path.name}\n" for path in sorted(output.iterdir()) if path.name != "SHA256SUMS.txt"))

    def test_publication_refuses_post_qualification_changes_and_extra_files(self):
        output, report, commit = self.publication_fixture()
        compatibility.publication_files(output, commit)
        payload = output / report["candidate"]["assetName"]
        original = payload.read_bytes()
        payload.write_bytes(original + b"changed")
        self.write_report(output, report)
        with self.assertRaisesRegex(compatibility.QualificationError, "artifact changed"):
            compatibility.publication_files(output, commit)
        payload.write_bytes(original)
        (output / "unexpected").write_bytes(b"extra")
        self.write_report(output, report)
        with self.assertRaisesRegex(compatibility.QualificationError, "unexpected files"):
            compatibility.publication_files(output, commit)

    def test_status_alone_cannot_publish_without_every_required_gate(self):
        output, report, commit = self.publication_fixture()
        for missing in sorted(compatibility.REQUIRED_GATES):
            with self.subTest(missing=missing):
                report["passedGates"] = sorted(compatibility.REQUIRED_GATES - {missing})
                self.write_report(output, report)
                with self.assertRaisesRegex(compatibility.QualificationError, "gates did not all"):
                    compatibility.publication_files(output, commit)
        report["passedGates"] = sorted(compatibility.REQUIRED_GATES)
        for count in (0, 47, 49, 50, 56):
            with self.subTest(workerTestCount=count):
                report["workerTestCount"] = count
                self.write_report(output, report)
                with self.assertRaisesRegex(compatibility.QualificationError, "gates did not all"):
                    compatibility.publication_files(output, commit)
        report["workerTestCount"] = 57
        for count in (0, 13):
            with self.subTest(historyVersionTestCount=count):
                report["historyVersionTestCount"] = count
                self.write_report(output, report)
                with self.assertRaisesRegex(compatibility.QualificationError, "gates did not all"):
                    compatibility.publication_files(output, commit)

    def test_publication_requires_checkpoint_worker_count_for_new_baselines(self):
        output, report, commit = self.publication_fixture("0.24.3")
        compatibility.publication_files(output, commit)
        for count in (50, 57, 60):
            report["workerTestCount"] = count
            self.write_report(output, report)
            with self.assertRaisesRegex(compatibility.QualificationError, "gates did not all"):
                compatibility.publication_files(output, commit)

    def test_tilt_distortion_gate_rejects_empty_ignored_or_missing_behavior_tests(self):
        log = self.root / "tilt.log"
        for group, (minimum, names) in compatibility.TILT_DISTORTION_TESTS.items():
            passing = "".join(f"test {name} ... ok\n" for name in names)
            passing += f"test result: ok. {minimum} passed; 0 failed; 0 ignored;\n"
            log.write_text(passing)
            self.assertEqual(compatibility.tilt_distortion_test_count(log, group), minimum)
            for bad in ("test result: ok. 0 passed; 0 failed; 0 ignored;\n",
                        passing.replace("0 ignored", "1 ignored"),
                        passing.replace(f"test {names[0]} ... ok\n", "")):
                log.write_text(bad)
                with self.assertRaises(compatibility.QualificationError):
                    compatibility.tilt_distortion_test_count(log, group)

    def test_new_tilt_payload_requires_all_rendering_history_and_ui_gates(self):
        output, report, commit = self.publication_fixture("0.24.5", "0.4.22")
        required = set(compatibility.TILT_DISTORTION_TESTS) | {"tilt-distortion-test-count"}
        report["tiltDistortionTestCounts"] = {group: minimum for group, (minimum, _) in compatibility.TILT_DISTORTION_TESTS.items()}
        for missing in required:
            report["passedGates"] = sorted(compatibility.REQUIRED_GATES | (required - {missing}))
            self.write_report(output, report)
            with self.assertRaisesRegex(compatibility.QualificationError, "Tilt-Shift distortion gates"):
                compatibility.publication_files(output, commit)
        report["passedGates"] = sorted(compatibility.REQUIRED_GATES | required)
        self.write_report(output, report)
        compatibility.publication_files(output, commit)
        report["tiltDistortionTestCounts"]["tilt-distortion-algo"] = 0
        self.write_report(output, report)
        with self.assertRaisesRegex(compatibility.QualificationError, "Tilt-Shift distortion gates"):
            compatibility.publication_files(output, commit)

    def test_compact_tilt_controls_require_the_canvas_keyboard_and_native_dock_cases(self):
        log = self.root / "compact-tilt.log"
        _, old_names = compatibility.TILT_DISTORTION_TESTS["tilt-distortion-ui"]
        old = "".join(f"test {name} ... ok\n" for name in old_names)
        log.write_text(old + "test result: ok. 3 passed; 0 failed; 0 ignored;\n")
        self.assertEqual(compatibility.tilt_distortion_test_count(log, "tilt-distortion-ui"), 3)
        with self.assertRaises(compatibility.QualificationError):
            compatibility.tilt_distortion_test_count(log, "tilt-distortion-ui", compact_controls=True)
        passing = old + "".join(f"test {name} ... ok\n" for name in compatibility.TILT_CONTROL_UI_TESTS)
        passing += "test result: ok. 6 passed; 0 failed; 0 ignored;\n"
        log.write_text(passing)
        self.assertEqual(compatibility.tilt_distortion_test_count(log, "tilt-distortion-ui", compact_controls=True), 6)
        for name in compatibility.TILT_CONTROL_UI_TESTS:
            log.write_text(passing.replace(f"test {name} ... ok\n", ""))
            with self.assertRaises(compatibility.QualificationError):
                compatibility.tilt_distortion_test_count(log, "tilt-distortion-ui", compact_controls=True)

    def test_compact_controls_publication_keeps_the_older_payload_contract(self):
        self.assertFalse(compatibility.requires_tilt_controls({"version": "0.24.5", "pluginVersion": "0.4.23"}))
        self.assertFalse(compatibility.requires_tilt_controls({"version": "0.24.6", "pluginVersion": "0.4.22"}))
        self.assertTrue(compatibility.requires_tilt_controls({"version": "0.24.6", "pluginVersion": "0.4.23"}))
        output, report, commit = self.publication_fixture("0.24.6", "0.4.23")
        report["passedGates"] = sorted(compatibility.REQUIRED_GATES | set(compatibility.TILT_DISTORTION_TESTS) | {"tilt-distortion-test-count"})
        report["tiltDistortionTestCounts"] = {group: minimum for group, (minimum, _) in compatibility.TILT_DISTORTION_TESTS.items()}
        self.write_report(output, report)
        with self.assertRaisesRegex(compatibility.QualificationError, "compact Tilt-Shift controls"):
            compatibility.publication_files(output, commit)
        report["tiltDistortionTestCounts"]["tilt-distortion-ui"] = 6
        self.write_report(output, report)
        compatibility.publication_files(output, commit)

    def publication_context(self, service, commit):
        from contextlib import ExitStack
        stack = ExitStack()
        stack.enter_context(patch.dict(os.environ, {"GITHUB_REPOSITORY": compatibility.PROJECT,
            "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": commit, "GH_TOKEN": "own-nonsecret-test-value"}))
        stack.enter_context(patch.object(compatibility, "api", side_effect=service.api))
        stack.enter_context(patch.object(compatibility, "command_output", return_value=commit))
        stack.enter_context(patch.object(compatibility.urllib.request, "build_opener", return_value=service))
        return stack

    def test_fresh_reference_precedes_draft_and_publication_retries_are_immutable(self):
        output, report, commit = self.publication_fixture()
        service = OwnReleaseService()
        with self.publication_context(service, commit):
            compatibility.publish(self.root, output)
            uploads = service.upload_count
            compatibility.publish(self.root, output)
        expected = {path.name: "sha256:" + compatibility.sha256(path) for path in output.iterdir()}
        self.assertEqual(service.public_snapshots, [expected])
        self.assertFalse(service.release["draft"])
        self.assertEqual(service.release["make_latest"], "false")
        self.assertEqual(service.upload_count, uploads)
        self.assertTrue(service.draft_saw_reference)
        self.assertEqual(service.refs, {report["candidate"]["releaseTag"]: commit})
        self.assertEqual(service.reference_creations, 1)

    def test_wrong_existing_reference_or_creation_conflict_stops_before_any_release(self):
        output, report, commit = self.publication_fixture()
        tag = report["candidate"]["releaseTag"]
        for conflict in (False, True):
            with self.subTest(creation_conflict=conflict):
                service = OwnReleaseService(ref_conflict=conflict)
                if not conflict:
                    service.refs[tag] = "d" * 40
                before = dict(service.refs)
                with self.publication_context(service, commit):
                    with self.assertRaisesRegex(compatibility.QualificationError, "another source|creation conflict"):
                        compatibility.publish(self.root, output)
                self.assertEqual(service.refs, before)
                self.assertIsNone(service.release)
                self.assertEqual(service.upload_count, 0)
                self.assertEqual(service.public_snapshots, [])

    def test_same_version_rebuilt_stock_or_source_gets_a_new_qualification(self):
        row = self.baseline("0.24.2", b"own reviewed source patch")
        official_asset = {"name": "photocraft-0.24.2-macos-universal.dmg", "state": "uploaded", "size": 99,
            "digest": "sha256:" + "b" * 64,
            "browser_download_url": "https://github.com/storytold/photocraft/releases/download/v0.24.2/photocraft-0.24.2-macos-universal.dmg"}
        official = {"tag_name": "v0.24.2", "draft": False, "prerelease": False,
                    "published_at": "2026-01-01T00:00:00Z", "assets": [official_asset]}
        published = []
        upstream_commit = "c" * 40
        def own_api(path, **_):
            if path == f"/repos/{compatibility.PROJECT}":
                return {"private": False}
            if path == f"/repos/{compatibility.UPSTREAM}/releases/tags/v0.24.2":
                return official
            raise AssertionError(path)
        def discover():
            with patch.object(compatibility, "api", side_effect=own_api), \
                 patch.object(compatibility, "registry", return_value=[row]), \
                 patch.object(compatibility, "plugin_version", return_value="0.4.18"), \
                 patch.object(compatibility, "command_output", return_value="a" * 40), \
                 patch.object(compatibility, "tag_commit", return_value=upstream_commit), \
                 patch.object(compatibility, "releases", side_effect=lambda _: iter(published)), \
                 patch.object(compatibility, "download", side_effect=AssertionError("Discovery must not download stock")):
                return compatibility.discover(self.root, "0.24.2", self.root / "candidate.json", False)
        first = discover()
        def published_release(tag):
            return {"tag_name": tag, "draft": False, "prerelease": False, "published_at": "2026-01-01T00:00:00Z",
                "assets": [{"name": first["assetName"], "state": "uploaded", "size": 42, "digest": "sha256:" + "d" * 64,
                    "browser_download_url": f"https://github.com/{compatibility.PROJECT}/releases/download/{tag}/{first['assetName']}"}]}
        # A normal release with an identical filename does not identify the official build.
        published.append(published_release("v0.4.18"))
        self.assertTrue(discover()["shouldRun"])
        published.append(published_release(first["releaseTag"]))
        self.assertFalse(discover()["shouldRun"])
        official_asset["digest"] = "sha256:" + "e" * 64
        rebuilt_stock = discover()
        self.assertTrue(rebuilt_stock["shouldRun"])
        self.assertNotEqual(rebuilt_stock["releaseTag"], first["releaseTag"])
        official_asset["digest"] = "sha256:" + "b" * 64
        upstream_commit = "f" * 40
        rebuilt_source = discover()
        self.assertTrue(rebuilt_source["shouldRun"])
        self.assertNotEqual(rebuilt_source["releaseTag"], first["releaseTag"])

    def test_publication_recomputes_build_identity_from_qualified_stock(self):
        output, report, commit = self.publication_fixture()
        report["candidate"]["stock"]["sha256"] = "f" * 64
        self.write_report(output, report)
        with self.assertRaisesRegex(compatibility.QualificationError, "release tag"):
            compatibility.publication_files(output, commit)

    def test_corrupt_uploaded_asset_never_exposes_a_public_compatibility_release(self):
        output, _, commit = self.publication_fixture()
        service = OwnReleaseService(corrupt_upload=True)
        with self.publication_context(service, commit):
            with self.assertRaisesRegex(compatibility.QualificationError, "fingerprint differs"):
                compatibility.publish(self.root, output)
        self.assertTrue(service.release["draft"])
        self.assertEqual(service.public_snapshots, [])

    def test_release_archive_must_preserve_executable_modes_and_reject_case_aliases(self):
        app = self.root / "Own.app"
        app.mkdir()
        executable = app / "run"
        executable.write_bytes(b"own executable fixture")
        executable.chmod(0o755)
        archive = self.root / "own.zip"
        def write_zip(mode, alias=False):
            with zipfile.ZipFile(archive, "w") as package:
                info = zipfile.ZipInfo("Own.app/run")
                info.external_attr = (stat.S_IFREG | mode) << 16
                package.writestr(info, executable.read_bytes())
                if alias:
                    info = zipfile.ZipInfo("Own.app/RUN")
                    info.external_attr = (stat.S_IFREG | mode) << 16
                    package.writestr(info, executable.read_bytes())
        write_zip(0o755)
        compatibility.verify_zip(archive, app)
        write_zip(0o644)
        with self.assertRaisesRegex(compatibility.QualificationError, "differs"):
            compatibility.verify_zip(archive, app)
        write_zip(0o755, alias=True)
        with self.assertRaisesRegex(compatibility.QualificationError, "Duplicate"):
            compatibility.verify_zip(archive, app)

    def test_official_asset_name_cannot_override_wrong_origin_or_missing_digest(self):
        asset = {"name": "photocraft-0.24.2-macos-universal.dmg", "state": "uploaded", "size": 99,
                 "digest": "sha256:" + "b" * 64,
                 "browser_download_url": "https://github.com/storytold/photocraft/releases/download/v0.24.2/photocraft-0.24.2-macos-universal.dmg"}
        self.assertEqual(compatibility.stock_asset({"assets": [asset]}, "0.24.2")["size"], 99)
        asset["browser_download_url"] = asset["browser_download_url"].replace("storytold", "someone-else")
        with self.assertRaises(compatibility.QualificationError):
            compatibility.stock_asset({"assets": [asset]}, "0.24.2")
        del asset["digest"]
        with self.assertRaises(compatibility.QualificationError):
            compatibility.stock_asset({"assets": [asset]}, "0.24.2")


if __name__ == "__main__":
    unittest.main()
