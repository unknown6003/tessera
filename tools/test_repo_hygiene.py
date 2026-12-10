#!/usr/bin/env python3
"""Deterministic repo hygiene gate. Zero dependencies, runs on macOS and Linux.

Run: PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest tools/test_repo_hygiene.py
Or:  tools/check-hygiene.sh

Checks every tracked file by type (Python, shell, JS, JSON), blocks tracked
credentials, and self-tests each detector with seeded edge cases so the gate
cannot silently stop catching what it claims to catch.
"""
import ast
import json
import os
import random
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SEED = 20261210
TOOL_TIMEOUT = 120

# ---- Per-repo configuration -------------------------------------------------
# Vendored or generated trees that are not ours to lint.
VENDORED_PREFIXES = ("node_modules/", "Vendor/", "vendor/", "third_party/")
# Tracked .json files that legitimately contain comments (parsed as JSONC).
JSONC_JSON_FILES = {"web/tsconfig.json"}
# Tracked files exempt from the forbidden-file rule: path -> reason.
FORBIDDEN_ALLOWLIST = {}
# Workflow-referenced script roots.
WORKFLOW_SCRIPT_ROOTS = ("scripts", "Scripts", "ci", "tools", "web/scripts")
# -----------------------------------------------------------------------------

_KEY_HEADER = "-----BEGIN " + r"(?:[A-Z]+ )?" + "PRIVATE" + " KEY-----"
SECRET_PATTERNS = {
    "private key block": re.compile(_KEY_HEADER),
    "GitHub token": re.compile("gh" + r"[pousr]_[A-Za-z0-9]{36,}"),
    "Stripe live key": re.compile("sk" + "_live_" + r"[0-9A-Za-z]{16,}"),
    "AWS access key id": re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"),
    "Slack token": re.compile("xox" + r"[baprs]-[0-9A-Za-z-]{20,}"),
    "Google API key": re.compile("AI" + r"za[0-9A-Za-z_-]{35}"),
    "PostHog personal API key": re.compile("ph" + r"x_[A-Za-z0-9]{20,}"),
}
FORBIDDEN_SUFFIXES = (
    ".p12", ".pfx", ".cer", ".mobileprovision", ".provisionprofile",
    ".keystore", ".jks", ".p8", ".key",
)
FORBIDDEN_NAMES = {
    "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".netrc", ".htpasswd",
    "credentials.json", "service-account.json", "serviceaccount.json",
}
ENV_SAFE_SUFFIXES = (".example", ".sample", ".template", ".dist")
JUNK_PARTS = ("__pycache__/", ".DS_Store", "/DerivedData/", "xcuserdata/", "/.build/")
JUNK_SUFFIXES = (".pyc", ".pyo")
CONFLICT_MARKER = re.compile(r"^(<{7}|>{7})( |$)", re.M)
SHELL_SUFFIXES = (".sh", ".bash")
JS_SUFFIXES = (".js", ".mjs", ".cjs")


# ---- Helpers ----------------------------------------------------------------
WALK_SKIP = {".git", "node_modules", "__pycache__", ".build", "DerivedData", "build", "dist"}


def tracked_files():
    """Tracked files from git; a plain tree walk when run from a source archive."""
    files = None
    try:
        top = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, check=True, timeout=TOOL_TIMEOUT).stdout.strip()
        if Path(top).resolve() == ROOT:
            out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"],
                                 capture_output=True, check=True, timeout=TOOL_TIMEOUT).stdout
            files = [p for p in out.decode("utf-8").split("\0") if p]
    except (OSError, subprocess.CalledProcessError):
        pass
    if files is None:
        files = []
        for base, dirs, names in os.walk(ROOT):
            dirs[:] = [d for d in dirs if d not in WALK_SKIP]
            files += [os.path.relpath(os.path.join(base, n), ROOT).replace(os.sep, "/") for n in names]
    return sorted(p for p in files if (ROOT / p).is_file())


def is_vendored(path):
    return path.startswith(VENDORED_PREFIXES) or "/node_modules/" in path or path.endswith(".min.js")


def files_with(suffixes):
    return [p for p in tracked_files() if p.endswith(suffixes) and not is_vendored(p)]


def run(cmd, **kwargs):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=TOOL_TIMEOUT, cwd=str(ROOT), **kwargs)


def forbidden_reason(path):
    """Return why a tracked path must not exist, or None."""
    if path in FORBIDDEN_ALLOWLIST:
        return None
    name = path.rsplit("/", 1)[-1].lower()
    if name == ".env" or (name.startswith(".env.") and not name.endswith(ENV_SAFE_SUFFIXES)):
        return "environment file"
    private_ssh = name.startswith(("id_rsa", "id_ed25519")) and not name.endswith(".pub")
    if name in FORBIDDEN_NAMES or private_ssh:
        return "credential file"
    if name.endswith(FORBIDDEN_SUFFIXES):
        return "keystore, certificate, key, or provisioning file"
    return None


def junk_reason(path):
    probe = "/" + path
    if path.endswith(JUNK_SUFFIXES) or any(part in probe for part in JUNK_PARTS):
        return "build or editor junk"
    return None


PUBLIC_PEM_LABELS = {"CERTIFICATE", "PUBLIC KEY", "RSA PUBLIC KEY", "EC PUBLIC KEY"}


def pem_is_public_only(text):
    """True when the text holds at least one PEM block and every block is public."""
    labels = re.findall(r"-----BEGIN ([A-Z0-9 ]+)-----", text)
    return bool(labels) and all(label in PUBLIC_PEM_LABELS for label in labels)


def read_text(path, limit=2_000_000):
    """Return file text, or None for binary or oversized files."""
    full = ROOT / path
    if full.stat().st_size > limit:
        return None
    data = full.read_bytes()
    if b"\0" in data[:8192]:
        return None
    return data.decode("utf-8", errors="replace")


def find_secret(text):
    for label, pattern in SECRET_PATTERNS.items():
        if pattern.search(text):
            return label
    return None


def strip_jsonc(text):
    """Remove // and /* */ comments plus trailing commas, respecting strings."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1])
            i = j + 1
        elif text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
        else:
            if c in "}]":  # drop a trailing comma; string tokens never equal ","
                k = len(out) - 1
                while k >= 0 and out[k].isspace():
                    k -= 1
                if k >= 0 and out[k] == ",":
                    del out[k]
            out.append(c)
            i += 1
    return "".join(out)


def reject_duplicate_keys(pairs):
    keys = [k for k, _ in pairs]
    dupes = sorted({k for k in keys if keys.count(k) > 1})
    if dupes:
        raise ValueError("duplicate keys: " + ", ".join(dupes))
    return dict(pairs)


def load_json(text, jsonc=False):
    return json.loads(strip_jsonc(text) if jsonc else text, object_pairs_hook=reject_duplicate_keys)


# ---- Tracked-file gates -----------------------------------------------------
class TrackedFileGates(unittest.TestCase):
    def test_tracked_files_found(self):
        self.assertGreater(len(tracked_files()), 10, "git ls-files returned too few files")

    def test_python_files_parse(self):
        files = files_with((".py",))
        self.assertTrue(files, "no tracked Python files found")
        for path in files:
            with self.subTest(path=path):
                ast.parse((ROOT / path).read_bytes(), filename=path)

    def test_python_files_pass_ruff_fatal_rules(self):
        ruff = shutil.which("ruff")
        if not ruff:
            self.skipTest("ruff is not installed")
        files = files_with((".py",))
        result = run([ruff, "check", "--isolated", "--no-cache", "--select", "E9,F63,F7,F82", "--", *files])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_shell_files_have_valid_syntax(self):
        bash = shutil.which("bash")
        self.assertIsNotNone(bash, "bash is required")
        for path in files_with(SHELL_SUFFIXES):
            with self.subTest(path=path):
                result = run([bash, "-n", path])
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_shell_files_pass_shellcheck_errors(self):
        shellcheck = shutil.which("shellcheck")
        if not shellcheck:
            self.skipTest("shellcheck is not installed")
        files = files_with(SHELL_SUFFIXES)
        result = run([shellcheck, "-S", "error", *files])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_shell_files_have_shebang_and_unix_line_endings(self):
        for path in files_with(SHELL_SUFFIXES):
            with self.subTest(path=path):
                data = (ROOT / path).read_bytes()
                self.assertTrue(data.startswith(b"#!"), "missing shebang")
                self.assertNotIn(b"\r", data, "CRLF line endings break bash")

    def test_javascript_files_pass_node_check(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("node is not installed")
        for path in files_with(JS_SUFFIXES):
            with self.subTest(path=path):
                result = run([node, "--check", path])
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_json_files_parse_without_duplicate_keys(self):
        files = [p for p in tracked_files() if p.endswith(".json") and not is_vendored(p)]
        self.assertTrue(files, "no tracked JSON files found")
        for path in files:
            with self.subTest(path=path):
                text = (ROOT / path).read_text(encoding="utf-8")
                load_json(text, jsonc=path in JSONC_JSON_FILES)

    def test_no_forbidden_credential_files_tracked(self):
        for path in tracked_files():
            with self.subTest(path=path):
                self.assertIsNone(forbidden_reason(path), path)

    def test_no_secret_patterns_in_tracked_text(self):
        for path in tracked_files():
            text = read_text(path)
            if text is None:
                continue
            with self.subTest(path=path):
                self.assertIsNone(find_secret(text), path)

    def test_pem_files_hold_public_material_only(self):
        for path in tracked_files():
            if path.endswith(".pem"):
                with self.subTest(path=path):
                    self.assertTrue(pem_is_public_only((ROOT / path).read_text(encoding="utf-8")), path)

    def test_no_build_junk_tracked(self):
        for path in tracked_files():
            with self.subTest(path=path):
                self.assertIsNone(junk_reason(path), path)

    def test_no_merge_conflict_markers(self):
        for path in tracked_files():
            if path.endswith((".md", ".rst", ".txt")):
                continue
            text = read_text(path)
            if text is None:
                continue
            with self.subTest(path=path):
                self.assertIsNone(CONFLICT_MARKER.search(text), "unresolved merge conflict marker")

    def test_workflow_script_references_exist(self):
        workflows = [p for p in tracked_files() if p.startswith(".github/workflows/") and p.endswith((".yml", ".yaml"))]
        if not workflows:
            self.skipTest("no GitHub workflows")
        roots = "|".join(re.escape(r) for r in WORKFLOW_SCRIPT_ROOTS)
        ref = re.compile(r"(?<![\w./-])(?:\./)?((?:%s)/[A-Za-z0-9_./-]+\.(?:py|sh|mjs|js))" % roots)
        for path in workflows:
            text = (ROOT / path).read_text(encoding="utf-8")
            self.assertNotRegex(text, r"(?m)^\t|^ *\t", "tab indentation in " + path)
            for match in ref.finditer(text):
                with self.subTest(workflow=path, reference=match.group(1)):
                    self.assertTrue((ROOT / match.group(1)).is_file(), "referenced script is missing")

    def test_no_pycache_directories_in_worktree(self):
        if not sys.flags.dont_write_bytecode:
            self.skipTest("bytecode writing is enabled; run with PYTHONDONTWRITEBYTECODE=1 python3 -B")
        stray = [p for p in ROOT.rglob("__pycache__") if ".git" not in p.parts and "node_modules" not in p.parts]
        self.assertEqual(stray, [], "stray __pycache__ directories")


class ProjectConsistency(unittest.TestCase):
    """Checks that keep the generated Xcode project and bundle metadata honest on Linux."""

    @classmethod
    def setUpClass(cls):
        cls.tracked = tracked_files()

    def test_plists_parse(self):
        import plistlib
        plists = [p for p in self.tracked if p.endswith((".plist", ".entitlements")) and not is_vendored(p)]
        self.assertIn("Tessera/Info.plist", plists)
        for path in plists:
            with self.subTest(path=path), open(ROOT / path, "rb") as stream:
                self.assertIsInstance(plistlib.load(stream), dict)

    def test_release_version_follows_policy(self):
        import importlib.util
        import plistlib
        spec = importlib.util.spec_from_file_location("tessera_validate_release", ROOT / "tools/validate_release.py")
        policy = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(policy)
        with open(ROOT / "Tessera/Info.plist", "rb") as stream:
            info = plistlib.load(stream)
        policy.validate(info["CFBundleShortVersionString"], info["CFBundleVersion"])

    def test_analytics_token_is_a_public_project_token(self):
        import plistlib
        with open(ROOT / "Tessera/Info.plist", "rb") as stream:
            info = plistlib.load(stream)
        self.assertRegex(info["PostHogProjectToken"], r"^phc_[A-Za-z0-9]{20,}$")
        self.assertRegex(info["PostHogHost"], r"^https://[a-z0-9.-]+$")

    def test_xcodeproj_lists_exactly_the_tracked_swift_sources(self):
        import collections
        pbx = (ROOT / "Tessera.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        listed = collections.Counter(
            m.group(1) for line in pbx.splitlines() if "isa = PBXFileReference" in line
            for m in [re.search(r'path = "?([^";]+\.swift)"?;', line)] if m)
        on_disk = collections.Counter(
            os.path.basename(p) for p in self.tracked
            if p.endswith(".swift") and p.startswith(("Tessera/", "TesseraTests/")))
        self.assertGreater(sum(on_disk.values()), 30)
        self.assertEqual(sorted((on_disk - listed).elements()), [], "tracked Swift files missing from the Xcode project")
        self.assertEqual(sorted((listed - on_disk).elements()), [], "Xcode project lists Swift files that are not tracked")

    def test_deployment_target_agrees_across_project_files_and_readme(self):
        yml = (ROOT / "project.yml").read_text(encoding="utf-8")
        pbx = (ROOT / "Tessera.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        generated = set(re.findall(r'MACOSX_DEPLOYMENT_TARGET: "?([0-9.]+)"?', yml))
        built = set(re.findall(r"MACOSX_DEPLOYMENT_TARGET = ([0-9.]+);", pbx))
        self.assertEqual(len(generated), 1, generated)
        self.assertEqual(built, generated, "project.yml and the tracked Xcode project disagree")
        major = next(iter(generated)).split(".")[0]
        self.assertIn("macOS " + major, (ROOT / "README.md").read_text(encoding="utf-8"))

    def test_web_package_files_are_present_and_consistent(self):
        package = json.loads((ROOT / "web/package.json").read_text(encoding="utf-8"))
        self.assertTrue(package.get("private"), "the site package must stay private")
        self.assertTrue((ROOT / "web/pnpm-lock.yaml").is_file(), "pnpm lockfile is required for --frozen-lockfile")
        for name in package.get("scripts", {}):
            self.assertRegex(name, r"^[a-z][a-z0-9:-]*$")
        for path in re.findall(r"node (scripts/[A-Za-z0-9_./-]+)", " ".join(package.get("scripts", {}).values())):
            self.assertTrue((ROOT / "web" / path).is_file(), path)


# ---- Detector self-tests (seeded, offline) ----------------------------------
class DetectorSelfTests(unittest.TestCase):
    def test_forbidden_paths_are_detected(self):
        bad = [
            ".env", "app/.env.production", "x/Signing.p12", "a/b.mobileprovision", "k.keystore",
            "AuthKey_ABC.p8", "tls/server.key", "id_rsa", "home/.ssh/id_ed25519", "creds/credentials.json",
            "Dist.CER", "profile.provisionprofile", "upload.jks", ".netrc",
        ]
        for path in bad:
            with self.subTest(path=path):
                self.assertIsNotNone(forbidden_reason(path))

    def test_safe_paths_are_not_flagged(self):
        good = [".env.example", "config/.env.sample", "id_rsa.pub", "src/environment.py", "keyboard.swift",
                "docs/key-points.md", "README.md", "Package.swift"]
        for path in good:
            with self.subTest(path=path):
                self.assertIsNone(forbidden_reason(path))

    def test_secret_patterns_detect_synthetic_values(self):
        rng = random.Random(SEED)
        alnum = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        pick = lambda n: "".join(rng.choice(alnum) for _ in range(n))  # noqa: E731
        cases = {
            "private key block": "-----BEGIN " + "RSA PRIVATE" + " KEY-----\nabc",
            "GitHub token": "token=gh" + "p_" + pick(36),
            "Stripe live key": "sk" + "_live_" + pick(24),
            "AWS access key id": "AK" + "IA" + "".join(rng.choice("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567") for _ in range(16)),
            "Slack token": "xo" + "xb-" + pick(24),
            "Google API key": "AI" + "za" + pick(35),
            "PostHog personal API key": "ph" + "x_" + pick(40),
        }
        for label, sample in cases.items():
            with self.subTest(label=label):
                self.assertEqual(find_secret("prefix " + sample + " suffix"), label)

    def test_secret_scan_ignores_ordinary_text(self):
        for text in ["", "public key material is fine", "ghp_ prefix only", "sk_live_", "AKIA", "BEGIN PUBLIC KEY"]:
            with self.subTest(text=text):
                self.assertIsNone(find_secret(text))

    def test_pem_public_only_detection(self):
        begin, end = "-----BEGIN ", "-----"
        self.assertTrue(pem_is_public_only(begin + "CERTIFICATE" + end + "\nMII\n"))
        self.assertTrue(pem_is_public_only(begin + "PUBLIC KEY" + end + "\n" + begin + "CERTIFICATE" + end))
        self.assertFalse(pem_is_public_only(begin + "PRIVATE" + " KEY" + end))
        self.assertFalse(pem_is_public_only(begin + "EC PRIVATE" + " KEY" + end))
        self.assertFalse(pem_is_public_only(begin + "CERTIFICATE" + end + "\n" + begin + "PRIVATE" + " KEY" + end))
        self.assertFalse(pem_is_public_only("no blocks here"))

    def test_conflict_marker_detection(self):
        self.assertIsNotNone(CONFLICT_MARKER.search("a\n<<<<<<< HEAD\nb"))
        self.assertIsNotNone(CONFLICT_MARKER.search(">>>>>>> branch\n"))
        self.assertIsNone(CONFLICT_MARKER.search("a <<<<<<< not at line start"))
        self.assertIsNone(CONFLICT_MARKER.search("<<<<<< six only"))

    def test_junk_detection(self):
        for path in ["a/__pycache__/x.pyc", "x.pyc", ".DS_Store", "dir/.DS_Store", "app/DerivedData/x", "a/b.xcuserdata/c"]:
            with self.subTest(path=path):
                self.assertIsNotNone(junk_reason(path))
        self.assertIsNone(junk_reason("scripts/build.py"))

    def test_json_duplicate_keys_rejected(self):
        with self.assertRaises(ValueError):
            load_json('{"a": 1, "a": 2}')
        with self.assertRaises(ValueError):
            load_json('{"x": {"k": 1, "k": 1}}')
        self.assertEqual(load_json('{"a": {"a": 1}}'), {"a": {"a": 1}})

    def test_strip_jsonc_handles_comments_and_trailing_commas(self):
        text = '{\n // c\n "u": "http://x//y", /* b */ "a": [1, 2,],\n}'
        self.assertEqual(load_json(text, jsonc=True), {"u": "http://x//y", "a": [1, 2]})
        self.assertEqual(load_json('{"s": "x,}", "t": ["y, ]", 1, /* c */ ], }', jsonc=True), {"s": "x,}", "t": ["y, ]", 1]})

    def test_strip_jsonc_round_trips_random_documents(self):
        rng = random.Random(SEED)
        words = ["a", "b//c", "d/*e*/", 'q\\"uote', "tab\\t", "snow☃", "", "x,}", "y, }"]

        def value(depth):
            kind = rng.randrange(6 if depth < 3 else 4)
            if kind == 0:
                return rng.choice(words)
            if kind == 1:
                return rng.randrange(-1000, 1000)
            if kind == 2:
                return rng.choice([True, False, None])
            if kind == 3:
                return rng.random() * 100
            if kind == 4:
                return [value(depth + 1) for _ in range(rng.randrange(4))]
            return {"k%d_%s" % (i, rng.choice(words)): value(depth + 1) for i in range(rng.randrange(4))}

        for index in range(200):
            doc = value(0)
            text = json.dumps(doc, indent=rng.choice([None, 1, 2]), ensure_ascii=rng.random() < 0.5)
            noisy = text.replace("{", "{ /* n */ ").replace("]", " // tail\n]") if rng.random() < 0.5 else text
            with self.subTest(index=index):
                try:
                    self.assertEqual(json.loads(strip_jsonc(noisy)), doc)
                except json.JSONDecodeError:
                    self.fail("strip_jsonc broke a valid document: " + noisy)

    def test_vendored_paths(self):
        self.assertTrue(is_vendored("node_modules/x/y.js"))
        self.assertTrue(is_vendored("web/node_modules/x/y.js"))
        self.assertTrue(is_vendored("public/app.min.js"))
        self.assertFalse(is_vendored("scripts/tool.js"))


if __name__ == "__main__":
    unittest.main()
