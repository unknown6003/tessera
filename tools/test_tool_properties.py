#!/usr/bin/env python3
"""Seeded property and edge-case tests for the pure CI and release helpers.

Run: PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest tools/test_tool_properties.py
Also picked up by: python3 -m unittest discover -s tools -p 'test_*.py'

Covers tools/analyze_scan_performance.py (nearest-rank p99 and inventory rules),
tools/validate_release.py (0.x.x policy), and ci/common.py (signed evidence,
policy hash, build environment). Nothing here needs macOS, Xcode or the network.
"""
import copy
import importlib.util
import json
import math
import os
import random
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SEED = 20261210
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from ci import common  # noqa: E402
from tools import run_bounded  # noqa: E402


def load(name, relative):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


scan = load("tessera_analyze_scan_performance", "tools/analyze_scan_performance.py")
release = load("tessera_validate_release", "tools/validate_release.py")
KEY = bytes(range(32))


def trial(cohort, index, **overrides):
    row = {"id": "%s-%04d" % (cohort, index), "durationMS": 1000.0, "outcome": "complete", "countsMatch": True,
           "coverageGaps": 0, "providerReads": 0, "sourceClass": "local_internal", "longestHeartbeatMS": 50}
    row.update(overrides)
    return row


def nearest_rank(values, quantile):
    ordered = sorted(values)
    return ordered[math.ceil(quantile * len(ordered)) - 1]


class ScanSummaryTests(unittest.TestCase):
    def test_p99_is_nearest_rank_and_order_independent(self):
        rng = random.Random(SEED)
        for _ in range(60):
            cohorts = {}
            rows = []
            for name in ("mixed", "wide", "deep"):
                durations = [rng.choice([rng.random() * 5000, rng.random() * 300_000]) for _ in range(rng.randrange(100, 160))]
                cohorts[name] = durations
                rows += [trial(name, i, durationMS=d, longestHeartbeatMS=rng.randrange(0, 600)) for i, d in enumerate(durations)]
            first = scan.summarize(rows)
            rng.shuffle(rows)
            self.assertEqual(scan.summarize(rows), first)
            for name, durations in cohorts.items():
                entry = first[name]
                self.assertEqual(entry["samples"], len(durations))
                self.assertEqual(entry["empiricalP99MS"], nearest_rank(durations, 0.99))
                self.assertEqual(entry["maxMS"], max(durations))
                self.assertEqual(entry["over120Seconds"], sum(d > 120_000 for d in durations))
                self.assertEqual(entry["goalMetForThisCohort"], nearest_rank(durations, 0.99) <= 120_000)
                self.assertLessEqual(entry["empiricalP99MS"], entry["maxMS"])

    def test_small_samples_never_claim_p99_or_the_goal(self):
        for count in (1, 2, 50, 99):
            report = scan.summarize([trial("tiny", i) for i in range(count)])
            self.assertIsNone(report["tiny"]["empiricalP99MS"])
            self.assertFalse(report["tiny"]["goalMetForThisCohort"])
        report = scan.summarize([trial("full", i) for i in range(100)])
        self.assertEqual(report["full"]["empiricalP99MS"], 1000.0)
        self.assertTrue(report["full"]["goalMetForThisCohort"])

    def test_every_failure_kind_blocks_the_goal(self):
        bad = [{"outcome": "partial"}, {"countsMatch": False}, {"coverageGaps": 1}, {"providerReads": 1},
               {"sourceClass": "cloud"}, {"sourceClass": "network_share"}, {"sourceClass": ""}]
        for override in bad:
            with self.subTest(override=override):
                rows = [trial("c", i) for i in range(99)] + [trial("c", 99, **override)]
                entry = scan.summarize(rows)["c"]
                self.assertFalse(entry["goalMetForThisCohort"])
                self.assertEqual(entry["failedOrPartial"] + entry["cloudRemoteOrUnknown"], 1)

    def test_goal_threshold_is_exactly_120_seconds(self):
        slow = [trial("c", i, durationMS=120_000) for i in range(100)]
        self.assertTrue(scan.summarize(slow)["c"]["goalMetForThisCohort"])
        slow[0]["durationMS"] = slow[1]["durationMS"] = 120_001
        entry = scan.summarize(slow)["c"]
        self.assertFalse(entry["goalMetForThisCohort"])
        self.assertEqual(entry["over120Seconds"], 2)
        self.assertEqual(entry["empiricalP99MS"], 120_001)

    def test_invalid_input_is_rejected(self):
        good = [trial("c", i) for i in range(100)]
        with self.assertRaises(ValueError):
            scan.summarize([])
        with self.assertRaises(ValueError):
            scan.summarize(good + [trial("c", 5)])
        for duration in (-1, float("nan"), float("inf"), True, "5", None, [1]):
            with self.subTest(duration=duration), self.assertRaises(ValueError):
                scan.summarize([trial("c", 0, durationMS=duration)])
        for floor in (0, 1, 99, -5):
            with self.subTest(floor=floor), self.assertRaises(ValueError):
                scan.summarize(good, expected_per_cohort=floor)
        ids = [row["id"] for row in good]
        self.assertEqual(scan.summarize(good, expected_ids=ids)["c"]["samples"], 100)
        with self.assertRaises(ValueError):
            scan.summarize(good, expected_ids=ids[:-1])
        with self.assertRaises(ValueError):
            scan.summarize(good, expected_ids=ids + ["c-9999"])
        with self.assertRaises(ValueError):
            scan.summarize(good, expected_ids=ids[:-1] + ["other-0001"])


class ReleasePolicyTests(unittest.TestCase):
    def test_zero_major_versions_pass(self):
        rng = random.Random(SEED)
        for _ in range(200):
            minor, patch, build = rng.randrange(0, 1000), rng.randrange(0, 1000), rng.randrange(1, 100_000)
            version = "0.%d.%d" % (minor, patch)
            release.validate(version, str(build))
            release.validate(version, str(build), "v" + version)

    def test_other_majors_malformed_versions_and_builds_fail(self):
        rng = random.Random(SEED)
        for major in (1, 2, 10, 99):
            with self.assertRaises(ValueError):
                release.validate("%d.%d.%d" % (major, rng.randrange(9), rng.randrange(9)), "1")
        for version in ("", "0", "0.1", "0.1.2.3", "0.01.2", "0.1.02", "00.1.2", "0.1.2-beta", "0.1.2+5", " 0.1.2", "0.1.x", "v0.1.2", "0.-1.2"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                release.validate(version, "1")
        for build in ("", "0", "01", "-3", "1.5", "a", " 4", "4 ", "1e3"):
            with self.subTest(build=build), self.assertRaises(ValueError):
                release.validate("0.2.3", build)
        for tag in ("0.2.3", "v0.2.4", "v0.2", "V0.2.3", ""):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                release.validate("0.2.3", "15", tag)


def web_report(**overrides):
    steps = [{"name": name, "result": "success"} for name in sorted(common.REQUIRED_STEPS["web"])]
    report = {"revision": "a" * 40, "lane": "web", "policy": "p" * 64, "result": "success", "steps": steps,
              "finishedAt": time.time() - 60}
    report.update(overrides)
    return report


def native_report(**cohort_overrides):
    report = web_report(lane="native")
    report["steps"] = [{"name": name, "result": "success"} for name in sorted(common.REQUIRED_STEPS["native"])]
    cohort = {"samples": 100, "goalMetForThisCohort": True, "failedOrPartial": 0, "cloudRemoteOrUnknown": 0, "longestHeartbeatMS": 120}
    cohort.update(cohort_overrides)
    report["performance"] = {"cohorts": {name: dict(cohort) for name in ("mixed20k", "wide100k", "deep420", "unicode2k")}}
    return report


class SignedEvidenceTests(unittest.TestCase):
    def check(self, report, key=KEY, revision="a" * 40, lane="web", policy="p" * 64):
        return common.verify(common.seal(report, key), key, revision, lane, policy)

    def test_valid_reports_verify_for_both_lanes(self):
        report = web_report()
        self.assertEqual(self.check(report), report)
        native = native_report()
        self.assertEqual(self.check(native, lane="native"), native)

    def test_seal_is_independent_of_key_order_and_rejects_non_finite_numbers(self):
        rng = random.Random(SEED)
        for _ in range(100):
            items = [("k%d" % i, rng.choice([1, "x", None, True, [1, 2], {"z": 1, "a": 2}])) for i in range(rng.randrange(1, 8))]
            shuffled = list(items)
            rng.shuffle(shuffled)
            self.assertEqual(common.seal(dict(items), KEY), common.seal(dict(shuffled), KEY))
        for bad in (float("nan"), float("inf")):
            with self.assertRaises(ValueError):
                common.seal({"x": bad}, KEY)

    def test_any_change_after_signing_is_detected(self):
        rng = random.Random(SEED)
        envelope = common.seal(web_report(), KEY)
        self.assertEqual(common.verify(envelope, KEY, "a" * 40, "web", "p" * 64)["lane"], "web")
        for _ in range(60):
            tampered = copy.deepcopy(envelope)
            target = rng.choice(["revision", "lane", "policy", "result", "finishedAt", "steps"])
            if target == "steps":
                tampered["report"]["steps"][rng.randrange(len(tampered["report"]["steps"]))]["result"] = "failure"
            elif target == "finishedAt":
                tampered["report"]["finishedAt"] += 1
            else:
                tampered["report"][target] = "changed"
            with self.assertRaises(ValueError):
                common.verify(tampered, KEY, "a" * 40, "web", "p" * 64)
        flipped = copy.deepcopy(envelope)
        flipped["signature"] = ("0" if flipped["signature"][0] != "0" else "1") + flipped["signature"][1:]
        with self.assertRaises(ValueError):
            common.verify(flipped, KEY, "a" * 40, "web", "p" * 64)
        with self.assertRaises(ValueError):
            common.verify(envelope, bytes(reversed(KEY)), "a" * 40, "web", "p" * 64)

    def test_key_length_and_expected_identity_are_enforced(self):
        envelope = common.seal(web_report(), KEY)
        for short in (b"", KEY[:31], KEY + b"x"):
            with self.assertRaises(ValueError):
                common.verify(envelope, short, "a" * 40, "web", "p" * 64)
        for revision, lane, policy in (("b" * 40, "web", "p" * 64), ("a" * 40, "native", "p" * 64), ("a" * 40, "web", "q" * 64)):
            with self.assertRaises(ValueError):
                common.verify(envelope, KEY, revision, lane, policy)

    def test_step_set_must_match_the_lane_exactly(self):
        base = web_report()
        missing = web_report(steps=base["steps"][1:])
        extra = web_report(steps=base["steps"] + [{"name": "bonus", "result": "success"}])
        duplicate = web_report(steps=base["steps"] + [dict(base["steps"][0])])
        failed = copy.deepcopy(base)
        failed["steps"][3]["result"] = "failure"
        for report in (missing, extra, duplicate, failed, web_report(steps=[]), web_report(result="failure")):
            with self.assertRaises(ValueError):
                self.check(report)
        wrong_lane = web_report(lane="native")
        with self.assertRaises(ValueError):
            self.check(wrong_lane, lane="native")

    def test_evidence_age_window(self):
        now = time.time()
        for age, ok in ((0, True), (3600, True), (7 * 86400 - 5, True), (7 * 86400 + 5, False), (-120, False), (30 * 86400, False)):
            with self.subTest(age=age):
                report = web_report(finishedAt=now - age)
                if ok:
                    self.check(report)
                else:
                    with self.assertRaises(ValueError):
                        self.check(report)
        with self.assertRaises(ValueError):
            self.check({k: v for k, v in web_report().items() if k != "finishedAt"})

    def test_native_performance_must_qualify_every_cohort(self):
        self.check(native_report(), lane="native")
        for override in ({"samples": 99}, {"samples": 101}, {"goalMetForThisCohort": False}, {"failedOrPartial": 1},
                         {"cloudRemoteOrUnknown": 1}, {"longestHeartbeatMS": 501}):
            with self.subTest(override=override), self.assertRaises(ValueError):
                self.check(native_report(**override), lane="native")
        short = native_report()
        del short["performance"]["cohorts"]["deep420"]
        extra = native_report()
        extra["performance"]["cohorts"]["bonus"] = dict(extra["performance"]["cohorts"]["mixed20k"])
        missing_flag = native_report()
        del missing_flag["performance"]["cohorts"]["mixed20k"]["goalMetForThisCohort"]
        for report in (short, extra, missing_flag, {**native_report(), "performance": {}}):
            with self.assertRaises(ValueError):
                self.check(report, lane="native")


class RecipeAndEnvironmentTests(unittest.TestCase):
    def make_tree(self, directory):
        for name in common.RECIPE_FILES:
            path = Path(directory) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("# %s\n" % name)

    def test_recipe_files_exist_in_the_repository(self):
        for name in common.RECIPE_FILES:
            self.assertTrue((ROOT / name).is_file(), name)
        self.assertEqual(len(set(common.RECIPE_FILES)), len(common.RECIPE_FILES))

    def test_policy_hash_changes_with_any_byte_of_any_recipe_file(self):
        rng = random.Random(SEED)
        with tempfile.TemporaryDirectory() as temp:
            self.make_tree(temp)
            baseline = common.policy_hash(temp)
            self.assertEqual(common.policy_hash(temp), baseline)
            self.assertRegex(baseline, r"^[0-9a-f]{64}$")
            for name in rng.sample(common.RECIPE_FILES, len(common.RECIPE_FILES)):
                path = Path(temp) / name
                original = path.read_bytes()
                path.write_bytes(original + b" ")
                self.assertNotEqual(common.policy_hash(temp), baseline, name)
                path.write_bytes(original)
                self.assertEqual(common.policy_hash(temp), baseline)

    def test_policy_hash_binds_content_to_path(self):
        with tempfile.TemporaryDirectory() as temp:
            self.make_tree(temp)
            baseline = common.policy_hash(temp)
            a, b = (Path(temp) / common.RECIPE_FILES[0]), (Path(temp) / common.RECIPE_FILES[1])
            a_bytes, b_bytes = a.read_bytes(), b.read_bytes()
            a.write_bytes(b_bytes)
            b.write_bytes(a_bytes)
            self.assertNotEqual(common.policy_hash(temp), baseline)

    def test_policy_hash_requires_every_recipe_file(self):
        with tempfile.TemporaryDirectory() as temp:
            self.make_tree(temp)
            (Path(temp) / common.RECIPE_FILES[-1]).unlink()
            with self.assertRaises(OSError):
                common.policy_hash(temp)

    def test_build_environment_passes_only_allowed_variables(self):
        secrets = {"GITHUB_TOKEN": "t", "GH_TOKEN": "t", "AWS_SECRET_ACCESS_KEY": "t", "POSTHOG_API_KEY": "t",
                   "APPLE_ID_PASSWORD": "t", "CODE_SIGN_IDENTITY": "t", "SPARKLE_PRIVATE_KEY": "t", "NPM_TOKEN": "t"}
        allowed = {"PATH": "/usr/bin", "HOME": "/h", "USER": "u", "LOGNAME": "u", "TMPDIR": "/t", "DEVELOPER_DIR": "/d", "LANG": "C", "LC_ALL": "C"}
        with mock.patch.dict(os.environ, {**secrets, **allowed}, clear=True):
            env = common.build_environment("job123456789")
        self.assertEqual({k: v for k, v in env.items() if k in allowed}, allowed)
        for key in secrets:
            self.assertNotIn(key, env)
        self.assertEqual(env["SO_CI_JOB"], "job123456789")
        self.assertEqual(env["TEST_RUNNER_SO_CI_JOB"], "job123456789")
        self.assertEqual((env["CI"], env["SO_CI"], env["TEST_RUNNER_SO_CI"], env["GIT_TERMINAL_PROMPT"]), ("1", "1", "1", "0"))
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertNotIn("PATH", common.build_environment("x"))

    def test_write_json_is_atomic_and_rejects_non_finite_values(self):
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "report.json"
            common.write_json(target, {"a": [1, 2, {"b": None}]})
            self.assertEqual(json.loads(target.read_text()), {"a": [1, 2, {"b": None}]})
            self.assertTrue(target.read_text().endswith("\n"))
            self.assertEqual(os.listdir(temp), ["report.json"])
            with self.assertRaises(ValueError):
                common.write_json(target, {"x": float("nan")})
            self.assertEqual(json.loads(target.read_text()), {"a": [1, 2, {"b": None}]}, "failed write keeps the old file")
            self.assertEqual(os.listdir(temp), ["report.json"], "no temporary file is left behind")

    def test_signal_owned_group_reports_a_gone_group_without_error(self):
        process = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True)
        process.wait()
        self.assertFalse(run_bounded.signal_owned_group(process.pid, signal.SIGTERM))

    def test_signal_owned_group_signals_a_live_group(self):
        process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        try:
            self.assertTrue(run_bounded.signal_owned_group(process.pid, signal.SIGTERM))
            self.assertEqual(process.wait(timeout=10), -signal.SIGTERM)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


class LocalXcodeHelperTests(unittest.TestCase):
    def test_dry_run_uses_persistent_cache_paths_and_optional_jobs(self):
        script = ROOT / "tools/xcode-local.sh"
        env = os.environ.copy()
        env["TESSERA_CACHE_DIR"] = "/tmp/tessera-test-cache"
        env["TESSERA_XCODE_JOBS"] = "2"
        env.pop("TESSERA_DERIVED_DATA", None)
        env.pop("TESSERA_SPM_CACHE", None)
        result = subprocess.run(
            ["bash", str(script), "--dry-run", "build", "Release", "--", "-quiet"],
            capture_output=True, text=True, timeout=30, cwd=str(ROOT), env=env,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        args = result.stdout.splitlines()
        self.assertEqual(args[0], "xcodebuild")
        self.assertEqual(args[args.index("-derivedDataPath") + 1], "/tmp/tessera-test-cache/DerivedData")
        self.assertEqual(args[args.index("-clonedSourcePackagesDirPath") + 1], "/tmp/tessera-test-cache/spm")
        self.assertEqual(args[args.index("-configuration") + 1], "Release")
        self.assertEqual(args[args.index("-jobs") + 1], "2")
        self.assertIn("build", args)
        self.assertEqual(args[-1], "-quiet")

    def test_invalid_action_exits_nonzero(self):
        result = subprocess.run(
            ["bash", str(ROOT / "tools/xcode-local.sh"), "--dry-run", "deploy"],
            capture_output=True, text=True, timeout=30, cwd=str(ROOT),
        )
        self.assertEqual(result.returncode, 2)


class BrandGeometryTests(unittest.TestCase):
    def test_node_property_suite_passes(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed")
        result = subprocess.run([node, "--test", str(ROOT / "tools/brand-properties.mjs")], capture_output=True, text=True,
                                timeout=120, cwd=str(ROOT))
        self.assertEqual(result.returncode, 0, result.stdout[-2000:] + result.stderr[-2000:])
        # Node picks the reporter by version: TAP ("# fail 0") before v23, spec ("ℹ fail 0") from v23.
        self.assertRegex(result.stdout, r"(?m)^[#ℹ] pass [1-9]")
        self.assertRegex(result.stdout, r"(?m)^[#ℹ] fail 0$")


if __name__ == "__main__":
    unittest.main()
