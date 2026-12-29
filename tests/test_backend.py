#!/usr/bin/env python3
"""Unit and security regression tests for scripts/ideavault.py."""

import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PLUGIN_ROOT = Path(__file__).resolve().parent.parent
SCRIPT = PLUGIN_ROOT / "scripts" / "ideavault.py"
sys.path.insert(0, str(PLUGIN_ROOT / "scripts"))
import ideavault  # noqa: E402


def run_cli(payload: dict, env_override: dict | None = None) -> dict:
    env = os.environ.copy()
    if env_override:
        env.update(env_override)
    proc = subprocess.run(
        [sys.executable, str(SCRIPT)],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        env=env,
        check=True,
    )
    return json.loads(proc.stdout)


class IdeaVaultBackendTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.storage = self.base / "vault_folder"
        self.state_home = self.base / "state"
        self.env = {"XDG_STATE_HOME": str(self.state_home)}

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_ideas_create_save_and_switch_files(self) -> None:
        res = run_cli({"action": "status", "storageDir": str(self.storage), "ideasFile": "ideas.md"}, self.env)
        self.assertTrue(res["ok"])
        self.assertFalse(res["ideasExists"])

        save = run_cli(
            {
                "action": "save_ideas",
                "storageDir": str(self.storage),
                "ideasFile": "ideas.md",
                "content": "## First Idea\n\nHello world\n",
            },
            self.env,
        )
        self.assertTrue(save["ok"])
        self.assertIn("ideas.md", save["mdFiles"])

        # Create a second file from scratch
        created = run_cli(
            {"action": "create_file", "storageDir": str(self.storage), "ideasFile": "work"},
            self.env,
        )
        self.assertTrue(created["ok"])
        self.assertEqual(created["ideasFile"], "work.md")
        self.assertEqual(sorted(created["mdFiles"]), ["ideas.md", "work.md"])

        # Reject path traversal in filename
        bad = run_cli(
            {"action": "create_file", "storageDir": str(self.storage), "ideasFile": "../evil.md"},
            self.env,
        )
        self.assertTrue(bad["ok"])  # basename strips traversal, still safe inside storageDir
        self.assertEqual(Path(bad["ideasPath"]).parent, self.storage.resolve())

    def test_vault_encrypt_unlock_tamper_and_pin_change(self) -> None:
        init = run_cli({"action": "vault_init", "storageDir": str(self.storage), "pin": "2580"}, self.env)
        self.assertTrue(init["ok"])
        vault_file = self.storage / "vault.enc"
        self.assertTrue(vault_file.is_file())
        mode = stat.S_IMODE(vault_file.stat().st_mode)
        self.assertEqual(mode, 0o600, "vault.enc must have strict 0600 permissions")

        entries = [
            {
                "id": "v1",
                "title": "SMTP Prod",
                "username": "mail@example.com",
                "url": "smtp.example.com:587",
                "password": "SuperSecretPassword!99",
                "notes": "```env\nSMTP_PASS=SuperSecretPassword!99\n```",
            }
        ]
        saved = run_cli(
            {"action": "vault_save", "storageDir": str(self.storage), "pin": "2580", "entries": entries},
            self.env,
        )
        self.assertTrue(saved["ok"])

        # Plaintext must NEVER appear on disk
        disk_text = vault_file.read_text(encoding="utf-8")
        self.assertNotIn("SuperSecretPassword", disk_text)
        self.assertNotIn("SMTP Prod", disk_text)
        self.assertNotIn("2580", disk_text)

        # Wrong PIN must fail
        wrong = run_cli({"action": "vault_unlock", "storageDir": str(self.storage), "pin": "0000"}, self.env)
        self.assertFalse(wrong["ok"])
        self.assertEqual(wrong["code"], "wrong_pin")

        # Right PIN decrypts cleanly
        unlocked = run_cli({"action": "vault_unlock", "storageDir": str(self.storage), "pin": "2580"}, self.env)
        self.assertTrue(unlocked["ok"])
        self.assertEqual(unlocked["entries"], entries)

        # Change PIN
        changed = run_cli(
            {
                "action": "vault_change_pin",
                "storageDir": str(self.storage),
                "currentPin": "2580",
                "newPin": "9417",
            },
            self.env,
        )
        self.assertTrue(changed["ok"])

        old_try = run_cli({"action": "vault_unlock", "storageDir": str(self.storage), "pin": "2580"}, self.env)
        self.assertFalse(old_try["ok"])
        new_try = run_cli({"action": "vault_unlock", "storageDir": str(self.storage), "pin": "9417"}, self.env)
        self.assertTrue(new_try["ok"])
        self.assertEqual(new_try["entries"], entries)

        # Tampering with ciphertext or AAD header must be rejected by GCM tag
        env_json = json.loads(vault_file.read_text(encoding="utf-8"))
        ct = bytearray(env_json["ciphertext"].encode("ascii"))
        ct[0] = ord("A") if ct[0] != ord("A") else ord("B")
        env_json["ciphertext"] = ct.decode("ascii")
        vault_file.write_text(json.dumps(env_json), encoding="utf-8")
        tampered = run_cli({"action": "vault_unlock", "storageDir": str(self.storage), "pin": "9417"}, self.env)
        self.assertFalse(tampered["ok"])

    def test_generate_password(self) -> None:
        res = run_cli({"action": "generate_password", "length": 24}, self.env)
        self.assertTrue(res["ok"])
        pw = res["password"]
        self.assertEqual(len(pw), 24)

    def test_browse_dir(self) -> None:
        (self.storage / "sub1").mkdir(parents=True)
        (self.storage / "notes.md").write_text("# hi\n", encoding="utf-8")
        res = run_cli({"action": "browse_dir", "path": str(self.storage)}, self.env)
        self.assertTrue(res["ok"])
        self.assertEqual([d["name"] for d in res["dirs"]], ["sub1"])
        self.assertEqual(res["mdFiles"], ["notes.md"])


if __name__ == "__main__":
    unittest.main()
