#!/usr/bin/env python3
"""Unit tests for scripts/hermes-sync-env.py (legacy routing restored).

Run: python3 -m unittest tests.test_hermes_sync_env -v
     (from the repo root; no Hermes install or network needed)
"""

import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "hermes-sync-env.py"
PH = "openshell:resolve:env:"


class SyncEnvTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name) / ".hermes"
        (self.home / "profiles" / "hebe").mkdir(parents=True)
        (self.home / "profiles" / "peitho").mkdir(parents=True)
        (self.home / "profiles" / "my-bot").mkdir(parents=True)
        (self.home / "profiles" / "noenv").mkdir(parents=True)  # no .env: skipped
        (self.home / ".env").write_text("EXISTING=1\nOPENROUTER_API_KEY=stale\n")
        (self.home / "profiles" / "hebe" / ".env").write_text("# hebe\nSLACK_BOT_TOKEN=stale-hebe\n")
        (self.home / "profiles" / "peitho" / ".env").write_text("OTHER=keep\n")
        (self.home / "profiles" / "my-bot" / ".env").write_text("")

    def tearDown(self):
        self.tmp.cleanup()

    def run_sync(self, extra_env):
        env = {k: v for k, v in os.environ.items() if not v.startswith(PH)}
        env.update(extra_env)
        r = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.home)],
            env=env, capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def read(self, *parts):
        return (self.home.joinpath(*parts)).read_text()

    def test_shared_goes_to_main_and_every_profile(self):
        self.run_sync({"OPENROUTER_API_KEY": PH + "OPENROUTER_API_KEY"})
        for rel in [(".env",), ("profiles/hebe/.env",), ("profiles/peitho/.env",), ("profiles/my-bot/.env",)]:
            self.assertIn(f"OPENROUTER_API_KEY={PH}OPENROUTER_API_KEY", self.read(*rel), rel)

    def test_profile_override_stripped_and_scoped(self):
        self.run_sync({
            "SLACK_BOT_TOKEN": PH + "SLACK_BOT_TOKEN",
            "PROFILE_HEBE_SLACK_BOT_TOKEN": PH + "PROFILE_HEBE_SLACK_BOT_TOKEN",
        })
        hebe = self.read("profiles/hebe/.env")
        self.assertIn(f"SLACK_BOT_TOKEN={PH}PROFILE_HEBE_SLACK_BOT_TOKEN", hebe)
        self.assertNotIn("PROFILE_HEBE_SLACK_BOT_TOKEN=", hebe.replace(PH, ""))
        # peitho keeps the shared value, not hebe's
        self.assertIn(f"SLACK_BOT_TOKEN={PH}SLACK_BOT_TOKEN", self.read("profiles/peitho/.env"))
        # main keeps shared, not hebe's
        self.assertIn(f"SLACK_BOT_TOKEN={PH}SLACK_BOT_TOKEN", self.read(".env"))

    def test_profile_default_feeds_main_only(self):
        self.run_sync({
            "SLACK_BOT_TOKEN": PH + "SLACK_BOT_TOKEN",
            "PROFILE_DEFAULT_SLACK_BOT_TOKEN": PH + "PROFILE_DEFAULT_SLACK_BOT_TOKEN",
        })
        self.assertIn(f"SLACK_BOT_TOKEN={PH}PROFILE_DEFAULT_SLACK_BOT_TOKEN", self.read(".env"))
        self.assertIn(f"SLACK_BOT_TOKEN={PH}SLACK_BOT_TOKEN", self.read("profiles/hebe/.env"))

    def test_hyphenated_profile_name(self):
        self.run_sync({"PROFILE_MY_BOT_CUSTOM_KEY": PH + "PROFILE_MY_BOT_CUSTOM_KEY"})
        self.assertIn(f"CUSTOM_KEY={PH}PROFILE_MY_BOT_CUSTOM_KEY", self.read("profiles/my-bot/.env"))
        self.assertNotIn("CUSTOM_KEY", self.read(".env"))

    def test_preserves_lines_dedupes_and_mode(self):
        (self.home / ".env").write_text("OPENROUTER_API_KEY=old1\nOPENROUTER_API_KEY=old2\nKEEP=me\n")
        self.run_sync({"OPENROUTER_API_KEY": PH + "OPENROUTER_API_KEY"})
        body = self.read(".env")
        self.assertEqual(body.count("OPENROUTER_API_KEY="), 1)
        self.assertIn("KEEP=me", body)
        mode = stat.S_IMODE(os.stat(self.home / ".env").st_mode)
        self.assertEqual(mode, 0o600)

    def test_missing_profile_env_skipped_no_crash(self):
        # Legacy behaviour: profiles without a .env are skipped silently
        # (write_env only warns for the main .env path).
        self.run_sync({"OPENROUTER_API_KEY": PH + "OPENROUTER_API_KEY"})
        self.assertFalse((self.home / "profiles" / "noenv" / ".env").exists())

    def test_no_placeholders_is_noop(self):
        before = self.read(".env")
        self.run_sync({})
        self.assertEqual(self.read(".env"), before)


if __name__ == "__main__":
    unittest.main()
