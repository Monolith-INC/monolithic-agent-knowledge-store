"""Regression tests for the project hooks-only lifecycle through install.sh."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

INSTALL = Path(__file__).resolve().parents[1] / "scripts" / "install.sh"
MARKER = ".monolithic-agent-knowledge-store/bin/maks"
HOSTS = {
    "claude": ".claude/settings.local.json",
    "cursor": ".cursor/hooks.json",
    "codex": ".codex/hooks.json",
}


def run_install(project: Path, target: str, *options: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", str(INSTALL), "--dest", str(project), "--target", target, "--hooks-only", *options],
        env={**os.environ, "MAKS_PYTHON": sys.executable, "MAKS_RELEASE_ZIP": str(project / "missing-release.zip")}, capture_output=True, text=True, check=False,
    )


def put(project: Path, name: str, content: str) -> Path:
    path = project / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


def snapshot(project: Path) -> dict[str, bytes]:
    return {str(path.relative_to(project)): path.read_bytes() for path in project.rglob("*") if path.is_file()}


@unittest.skipIf(os.name == "nt" or shutil.which("bash") is None, "install.sh requires bash on POSIX")
class HooksOnlyTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.project = Path(self.temp.name) / "project with spaces"
        self.project.mkdir()
        put(self.project, f"{MARKER}", "runtime must not change\n").chmod(0o755)
        put(self.project, ".claude/skills/query-project-knowledge/SKILL.md", "skill must not change\n")
        put(self.project, "Project_Knowledge/catalog.tsv", "knowledge must not change\n")
        put(self.project, "project-knowledge.json", '{"knowledgeRoot":"Project_Knowledge"}\n')

    def run_ok(self, target: str, *options: str) -> None:
        result = run_install(self.project, target, *options)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_repair_and_uninstall_preserve_mixed_groups_and_unrelated_content(self) -> None:
        original = {
            "permissions": {"allow": ["Bash(git:*)"]},
            "hooks": {
                "PreToolUse": [
                    {"matcher": "Bash", "timeout": 123, "metadata": {"owner": "user"}, "hooks": [
                        {"type": "command", "command": "echo unrelated"},
                        {"type": "command", "command": f"/old/{MARKER} gate"},
                        {"type": "command", "command": f"/other/{MARKER}-backup gate"},
                    ]},
                    {"matcher": "Write", "hooks": [{"type": "command", "command": "echo independent"}]},
                ],
                "OtherEvent": [{"hooks": [{"type": "command", "command": "echo other"}]}],
            },
        }
        path = put(self.project, HOSTS["claude"], json.dumps(original))
        untouched = {k: v for k, v in snapshot(self.project).items() if k != HOSTS["claude"]}
        self.run_ok("claude")
        installed = json.loads(path.read_text(encoding="utf-8"))
        group = installed["hooks"]["PreToolUse"][0]
        self.assertEqual(group["matcher"], "Bash")
        self.assertEqual(group["timeout"], 123)
        self.assertEqual(group["metadata"], {"owner": "user"})
        self.assertEqual(group["hooks"], [original["hooks"]["PreToolUse"][0]["hooks"][0], original["hooks"]["PreToolUse"][0]["hooks"][2]])
        self.assertIn(original["hooks"]["PreToolUse"][1], installed["hooks"]["PreToolUse"])
        self.assertEqual(installed["hooks"]["OtherEvent"], original["hooks"]["OtherEvent"])
        self.assertEqual(installed["permissions"], original["permissions"])
        first = snapshot(self.project)
        self.run_ok("claude")
        self.assertEqual(snapshot(self.project), first)
        self.run_ok("claude", "--uninstall")
        removed = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(removed["hooks"]["PreToolUse"], [group, original["hooks"]["PreToolUse"][1]])
        self.assertEqual(removed["hooks"]["OtherEvent"], original["hooks"]["OtherEvent"])
        self.assertEqual(removed["permissions"], original["permissions"])
        after = snapshot(self.project)
        self.assertEqual({k: v for k, v in after.items() if k != HOSTS["claude"]}, untouched)
        self.run_ok("claude", "--uninstall")
        self.assertEqual(snapshot(self.project), after)

    def test_host_scope_codex_matcher_and_existing_toml(self) -> None:
        config = put(self.project, ".codex/config.toml", 'model = "example"\n[projects."/trusted"]\ntrust_level = "trusted"\n')
        toml_before = config.read_bytes()
        for host, name in HOSTS.items():
            put(self.project, name, json.dumps({"custom": host}))
        before = snapshot(self.project)
        self.run_ok("codex")
        after = snapshot(self.project)
        self.assertEqual(config.read_bytes(), toml_before)
        self.assertEqual({k: v for k, v in after.items() if k != HOSTS["codex"]}, {k: v for k, v in before.items() if k != HOSTS["codex"]})
        codex = json.loads((self.project / HOSTS["codex"]).read_text(encoding="utf-8"))
        self.assertEqual(codex["custom"], "codex")
        self.assertTrue(any("apply_patch" in group.get("matcher", "").split("|") for group in codex["hooks"]["PreToolUse"]))
        self.run_ok("codex")
        self.assertEqual(snapshot(self.project), after)
        self.run_ok("codex", "--uninstall")
        self.assertEqual(config.read_bytes(), toml_before)

    def test_all_agents_wires_each_host_and_uninstalls_idempotently(self) -> None:
        before = snapshot(self.project)
        self.run_ok("all-agents")
        for name in HOSTS.values():
            self.assertTrue((self.project / name).is_file(), name)
        installed = snapshot(self.project)
        self.run_ok("all-agents")
        self.assertEqual(snapshot(self.project), installed)
        self.run_ok("all-agents", "--uninstall")
        after = snapshot(self.project)
        self.assertEqual({k: v for k, v in after.items() if k not in HOSTS.values()}, before)
        self.run_ok("all-agents", "--uninstall")
        self.assertEqual(snapshot(self.project), after)

    def test_cursor_repair_preserves_unrelated_commands_and_scope(self) -> None:
        owned = {"command": f"/old/{MARKER} gate --action shell"}
        unrelated = {"command": "echo another-plugin", "timeout": 42}
        lookalike = {"command": f"/old/{MARKER}-backup gate"}
        path = put(self.project, HOSTS["cursor"], json.dumps({
            "version": 1, "custom": "preserve", "hooks": {
                "beforeShellExecution": [unrelated, owned, lookalike],
            },
        }))
        claude = put(self.project, HOSTS["claude"], '{"keep": true}')
        self.run_ok("cursor")
        data = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(data["custom"], "preserve")
        self.assertIn(unrelated, data["hooks"]["beforeShellExecution"])
        self.assertIn(lookalike, data["hooks"]["beforeShellExecution"])
        self.assertNotIn(owned, data["hooks"]["beforeShellExecution"])
        self.run_ok("cursor", "--uninstall")
        data = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(data["hooks"]["beforeShellExecution"], [unrelated, lookalike])
        self.assertEqual(claude.read_text(encoding="utf-8"), '{"keep": true}')

    def test_all_agents_preflights_all_configuration_before_writing(self) -> None:
        put(self.project, HOSTS["claude"], '{"custom":"keep"}')
        path = put(self.project, HOSTS["cursor"], '{"hooks":')
        before = snapshot(self.project)
        for options in ((), ("--uninstall",)):
            with self.subTest(options=options):
                result = run_install(self.project, "all-agents", *options)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(path), result.stdout + result.stderr)
                self.assertEqual(snapshot(self.project), before)

    def test_alternate_launcher_with_spaces_install_and_uninstall(self) -> None:
        (self.project / MARKER).unlink()
        launcher = put(self.project, ".upf-tools/bin/maks", "#!/bin/sh\nexit 0\n")
        launcher.chmod(0o755)
        before = snapshot(self.project)
        self.run_ok("codex", "--launcher", str(launcher))
        path = self.project / HOSTS["codex"]
        installed = json.loads(path.read_text(encoding="utf-8"))
        commands = [hook["command"] for group in installed["hooks"]["PreToolUse"] for hook in group["hooks"]]
        self.assertTrue(any(str(launcher) in command for command in commands))
        first = snapshot(self.project)
        self.run_ok("codex", "--launcher", str(launcher))
        self.assertEqual(snapshot(self.project), first)
        self.run_ok("codex", "--launcher", str(launcher), "--uninstall")
        after = snapshot(self.project)
        self.assertEqual({k: v for k, v in after.items() if k != HOSTS["codex"]}, before)
        self.assertNotIn(str(launcher), path.read_text(encoding="utf-8"))

    def test_install_requires_existing_runtime(self) -> None:
        (self.project / MARKER).unlink()
        before = snapshot(self.project)
        result = run_install(self.project, "claude")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("maks", (result.stdout + result.stderr).lower())
        self.assertEqual(snapshot(self.project), before)

    def test_invalid_json_is_refused_and_bytes_preserved(self) -> None:
        for content in ('{"hooks":', '[]', '{"hooks": []}', '{"hooks":{"PreToolUse": {}}}', '{"hooks":{"PreToolUse":[{"hooks": "bad"}]}}', '{"a":1,"a":2}', '{"a":NaN}', '{"a":1e999}', '{"hooks":{"Stop":[{"matcher":42,"hooks":[]}]}}', '{"hooks":{"Stop":[{"hooks":[{"type":"prompt","prompt":3}]}]}}', '{"hooks":{"PreToolUse":[{}]}}', '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":42}]}]}}'):
            with self.subTest(content=content):
                path = put(self.project, HOSTS["claude"], content)
                before = snapshot(self.project)
                result = run_install(self.project, "claude")
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(path), result.stdout + result.stderr)
                self.assertEqual(path.read_text(encoding="utf-8"), content)
                self.assertEqual(snapshot(self.project), before)

    def test_other_supported_hook_types_are_preserved(self) -> None:
        prompt = {"matcher": "", "hooks": [{"type": "prompt", "prompt": "Review this result"}]}
        path = put(self.project, HOSTS["claude"], json.dumps({"hooks": {"Stop": [prompt]}}))
        self.run_ok("claude")
        self.assertIn(prompt, json.loads(path.read_text())["hooks"]["Stop"])
        self.run_ok("claude", "--uninstall")
        self.assertEqual(json.loads(path.read_text())["hooks"]["Stop"], [prompt])

    def test_symlink_and_special_config_paths_refused_before_all_writes(self) -> None:
        for name in (HOSTS["cursor"], ".codex/config.toml"):
            with self.subTest(name=name):
                path = self.project / name
                path.parent.mkdir(parents=True, exist_ok=True)
                outside = self.project / "outside"
                outside.write_text("{}" if name.endswith("json") else "model = 'keep'", encoding="utf-8")
                path.symlink_to(outside)
                result = run_install(self.project, "all-agents")
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.project / HOSTS["claude"]).exists())
                self.assertTrue(path.is_symlink())
                path.unlink()
        path = self.project / HOSTS["cursor"]
        if hasattr(os, "mkfifo"):
            os.mkfifo(path)
            result = run_install(self.project, "all-agents")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((self.project / HOSTS["claude"]).exists())
            path.unlink()
        directory = self.project / ".cursor"
        directory.rmdir()
        directory.symlink_to(self.project / ".claude", target_is_directory=True)
        result = run_install(self.project, "all-agents")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.project / HOSTS["claude"]).exists())

    def test_codex_stop_and_group_order_with_selected_launcher(self) -> None:
        launcher = put(self.project, ".upf-tools/bin/maks", "#!/bin/sh\nexit 0\n")
        launcher.chmod(0o755)
        import shlex
        owned = {"matcher": "", "hooks": [{"type": "command", "command": f"{shlex.quote(str(launcher))} session-end"}]}
        user = {"matcher": "", "hooks": [{"type": "command", "command": "echo user"}]}
        old = {"matcher": "", "hooks": [{"type": "command", "command": f"/old/{MARKER} session-end"}]}
        path = put(self.project, HOSTS["codex"], json.dumps({"hooks": {"Stop": [owned, user, old]}}))
        self.run_ok("codex", "--launcher", str(launcher))
        self.assertEqual(json.loads(path.read_text())["hooks"]["Stop"], [owned, user, old])
        self.run_ok("codex", "--launcher", str(launcher), "--uninstall")
        self.assertEqual(json.loads(path.read_text())["hooks"]["Stop"], [user, old])

    def test_invalid_or_inline_hook_toml_is_refused_without_changes(self) -> None:
        for content in ('[projects.\n', '[hooks]\nPreToolUse = []\n'):
            with self.subTest(content=content):
                path = put(self.project, ".codex/config.toml", content)
                before = snapshot(self.project)
                result = run_install(self.project, "codex")
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(str(path), result.stdout + result.stderr)
                self.assertEqual(path.read_text(encoding="utf-8"), content)
                self.assertEqual(snapshot(self.project), before)


if __name__ == "__main__":
    unittest.main()
