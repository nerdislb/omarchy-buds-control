"""Exercise capability negotiation and handing an idle stream to a one-shot command."""
import multiprocessing
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

import budsctl as b

ADDRESS = "00:11:22:33:44:55"


def watch_fixture(directory):
    with patch.dict(os.environ, XDG_RUNTIME_DIR=directory, PATH=directory + ":" + os.environ["PATH"]), \
         patch.object(b, "connected_pixel_buds", return_value=(ADDRESS, "Buds")), \
         patch.object(b, "budslink_has_owner", return_value=False):
        b.watch("pixel:" + ADDRESS)


class WatchTests(unittest.TestCase):
    def test_use_command_help_to_negotiate_stream(self):
        path = "pixel:" + ADDRESS
        for help_text, expected in [("  watch-runtime  Follow reports\n", path),
                                    ("  runtime  Get a snapshot\n", None), ("", None)]:
            with self.subTest(help_text=help_text), \
                 patch.object(b, "budslink_has_owner", return_value=False), \
                 patch.object(b, "connected_pixel_buds", return_value=(ADDRESS, "Buds")), \
                 patch.object(b.shutil, "which", return_value="present"), \
                 patch.object(b, "read_pbp_status", return_value={"devices": [{"path": path}]}), \
                 patch.object(b, "run_text", return_value=help_text,
                              side_effect=None if help_text else subprocess.TimeoutExpired("help", 5)):
                result = b.read_status()
                self.assertEqual(result.get("watchPath"), expected)
                self.assertEqual(result["devices"][0]["path"], path)

    def test_foreground_command_gets_the_lock_after_reader_exits(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, XDG_RUNTIME_DIR=directory):
            root = Path(directory)
            binary = root / "pbpctrl"
            binary.write_text('#!/bin/sh\necho $$ > "$XDG_RUNTIME_DIR/starting"\n'
                              'mv "$XDG_RUNTIME_DIR/starting" "$XDG_RUNTIME_DIR/ready"\nexec sleep 60\n')
            binary.chmod(0o755)
            process = multiprocessing.get_context("fork").Process(target=watch_fixture, args=(directory,))
            process.start()
            try:
                deadline = time.monotonic() + 5
                while not (root / "ready").exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                child = int((root / "ready").read_text())
                with b.device_lock():
                    self.assertFalse(Path(f"/proc/{child}").exists())
                process.join(2)
                self.assertEqual(process.exitcode, 0)
                self.assertFalse(b.yield_reader(root))
            finally:
                if process.is_alive():
                    process.kill()
                process.join()
