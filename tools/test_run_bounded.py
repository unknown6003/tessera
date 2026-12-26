import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import run_bounded


class BoundedCommandTests(unittest.TestCase):
    def test_transient_permission_denial_confirms_group_disappeared(self):
        with mock.patch.object(run_bounded.os, "killpg", side_effect=[PermissionError(), ProcessLookupError()]) as killpg, \
             mock.patch.object(run_bounded.time, "monotonic", return_value=0), \
             mock.patch.object(run_bounded.time, "sleep"):
            self.assertFalse(run_bounded.signal_owned_group(123, run_bounded.signal.SIGKILL))
        self.assertEqual(killpg.call_count, 2)

    def test_lasting_permission_denial_is_not_success(self):
        with mock.patch.object(run_bounded.os, "killpg", side_effect=PermissionError()), \
             mock.patch.object(run_bounded.time, "monotonic", side_effect=[0, 1]):
            with self.assertRaises(PermissionError):
                run_bounded.signal_owned_group(123, run_bounded.signal.SIGTERM)

    def test_pid_file_is_removed_even_when_stopping_fails(self):
        with tempfile.TemporaryDirectory(prefix="tessera-bounded-denied-") as directory:
            log = Path(directory) / "command.log"
            process = mock.Mock(pid=123)
            process.wait.return_value = 0
            with mock.patch.object(sys, "argv", ["run_bounded.py", "--timeout", "1", "--log", str(log), "--", "owned"]), \
                 mock.patch.object(run_bounded.subprocess, "Popen", return_value=process), \
                 mock.patch.object(run_bounded.signal, "signal"), \
                 mock.patch.object(run_bounded, "signal_owned_group", side_effect=PermissionError()):
                with self.assertRaises(PermissionError):
                    run_bounded.main()
            self.assertFalse(log.with_suffix(".log.pid").exists())

    def run_owned_command(self, source, deadline):
        temporary = tempfile.TemporaryDirectory(prefix="tessera-bounded-")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        script = root / "command.py"
        script.write_text(source)
        log = root / "command.log"
        result = subprocess.run(
            [sys.executable, str(Path(__file__).with_name("run_bounded.py")),
             "--timeout", str(deadline), "--log", str(log), "--", sys.executable, str(script)],
            capture_output=True, text=True, timeout=10)
        self.assertFalse(log.with_suffix(".log.pid").exists(),
                         f"Runner exited {result.returncode}: {result.stdout}{result.stderr}")
        return root, result

    def test_deadline_stops_the_command(self):
        _, result = self.run_owned_command("import time\ntime.sleep(30)\n", 0.1)
        self.assertEqual(result.returncode, 124)

    def test_successful_leader_cannot_leave_a_running_child(self):
        source = """import pathlib, subprocess, sys
root = pathlib.Path(__file__).parent
child = 'import pathlib,time; time.sleep(30); pathlib.Path(' + repr(str(root / 'escaped')) + ').touch()'
proc = subprocess.Popen([sys.executable, '-c', child])
(root / 'child.pid').write_text(str(proc.pid))
"""
        root, result = self.run_owned_command(source, 3)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        pid = int((root / "child.pid").read_text())
        deadline = time.monotonic() + 1.0
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                pass
            if time.monotonic() >= deadline:
                self.fail(f"The child {pid} survived its owned command")
            time.sleep(0.01)
        self.assertFalse((root / "escaped").exists(), "The child survived its owned command")


if __name__ == "__main__":
    unittest.main()
